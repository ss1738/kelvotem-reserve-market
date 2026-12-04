// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveHook} from "../src/ReserveHook.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";
import {IStataToken} from "../src/interfaces/IStataToken.sol";

/// Measures how far one large sale or purchase differs from the same total input split into
/// several swaps, inside the provisional limits (base <= 10, slope <= 500, trade <= 50% of
/// inventory value), including caps that the spread reaches. Results are the maximum observed
/// discrepancy in the tested scenarios. They are not a guaranteed bound.
/// Run with `forge test --fork-url $ETH_RPC_URL`.
///
/// Gap unit: output units, split minus single (6 decimals). A positive gap means the split paid more.
/// Each swap rounds three times (token conversion down, spread cost up, cost scaled to output units up),
/// so a split into N parts is compared against three units per part.
contract SplitBoundForkTest is Test {
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint256 constant RESERVE = 100_000e6;
    uint256 constant TINY = 10_001;
    // Allowed excess over three units per part. Set from the measured maximum plus a margin.
    uint256 constant ALLOWED_EXCESS_UNITS = 3; // measured maximum excess: 0
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    struct Cfg {
        uint16 base;
        uint16 slope;
        uint16 max;
    }

    IPoolManager manager = IPoolManager(POOL_MANAGER);
    ReserveVault vault;
    ReserveRouter router;
    PoolKey key;
    address sup = makeAddr("supplier");
    address lp = makeAddr("lp");
    uint256 salt;

    // Extremes over the grid, index 0 = normal sizes, 1 = tiny sizes (coarse integer units).
    int256[2] public worstPos;
    int256[2] public worstNeg;
    string[2] public worstPosAt;
    string[2] public worstNegAt;
    int256[2] public worstExcess; // largest |gap| - 3 * parts
    string[2] public worstExcessAt;
    uint256 public cases;

    function setUp() public {
        require(USDC.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        router = new ReserveRouter(manager);
        vm.startPrank(sup);
        ERC20(USDC).approve(address(router), type(uint256).max);
        ERC20(STATA).approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // Grid

    function test_grid_sellFromAllUsdc() public {
        _grid(true, 0);
    }

    function test_grid_sellFromMixed30() public {
        _grid(true, 30);
    }

    function test_grid_sellFromMixed60() public {
        _grid(true, 60);
    }

    function test_grid_buyFromMixed30() public {
        _grid(false, 30);
    }

    function test_grid_buyFromMixed60() public {
        _grid(false, 60);
    }

    function _grid(bool sells, uint256 seedPct) internal {
        uint16[2] memory bases = [uint16(0), 10];
        uint16[4] memory slopes = [uint16(0), 100, 250, 500];
        for (uint256 c; c < 2; ++c) {
            for (uint256 b; b < 2; ++b) {
                for (uint256 s; s < 4; ++s) {
                    // c = 0: the spread never reaches the cap. c = 1: the cap is a third of the way up the slope.
                    Cfg memory cfg = Cfg(bases[b], slopes[s], bases[b] + (c == 0 ? slopes[s] : slopes[s] / 3));
                    _market(cfg, seedPct);
                    (uint256 tiny, uint256 mid, uint256 max) = _amounts(sells);
                    string memory tag = _tag(cfg, sells, seedPct);
                    _compare(tiny, sells, string.concat(tag, " tiny"), true);
                    _compare(mid, sells, string.concat(tag, " 40%cap"), false);
                    _compare(max, sells, string.concat(tag, " max"), false);
                }
            }
        }
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("cases (single vs split comparisons)", cases);
        emit log_named_int("largest positive gap, units (split paid more)", worstPos[0]);
        emit log_named_string("  at", worstPosAt[0]);
        emit log_named_int("largest negative gap, units (single paid more)", worstNeg[0]);
        emit log_named_string("  at", worstNegAt[0]);
        emit log_named_int("largest |gap| minus 3 * parts", worstExcess[0]);
        emit log_named_string("  at", worstExcessAt[0]);
        emit log_named_int("tiny: largest positive gap", worstPos[1]);
        emit log_named_int("tiny: largest negative gap", worstNeg[1]);
        emit log_named_int("tiny: largest |gap| minus 3 * parts", worstExcess[1]);
        emit log_named_string("  at", worstExcessAt[1]);

        // Regression bound, not a proof: |gap| must stay within three units per part plus the allowance.
        assertLe(worstExcess[0], int256(ALLOWED_EXCESS_UNITS), "normal sizes: split and single differ too much");
        assertLe(worstExcess[1], int256(ALLOWED_EXCESS_UNITS), "tiny sizes: split and single differ too much");
    }

    function _tag(Cfg memory cfg, bool sells, uint256 seedPct) internal pure returns (string memory) {
        return string.concat(
            sells ? "sell" : "buy",
            " seed",
            vm.toString(seedPct),
            " base",
            vm.toString(cfg.base),
            " slope",
            vm.toString(cfg.slope),
            " cap",
            vm.toString(cfg.max)
        );
    }

    function _compare(uint256 total, bool sells, string memory tag, bool tiny) internal {
        uint256 one = _out(_parts(total, 0), sells);
        assertGt(one, 0, "single order paid nothing");
        for (uint256 k = 1; k < 5; ++k) {
            uint256[] memory p = _parts(total, k);
            uint256 sum;
            for (uint256 i; i < p.length; ++i) {
                sum += p[i];
            }
            assertEq(sum, total, "partition must have exactly equal total input");
            uint256 split = _out(p, sells);
            int256 gap = int256(split) - int256(one);
            string memory at = string.concat(tag, " parts", vm.toString(p.length), " total", vm.toString(total));
            _track(gap, p.length, tiny ? 1 : 0, at);
        }
    }

    function _track(int256 gap, uint256 parts, uint256 i, string memory at) internal {
        ++cases;
        int256 excess = (gap < 0 ? -gap : gap) - int256(3 * parts);
        if (excess > worstExcess[i]) {
            worstExcess[i] = excess;
            worstExcessAt[i] = at;
        }
        if (gap > worstPos[i]) {
            worstPos[i] = gap;
            worstPosAt[i] = at;
        }
        if (gap < worstNeg[i]) {
            worstNeg[i] = gap;
            worstNegAt[i] = at;
        }
    }

    // Guards

    function test_validateBoundaries() public {
        this.validate(InventoryCurve.Params(0, 0, 0));
        this.validate(InventoryCurve.Params(10, 500, 510)); // every limit exactly at its edge
        this.validate(InventoryCurve.Params(10, 500, 9_999));
        this.validate(InventoryCurve.Params(10, 500, 509)); // a cap below base + slope is priced exactly, so it is allowed
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(11, 0, 11)); // base one above the limit
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(10, 501, 600)); // slope one above the limit
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(10, 500, 9)); // max below base
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(0, 0, 10_000)); // max must stay below 100%
    }

    function test_hookConstructorAppliesTheLimits() public {
        ReserveVault v = new ReserveVault(USDC, STATA, manager, address(this), address(this), lp);
        address ok = address(FLAGS | (uint160(0x7001) << 144));
        deployCodeTo(
            "ReserveHook.sol:ReserveHook", abi.encode(manager, v, USDC, STATA, InventoryCurve.Params(10, 500, 510)), ok
        );
        assertEq(ReserveHook(ok).slopeBips(), 500);

        address bad = address(FLAGS | (uint160(0x7002) << 144));
        vm.expectRevert();
        deployCodeTo(
            "ReserveHook.sol:ReserveHook", abi.encode(manager, v, USDC, STATA, InventoryCurve.Params(10, 501, 600)), bad
        );
        address bad2 = address(FLAGS | (uint160(0x7003) << 144));
        vm.expectRevert();
        deployCodeTo(
            "ReserveHook.sol:ReserveHook", abi.encode(manager, v, USDC, STATA, InventoryCurve.Params(11, 0, 600)), bad2
        );
    }

    function test_halfInventoryCapAcceptsExactlyHalfAndRejectsAbove_sell() public {
        _market(Cfg(10, 90, 200), 30); // claims from the seed sale are part of inventory
        assertGt(manager.balanceOf(address(vault), Currency.wrap(STATA).toId()), 0, "inventory includes claims");
        (,, uint256 inv) = _inv();
        // Just above the cap, then donate USDC so that trade value is exactly half of inventory.
        uint256 a = _maxSell(inv, type(uint256).max) + 1;
        uint256 value = IStataToken(STATA).convertToAssets(a);
        assertGt(value * 2, inv, "a starts above the cap");
        deal(USDC, address(vault), ERC20(USDC).balanceOf(address(vault)) + (value * 2 - inv));
        (,, inv) = _inv();
        assertEq(value * 2, inv, "trade value is exactly half of inventory");

        uint256 snap = vm.snapshotState();
        _sell(a);
        vm.revertToState(snap);

        uint256 over = a + 1;
        while (IStataToken(STATA).convertToAssets(over) == value) ++over;
        vm.prank(sup);
        vm.expectRevert(_wrapped(ReserveHook.TradeExceedsHalfInventory.selector));
        router.swapExactInput(key, false, over, 0, sup, block.timestamp);
    }

    function test_halfInventoryCapAcceptsExactlyHalfAndRejectsAbove_buy() public {
        _market(Cfg(10, 90, 200), 60);
        (,, uint256 inv) = _inv();
        if (inv % 2 == 1) {
            deal(USDC, address(vault), ERC20(USDC).balanceOf(address(vault)) + 1);
            (,, inv) = _inv();
        }
        uint256 half = inv / 2; // USDC input is its own value
        assertEq(half * 2, inv, "trade value is exactly half of inventory");

        uint256 snap = vm.snapshotState();
        _buy(half);
        vm.revertToState(snap);

        vm.prank(sup);
        vm.expectRevert(_wrapped(ReserveHook.TradeExceedsHalfInventory.selector));
        router.swapExactInput(key, true, half + 1, 0, sup, block.timestamp);
    }

    /// The cap limits one pricing calculation. Several swaps in one transaction can move far more.
    function test_capIsPerSwapNotAggregate() public {
        _market(Cfg(10, 90, 200), 0);
        (,, uint256 inv0) = _inv();
        uint256 movedValue;
        for (uint256 i; i < 3; ++i) {
            (uint256 usdcTotal,, uint256 inv) = _inv();
            uint256 a = _maxSell(inv * 60 / 100, usdcTotal); // about 30% of inventory per swap
            movedValue += IStataToken(STATA).convertToAssets(a);
            _sell(a);
        }
        assertGt(movedValue * 2, inv0, "three swaps moved more than half of the starting inventory");
        emit log_named_uint("moved value as % of starting inventory", movedValue * 100 / inv0);

        // With the default exposure limit the same sequence is stopped by the exposure guard instead.
        _market(Cfg(10, 90, 200), 0);
        vault.setLimits(8_000, 10_000_000e6);
        bool stopped;
        for (uint256 i; i < 4 && !stopped; ++i) {
            (uint256 usdcTotal,, uint256 inv) = _inv();
            uint256 a = _maxSell(inv * 60 / 100, usdcTotal);
            vm.prank(sup);
            try router.swapExactInput(key, false, a, 0, sup, block.timestamp) {}
            catch {
                stopped = true;
            }
        }
        assertTrue(stopped, "the exposure limit stops a sequence the per-swap cap allows");
    }

    function validate(InventoryCurve.Params memory p) external pure {
        InventoryCurve.validate(p);
    }

    // Helpers

    function _market(Cfg memory cfg, uint256 seedPct) internal {
        vault = new ReserveVault(USDC, STATA, manager, address(this), address(this), lp);
        address h = address(FLAGS | (uint160(0x5000 + ++salt) << 144));
        deployCodeTo(
            "ReserveHook.sol:ReserveHook",
            abi.encode(manager, vault, USDC, STATA, InventoryCurve.Params(cfg.base, cfg.slope, cfg.max)),
            h
        );
        vault.setHook(h);
        vault.setLimits(10_000, 10_000_000e6);
        key = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), 0, 1, IHooks(h));
        manager.initialize(key, SQRT_PRICE_1_1);

        deal(USDC, lp, RESERVE);
        vm.startPrank(lp);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vault.deposit(RESERVE, lp);
        vm.stopPrank();
        deal(USDC, sup, 5_000_000e6);
        deal(STATA, sup, 5_000_000e6);

        uint256 seeded;
        while (seeded < seedPct) {
            uint256 chunk = seedPct - seeded > 30 ? 30 : seedPct - seeded;
            _sell(IStataToken(STATA).convertToShares(RESERVE * chunk / 100));
            seeded += chunk;
        }
    }

    function _sell(uint256 stataIn) internal {
        vm.prank(sup);
        router.swapExactInput(key, false, stataIn, 0, sup, block.timestamp);
    }

    function _buy(uint256 usdcIn) internal {
        vm.prank(sup);
        router.swapExactInput(key, true, usdcIn, 0, sup, block.timestamp);
    }

    /// Output received for executing `parts`, after which the state is rolled back.
    function _out(uint256[] memory parts, bool sells) internal returns (uint256 got) {
        uint256 snap = vm.snapshotState();
        address tok = sells ? USDC : STATA;
        uint256 before_ = ERC20(tok).balanceOf(sup);
        for (uint256 i; i < parts.length; ++i) {
            if (sells) _sell(parts[i]);
            else _buy(parts[i]);
        }
        got = ERC20(tok).balanceOf(sup) - before_;
        vm.revertToState(snap);
    }

    /// Partitions of `total` with exactly equal sum: 1 part, 2 equal, 5 uneven, 33 equal, 17 uneven.
    function _parts(uint256 total, uint256 kind) internal pure returns (uint256[] memory p) {
        if (kind == 0) return _weighted(total, _ones(1));
        if (kind == 1) return _weighted(total, _ones(2));
        if (kind == 3) return _weighted(total, _ones(33));
        uint256 n = kind == 2 ? 5 : 17;
        uint256[] memory w = new uint256[](n);
        uint256[5] memory fib = [uint256(1), 2, 3, 5, 8];
        for (uint256 i; i < n; ++i) {
            w[i] = kind == 2 ? fib[i] : i + 1;
        }
        return _weighted(total, w);
    }

    function _ones(uint256 n) internal pure returns (uint256[] memory w) {
        w = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            w[i] = 1;
        }
    }

    function _weighted(uint256 total, uint256[] memory w) internal pure returns (uint256[] memory p) {
        uint256 sumW;
        for (uint256 i; i < w.length; ++i) {
            sumW += w[i];
        }
        p = new uint256[](w.length);
        uint256 used;
        for (uint256 i; i + 1 < w.length; ++i) {
            p[i] = total * w[i] / sumW;
            used += p[i];
        }
        p[w.length - 1] = total - used; // the last part takes the remainder
    }

    /// Pre-trade inventory value: USDC plus StataToken at the exchange rate, both including claims.
    function _inv() internal view returns (uint256 usdcTotal, uint256 stataValue, uint256 inv) {
        (uint256 u, uint256 s) = vault.inventory();
        usdcTotal = u;
        stataValue = IStataToken(STATA).convertToAssets(s);
        inv = usdcTotal + stataValue;
    }

    function _amounts(bool sells) internal view returns (uint256 tiny, uint256 mid, uint256 max) {
        (uint256 usdcTotal, uint256 stataValue, uint256 inv) = _inv();
        tiny = TINY;
        if (sells) {
            max = _maxSell(inv, usdcTotal);
        } else {
            max = inv / 2;
            if (stataValue * 95 / 100 < max) max = stataValue * 95 / 100;
        }
        mid = max * 40 / 100;
    }

    /// Largest StataToken input worth at most half of `inv` and at most 95% of `usdcAvail` in USDC.
    function _maxSell(uint256 inv, uint256 usdcAvail) internal view returns (uint256) {
        uint256 lo;
        uint256 hi = inv * 2;
        while (lo < hi) {
            uint256 m = (lo + hi + 1) / 2;
            uint256 v = IStataToken(STATA).convertToAssets(m);
            if (v * 2 <= inv && (usdcAvail == type(uint256).max || v <= usdcAvail * 95 / 100)) lo = m;
            else hi = m - 1;
        }
        return lo;
    }

    function _wrapped(bytes4 reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(key.hooks),
            IHooks.beforeSwap.selector,
            abi.encodePacked(reason),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }
}
