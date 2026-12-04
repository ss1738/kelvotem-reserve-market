// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveHook} from "../src/ReserveHook.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";
import {IStataToken} from "../src/interfaces/IStataToken.sol";

interface IAddressesProviderS {
    function getPoolConfigurator() external view returns (address);
    function getACLManager() external view returns (address);
    function getACLAdmin() external view returns (address);
}

interface IACLManagerS {
    function addEmergencyAdmin(address admin) external;
}

interface IPoolConfiguratorS {
    function setReservePause(address asset, bool paused) external;
    function setReservePause(address asset, bool paused, uint40 gracePeriod) external;
}

/// Accounting across a whole life of the reserve on a mainnet fork: swaps in both directions, claim
/// settlement, redemptions (with the Aave USDC reserve paused and unpaused), partial LP withdrawals
/// and a final exit. Run with `forge test --fork-url $ETH_RPC_URL`.
///
/// Value tracked: `vault.nav()` (inventory at the StataToken exchange rate, claims included) plus
/// everything already paid out to the LP. Trading, settlement and redemption must not lower it.
contract StatefulAccountingForkTest is Test {
    using CurrencyLibrary for Currency;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant ADDRESSES_PROVIDER = 0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 constant DEPOSIT = 1_000_000e6;
    /// Whole-unit rounding allowed per step when comparing values (exchange-rate conversions floor).
    uint256 constant TOL = 3;

    IPoolManager manager = IPoolManager(POOL_MANAGER);
    ReserveVault vault;
    ReserveHook hook;
    ReserveRouter router;
    PoolKey key;
    address lp = makeAddr("lp");
    address sup = makeAddr("supplier");
    address guardian = makeAddr("guardian");

    // What the LP has been paid so far, and bookkeeping for the checks.
    uint256 paidUsdc;
    uint256 paidStata;
    uint256 sharesWithdrawn;
    uint256 swapsOk;
    uint256 swapsRejected;

    function setUp() public {
        require(USDC.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        vault = new ReserveVault(USDC, STATA, manager, address(this), guardian, lp);
        address hookAddr = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo(
            "ReserveHook.sol:ReserveHook",
            abi.encode(manager, vault, USDC, STATA, InventoryCurve.Params(10, 90, 200)),
            hookAddr
        );
        hook = ReserveHook(hookAddr);
        vault.setHook(hookAddr);
        key = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), 0, 1, IHooks(hookAddr));
        manager.initialize(key, SQRT_PRICE_1_1);
        router = new ReserveRouter(manager);

        deal(USDC, lp, DEPOSIT);
        vm.startPrank(lp);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vault.deposit(DEPOSIT, lp);
        vm.stopPrank();

        deal(USDC, sup, 50_000_000e6);
        deal(STATA, sup, 50_000_000e6);
        vm.startPrank(sup);
        ERC20(USDC).approve(address(router), type(uint256).max);
        ERC20(STATA).approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // Scripted lifecycle

    function test_scriptedLifecycle() public {
        // Constrain Aave so nothing can be redeemed, then sell StataToken to the reserve.
        _pauseAave(true);
        _sell(300_000e6);
        _sell(200_000e6);
        (uint256 usdcTokens, uint256 stataTokens) = vault.liquid();
        assertEq(stataTokens, 0, "the input sits as claims until settled");
        assertEq(manager.balanceOf(address(vault), Currency.wrap(STATA).toId()), 500_000e6);
        assertEq(vault.redeemAvailable(), 0, "nothing redeems while Aave is constrained");
        assertEq(
            manager.balanceOf(address(vault), Currency.wrap(STATA).toId()), 0, "redeemAvailable settled the claims"
        );
        (usdcTokens, stataTokens) = vault.liquid();
        assertEq(stataTokens, 500_000e6);

        // A buy pays out from claims or tokens. Then withdraw a quarter in kind.
        _buy(50_000e6);
        uint256 quarter = vault.shares(lp) / 4;
        (uint256 u, uint256 s) = vault.inventory();
        uint256 total = vault.totalShares();
        vm.prank(lp);
        (uint256 usdcOut, uint256 stataOut) = vault.withdraw(quarter, lp);
        assertEq(usdcOut, u * quarter / total, "USDC share is exactly proportional");
        assertEq(stataOut, s * quarter / total, "StataToken share is exactly proportional");
        assertGt(stataOut, 0, "the LP is paid some of both tokens while Aave is constrained");
        paidUsdc += usdcOut;
        paidStata += stataOut;

        // Aave recovers, the vault redeems what it holds, and the LP exits.
        _pauseAave(false);
        uint256 navBefore = vault.nav();
        assertGt(vault.redeemAvailable(), 0);
        assertApproxEqAbs(vault.nav(), navBefore, TOL, "redemption does not change value");
        (, uint256 stataLeft) = vault.inventory();
        assertEq(stataLeft, 0);

        uint256 rest = vault.shares(lp);
        vm.prank(lp);
        (usdcOut, stataOut) = vault.withdraw(rest, lp);
        paidUsdc += usdcOut;
        paidStata += stataOut;
        assertEq(stataOut, 0);
        _assertEmpty();
        assertGe(
            paidUsdc + IStataToken(STATA).convertToAssets(paidStata), DEPOSIT, "the LP did not lose value to trading"
        );
    }

    /// Swaps the hook must refuse leave every balance and claim untouched, and the market still works after.
    function test_rejectedSwapsChangeNothing() public {
        (uint256 u, uint256 s) = vault.inventory();
        assertEq(s, 0);
        // More than half of inventory value: TradeExceedsHalfInventory.
        _trySwapExpectReject(true, u * 6 / 10);
        _trySwapExpectReject(false, IStataToken(STATA).convertToShares(u * 6 / 10));
        // Selling StataToken into an empty StataToken side is fine, but buying more than held is not:
        // the vault holds no StataToken, so a buy has nothing to pay out.
        _trySwapExpectReject(true, 1_000e6);
        assertEq(swapsOk, 0);
        assertEq(swapsRejected, 3);
        // The market still trades after rejections.
        _sell(10_000e6);
        _checkAfterStep(0, _total());
    }

    function _trySwapExpectReject(bool buyStata, uint256 amountIn) internal {
        uint256 before_ = swapsRejected;
        _trySwap(buyStata, amountIn);
        assertEq(swapsRejected, before_ + 1, "the swap was expected to be rejected");
    }

    // Fuzzed sequences

    /// forge-config: default.fuzz.runs = 40
    function testFuzz_randomSequence(uint256 seed) public {
        // Every sequence starts with a successful sale so that claims exist.
        _sell(vault.nav() * 20 / 100);
        ++swapsOk;
        _checkAfterStep(0, _total());

        for (uint256 i = 1; i <= 24; ++i) {
            uint256 valueBefore = _total();
            _step(uint256(keccak256(abi.encode(seed, i))));
            _checkAfterStep(i, valueBefore);
        }

        // Aave recovers, then the LP exits completely.
        _pauseAave(false);
        uint256 v = _total();
        vault.redeemAvailable();
        assertGe(_total() + TOL, v, "final redemption does not lower value");
        uint256 rest = vault.shares(lp);
        if (rest > 0) {
            vm.prank(lp);
            (uint256 uo, uint256 so) = vault.withdraw(rest, lp);
            paidUsdc += uo;
            paidStata += so;
            sharesWithdrawn += rest;
        }
        _assertEmpty();
        assertEq(sharesWithdrawn, DEPOSIT, "every share was withdrawn exactly once");
        // Everything the LP received, valued at the exchange rate, is at least the deposit less rounding.
        assertGe(
            paidUsdc + IStataToken(STATA).convertToAssets(paidStata) + TOL * 26,
            DEPOSIT,
            "the LP got back its deposit, up to rounding"
        );
    }

    function _step(uint256 r) internal {
        uint256 kind = r % 8;
        uint256 pct = 1 + (r >> 8) % 60;
        (,, uint256 inv) = _inventoryValue();
        if (kind <= 2) {
            _trySwap(false, IStataToken(STATA).convertToShares(inv * pct / 100));
        } else if (kind == 3) {
            _trySwap(true, inv * pct / 100);
        } else if (kind == 4) {
            vault.settleClaims();
            assertEq(manager.balanceOf(address(vault), Currency.wrap(USDC).toId()), 0);
            assertEq(manager.balanceOf(address(vault), Currency.wrap(STATA).toId()), 0);
        } else if (kind == 5) {
            vault.redeemAvailable();
        } else if (kind == 6) {
            _pauseAave(!aavePaused);
        } else {
            _tryWithdraw(1 + (r >> 16) % 30);
        }
    }

    function _tryWithdraw(uint256 pct) internal {
        uint256 shares = vault.shares(lp);
        uint256 amount = shares * pct / 100;
        if (amount == 0) return;
        (uint256 u, uint256 s) = vault.inventory();
        uint256 total = vault.totalShares();
        vm.prank(lp);
        (uint256 usdcOut, uint256 stataOut) = vault.withdraw(amount, lp);
        assertEq(usdcOut, u * amount / total, "USDC withdrawal is exactly proportional");
        assertEq(stataOut, s * amount / total, "StataToken withdrawal is exactly proportional");
        paidUsdc += usdcOut;
        paidStata += stataOut;
        sharesWithdrawn += amount;
    }

    /// A swap either succeeds or is rejected by a known guard and changes nothing.
    function _trySwap(bool buyStata, uint256 amountIn) internal {
        if (amountIn == 0) return;
        bytes32 stateBefore = _stateHash();
        vm.prank(sup);
        try router.swapExactInput(key, buyStata, amountIn, 0, sup, block.timestamp) {
            ++swapsOk;
        } catch (bytes memory err) {
            ++swapsRejected;
            assertTrue(_isKnownGuard(err), "a swap reverted for an unexpected reason");
            assertEq(_stateHash(), stateBefore, "a rejected swap changed the vault's state");
        }
    }

    function _isKnownGuard(bytes memory err) internal pure returns (bool) {
        bytes4 outer;
        assembly {
            outer := mload(add(err, 32))
        }
        if (outer == ReserveRouter.ZeroOutput.selector) return true;
        if (outer != CustomRevert.WrappedError.selector) return false;
        bytes memory data = new bytes(err.length - 4);
        for (uint256 i; i < data.length; ++i) {
            data[i] = err[i + 4];
        }
        (,, bytes memory reason,) = abi.decode(data, (address, bytes4, bytes, bytes));
        if (reason.length < 4) return false;
        bytes4 sel;
        assembly {
            sel := mload(add(reason, 32))
        }
        return sel == ReserveHook.ExposureExceeded.selector || sel == ReserveHook.InsufficientInventory.selector
            || sel == ReserveHook.TradeTooLarge.selector || sel == ReserveHook.TradeExceedsHalfInventory.selector
            || sel == ReserveHook.ZeroOutput.selector;
    }

    // Checks

    function _checkAfterStep(uint256 step, uint256 valueBefore) internal {
        // 1. The hook and the router never keep tokens or claims.
        for (uint256 i; i < 2; ++i) {
            address t = i == 0 ? USDC : STATA;
            assertEq(ERC20(t).balanceOf(address(hook)), 0, "hook holds tokens");
            assertEq(ERC20(t).balanceOf(address(router)), 0, "router holds tokens");
            assertEq(manager.balanceOf(address(hook), Currency.wrap(t).toId()), 0, "hook holds claims");
            assertEq(manager.balanceOf(address(router), Currency.wrap(t).toId()), 0, "router holds claims");
        }
        // 2. Share bookkeeping: the funder owns everything that has not been withdrawn.
        assertEq(vault.totalShares(), DEPOSIT - sharesWithdrawn, "total shares");
        assertEq(vault.shares(lp), vault.totalShares(), "the funder owns all shares");
        // 3. Value (inventory plus what was paid out) never falls, beyond rounding.
        assertGe(_total() + TOL, valueBefore, string.concat("value fell at step ", vm.toString(step)));
    }

    function _assertEmpty() internal view {
        assertEq(vault.totalShares(), 0, "shares remain");
        (uint256 u, uint256 s) = vault.inventory();
        assertEq(u, 0, "USDC remains in the vault or as claims");
        assertEq(s, 0, "StataToken remains in the vault or as claims");
        assertEq(ERC20(USDC).balanceOf(address(vault)) + ERC20(STATA).balanceOf(address(vault)), 0);
    }

    // Helpers

    bool aavePaused;

    function _total() internal view returns (uint256) {
        return vault.nav() + paidUsdc + IStataToken(STATA).convertToAssets(paidStata);
    }

    function _inventoryValue() internal view returns (uint256 usdcTotal, uint256 stataValue, uint256 inv) {
        (uint256 u, uint256 s) = vault.inventory();
        usdcTotal = u;
        stataValue = IStataToken(STATA).convertToAssets(s);
        inv = usdcTotal + stataValue;
    }

    function _stateHash() internal view returns (bytes32) {
        (uint256 u, uint256 s) = vault.inventory();
        (uint256 ub, uint256 sb) = vault.liquid();
        return keccak256(
            abi.encode(
                u,
                s,
                ub,
                sb,
                vault.totalShares(),
                ERC20(USDC).balanceOf(address(manager)),
                ERC20(STATA).balanceOf(address(manager))
            )
        );
    }

    function _sell(uint256 stataIn) internal {
        vm.prank(sup);
        router.swapExactInput(key, false, stataIn, 0, sup, block.timestamp);
    }

    function _buy(uint256 usdcIn) internal {
        vm.prank(sup);
        router.swapExactInput(key, true, usdcIn, 0, sup, block.timestamp);
    }

    /// Pauses or unpauses the Aave USDC reserve (which stops StataToken redemptions) on the fork.
    function _pauseAave(bool paused) internal {
        IAddressesProviderS provider = IAddressesProviderS(ADDRESSES_PROVIDER);
        address aclAdmin = provider.getACLAdmin();
        IACLManagerS acl = IACLManagerS(provider.getACLManager());
        IPoolConfiguratorS configurator = IPoolConfiguratorS(provider.getPoolConfigurator());
        vm.prank(aclAdmin);
        acl.addEmergencyAdmin(address(this));
        try configurator.setReservePause(USDC, paused) {}
        catch {
            configurator.setReservePause(USDC, paused, 0);
        }
        aavePaused = paused;
    }
}
