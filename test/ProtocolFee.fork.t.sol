// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveHook} from "../src/ReserveHook.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";
import {IStataToken} from "../src/interfaces/IStataToken.sol";

/// The live mainnet V4FeeAdapter (PoolManager.protocolFeeController()). Only what the tests use.
interface IV4FeeAdapterP {
    struct CollectParams {
        Currency currency;
        uint256 amount;
    }

    function TOKEN_JAR() external view returns (address);
    function feeSetter() external view returns (address);
    function getFee(PoolKey memory key) external view returns (uint24);
    function setPoolOverride(PoolId poolId, uint24 feeValue) external;
    function triggerFeeUpdate(PoolKey calldata key) external;
    function collect(CollectParams[] calldata params) external;
}

interface IPoolManagerOwnerP {
    function owner() external view returns (address);
    function setProtocolFeeController(address controller) external;
}

/// A controller with no TOKEN_JAR function.
contract NoJarController {}

/// A controller whose TOKEN_JAR is the zero address.
contract ZeroJarController {
    function TOKEN_JAR() external pure returns (address) {
        return address(0);
    }
}

/// A controller whose TOKEN_JAR returns fewer than 32 bytes.
contract ShortJarController {
    fallback() external {
        assembly {
            mstore(0, 0)
            return(0, 1)
        }
    }
}

/// A controller whose TOKEN_JAR returns a word that is not a valid address (high bits set).
contract DirtyJarController {
    fallback() external {
        assembly {
            mstore(0, not(0))
            return(0, 32)
        }
    }
}

/// Protocol-fee handling of the reserve pool on a mainnet fork. Fees are set the way governance sets
/// them: the live V4FeeAdapter's fee setter sets a pool override, anyone triggers the update, and
/// the PoolManager stores the fee in slot0. Run with
/// `forge test --fork-url $ETH_RPC_URL --match-contract ProtocolFeeForkTest`.
///
/// The hook takes the whole swap through its before-swap delta, so the PoolManager computes no
/// protocol fee itself (v4-core Pool.swap returns early when the amount left to swap is zero). The
/// hook therefore charges the pool's directional protocol fee on the gross output, rounded up, and
/// sends it to the controller's TokenJar, as Uniswap's custom-accounting ProtocolFees does.
///
/// Oracle for every check: the gross output is measured by the same swap at a zero fee (reverted
/// snapshot), and the fee is ceil(gross * rate / 1e6) computed here, not with the production code.
contract ProtocolFeeForkTest is Test {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 constant DEPOSIT = 1_000_000e6;
    /// 1000 pips (0.1%, the v4 maximum) in both directions.
    uint24 constant FEE = 1000 | (1000 << 12);

    IPoolManager manager = IPoolManager(POOL_MANAGER);
    IV4FeeAdapterP adapter;
    address jar;
    ReserveVault vault;
    ReserveRouter router;
    PoolKey key;
    address hookAddr;
    address lp = makeAddr("lp");
    address sup = makeAddr("supplier");
    address recipient = makeAddr("recipient");

    struct Observed {
        uint256 payerPaid;
        uint256 recipientGot;
        uint256 jarGot;
        uint256 vaultInGain;
        uint256 vaultOutLoss;
        int256 navChange;
        int256 managerInChange;
        int256 managerOutChange;
        uint256 accruedChange;
    }

    function setUp() public {
        require(USDC.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        adapter = IV4FeeAdapterP(manager.protocolFeeController());
        require(address(adapter).code.length > 0, "PoolManager has no fee controller on this fork");
        jar = adapter.TOKEN_JAR();

        vault = new ReserveVault(USDC, STATA, manager, address(this), makeAddr("guardian"), lp);
        hookAddr = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo(
            "ReserveHook.sol:ReserveHook",
            abi.encode(manager, vault, USDC, STATA, InventoryCurve.Params(10, 90, 200)),
            hookAddr
        );
        vault.setHook(hookAddr);
        key = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), 0, 1, IHooks(hookAddr));
        manager.initialize(key, SQRT_PRICE_1_1);
        router = new ReserveRouter(manager);

        deal(USDC, lp, DEPOSIT);
        vm.startPrank(lp);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vault.deposit(DEPOSIT, lp);
        vm.stopPrank();

        deal(USDC, sup, 1_000_000e6);
        deal(STATA, sup, 1_000_000e6);
        vm.startPrank(sup);
        ERC20(USDC).approve(address(router), type(uint256).max);
        ERC20(STATA).approve(address(router), type(uint256).max);
        vm.stopPrank();

        // Give the vault StataToken so the buy direction has inventory to pay from.
        vm.prank(sup);
        router.swapExactInput(key, false, 200_000e6, 0, sup, block.timestamp);
    }

    // Live configuration

    /// The live policy assigns this hook no fee: it is custom-accounting and does not self-classify.
    function test_livePolicyGivesThisPoolNoFee() public view {
        assertEq(adapter.getFee(key), 0, "live adapter fee for the reserve pool");
        (,, uint24 protocolFee,) = manager.getSlot0(key.toId());
        assertEq(protocolFee, 0);
    }

    // Fee amounts

    function test_zeroFee_recipientGetsGrossAndJarNothing() public {
        _setFee(key, 0);
        for (uint256 i; i < 2; ++i) {
            bool zeroForOne = i == 1;
            uint256 gross = _grossOut(zeroForOne, 50_000e6);
            Observed memory o = _swap(zeroForOne, 50_000e6, 0);
            _assertCharged(o, 50_000e6, gross, 0);
        }
    }

    function test_nonzeroFee_bothDirections() public {
        _setFee(key, FEE);
        for (uint256 i; i < 2; ++i) {
            bool zeroForOne = i == 1;
            uint256 gross = _grossOut(zeroForOne, 50_000e6);
            uint256 fee = _ceilFee(gross, 1000);
            assertGt(fee, 0);
            Observed memory o = _swap(zeroForOne, 50_000e6, 0);
            _assertCharged(o, 50_000e6, gross, fee);
            emit log_named_uint(zeroForOne ? "buy: gross output" : "sell: gross output", gross);
            emit log_named_uint("  protocol fee to TokenJar", o.jarGot);
            emit log_named_uint("  net to recipient", o.recipientGot);
        }
    }

    /// zeroForOne (lower 12 bits) 300 pips, oneForZero (upper 12 bits) 700 pips.
    function test_directionalFeesUseTheirOwnRate() public {
        uint24 fee = 300 | (700 << 12);
        _setFee(key, fee);
        uint256 grossBuy = _grossOut(true, 40_000e6);
        Observed memory buy = _swap(true, 40_000e6, 0);
        _assertCharged(buy, 40_000e6, grossBuy, _ceilFee(grossBuy, 300));

        uint256 grossSell = _grossOut(false, 40_000e6);
        Observed memory sell = _swap(false, 40_000e6, 0);
        _assertCharged(sell, 40_000e6, grossSell, _ceilFee(grossSell, 700));
        assertTrue(_ceilFee(grossSell, 700) != _ceilFee(grossSell, 300), "the rates are distinguishable");
    }

    /// Small trades: the fee is rounded up, so any nonzero rate on a nonzero output charges at least 1.
    function test_smallAmountsRoundFeeUp() public {
        _setFee(key, FEE);
        uint256[4] memory sizes = [uint256(10_000), 123_457, 999_999, 1_000_000];
        for (uint256 j; j < sizes.length; ++j) {
            for (uint256 i; i < 2; ++i) {
                bool zeroForOne = i == 1;
                uint256 gross = _grossOut(zeroForOne, sizes[j]);
                uint256 fee = _ceilFee(gross, 1000);
                assertGe(fee, 1, "a nonzero rate charges at least one unit");
                assertLe(fee, gross / 1000 + 1, "and at most one unit above the exact fee");
                Observed memory o = _swap(zeroForOne, sizes[j], 0);
                _assertCharged(o, sizes[j], gross, fee);
            }
        }
    }

    /// Fuzz: any rate in both directions and small to medium sizes match ceil(gross * rate / 1e6).
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_feeMatchesFormula(uint16 rate0, uint16 rate1, uint256 amountIn, bool zeroForOne) public {
        rate0 = uint16(bound(rate0, 0, 1000));
        rate1 = uint16(bound(rate1, 0, 1000));
        amountIn = bound(amountIn, 10_000, 100_000e6);
        _setFee(key, uint24(rate0) | (uint24(rate1) << 12));
        uint256 gross = _grossOut(zeroForOne, amountIn);
        Observed memory o = _swap(zeroForOne, amountIn, 0);
        _assertCharged(o, amountIn, gross, _ceilFee(gross, zeroForOne ? rate0 : rate1));
    }

    /// A gross output of one unit at a nonzero fee leaves nothing for the recipient: the hook rejects it.
    function test_netOutputZeroIsRejected() public {
        // Find the smallest input whose zero-fee gross output is exactly one unit.
        uint256 amountIn;
        for (uint256 a = 1; a < 100; ++a) {
            if (_grossOutOrZero(false, a) == 1) {
                amountIn = a;
                break;
            }
        }
        assertGt(amountIn, 0, "found an input with a one-unit gross output");
        emit log_named_uint("input with one-unit gross output (sell)", amountIn);

        _setFee(key, FEE);
        vm.prank(sup);
        vm.expectRevert(_wrapped(abi.encodeWithSelector(ReserveHook.ZeroOutput.selector)));
        router.swapExactInput(key, false, amountIn, 0, recipient, block.timestamp);

        // At a zero fee the same trade goes through and pays one unit.
        _setFee(key, 0);
        vm.prank(sup);
        assertEq(router.swapExactInput(key, false, amountIn, 0, recipient, block.timestamp), 1);
    }

    /// The router's minimum applies to the net output: the gross output as minimum fails with a fee.
    function test_minimumOutputFailsBecauseOfFee() public {
        _setFee(key, FEE);
        uint256 gross = _grossOut(false, 50_000e6);
        uint256 net = gross - _ceilFee(gross, 1000);
        vm.prank(sup);
        vm.expectRevert(abi.encodeWithSelector(ReserveRouter.TooLittleReceived.selector, net, gross));
        router.swapExactInput(key, false, 50_000e6, gross, recipient, block.timestamp);

        // Exactly the net output as minimum succeeds.
        Observed memory o = _swap(false, 50_000e6, net);
        assertEq(o.recipientGot, net);
    }

    /// A configured fee changed between two swaps: each swap pays the fee in force at the time.
    function test_feeChangeBetweenSwaps() public {
        uint24[3] memory fees = [uint24(200 | (200 << 12)), uint24(900 | (50 << 12)), uint24(0)];
        for (uint256 k; k < fees.length; ++k) {
            _setFee(key, fees[k]);
            uint256 gross = _grossOut(false, 30_000e6);
            Observed memory o = _swap(false, 30_000e6, 0);
            _assertCharged(o, 30_000e6, gross, _ceilFee(gross, fees[k] >> 12));
        }
    }

    // Destination

    /// With a nonzero fee and a controller that names no TokenJar, swaps revert instead of waiving
    /// the fee. With a zero fee no lookup happens and swaps continue. Restoring the controller restores
    /// fee collection.
    function test_unavailableDestinationRevertsInsteadOfWaiving() public {
        _setFee(key, FEE);
        IPoolManagerOwnerP pm = IPoolManagerOwnerP(POOL_MANAGER);
        address owner = pm.owner();
        address[3] memory controllers = [address(0), address(new NoJarController()), address(new ZeroJarController())];
        bytes memory err = _wrapped(abi.encodeWithSelector(ReserveHook.ProtocolFeeRecipientUnavailable.selector));

        for (uint256 i; i < controllers.length; ++i) {
            vm.prank(owner);
            pm.setProtocolFeeController(controllers[i]);
            for (uint256 d; d < 2; ++d) {
                vm.prank(sup);
                vm.expectRevert(err);
                router.swapExactInput(key, d == 1, 10_000e6, 0, recipient, block.timestamp);
            }
        }

        // The fee in slot0 is still set. With the controller back, fees are collected again.
        vm.prank(owner);
        pm.setProtocolFeeController(address(adapter));
        uint256 gross = _grossOut(false, 10_000e6);
        Observed memory o = _swap(false, 10_000e6, 0);
        _assertCharged(o, 10_000e6, gross, _ceilFee(gross, 1000));
    }

    /// Malformed TOKEN_JAR answers fail closed with the same error as a missing destination.
    function test_malformedDestinationRevertsWithTheSameError() public {
        _setFee(key, FEE);
        IPoolManagerOwnerP pm = IPoolManagerOwnerP(POOL_MANAGER);
        address owner = pm.owner();
        address[2] memory controllers = [address(new ShortJarController()), address(new DirtyJarController())];
        bytes memory err = _wrapped(abi.encodeWithSelector(ReserveHook.ProtocolFeeRecipientUnavailable.selector));
        for (uint256 i; i < controllers.length; ++i) {
            vm.prank(owner);
            pm.setProtocolFeeController(controllers[i]);
            vm.prank(sup);
            vm.expectRevert(err);
            router.swapExactInput(key, false, 10_000e6, 0, recipient, block.timestamp);
        }
    }

    /// A failed destination lookup rolls back every effect of the swap. LP withdrawal and redemption
    /// do not depend on the fee and keep working. Restoring the controller restores swaps.
    function test_failedLookupRollsBackAndLpCanStillExit() public {
        _setFee(key, FEE);
        IPoolManagerOwnerP pm = IPoolManagerOwnerP(POOL_MANAGER);
        address owner = pm.owner();
        vm.prank(owner);
        pm.setProtocolFeeController(address(0));

        for (uint256 d; d < 2; ++d) {
            bytes32 before = _stateHash();
            vm.prank(sup);
            try router.swapExactInput(key, d == 1, 10_000e6, 0, recipient, block.timestamp) {
                revert("the swap should have reverted");
            } catch (bytes memory reason) {
                assertEq(reason, _wrapped(abi.encodeWithSelector(ReserveHook.ProtocolFeeRecipientUnavailable.selector)));
            }
            // The hook had already minted claims and moved tokens when the lookup failed; the revert
            // undoes all of it. (Foundry's recordLogs also captures logs of reverted frames, so the
            // state, not the event log, is what is compared.)
            assertEq(_stateHash(), before, "a failed lookup left no effect");
        }

        // The LP can still withdraw a proportional share while fee-paying swaps fail.
        vault.settleClaims();
        uint256 usdcHeld = ERC20(USDC).balanceOf(address(vault));
        uint256 stataHeld = ERC20(STATA).balanceOf(address(vault));
        uint256 total = vault.totalShares();
        uint256 amount = total / 4;
        vm.prank(lp);
        (uint256 usdcOut, uint256 stataOut) = vault.withdraw(amount, lp);
        assertEq(usdcOut, usdcHeld * amount / total);
        assertEq(stataOut, stataHeld * amount / total);
        assertEq(ERC20(USDC).balanceOf(lp), usdcOut);
        assertEq(ERC20(STATA).balanceOf(lp), stataOut);
        // Redemption through Aave does not depend on the fee either.
        assertGt(vault.redeemAvailable(), 0);

        // Restoring the controller restores fee-paying swaps.
        vm.prank(owner);
        pm.setProtocolFeeController(address(adapter));
        uint256 gross = _grossOut(false, 10_000e6);
        Observed memory o = _swap(false, 10_000e6, 0);
        _assertCharged(o, 10_000e6, gross, _ceilFee(gross, 1000));
    }

    function _stateHash() internal view returns (bytes32) {
        (uint256 u, uint256 st) = vault.inventory();
        (uint256 ub, uint256 sb) = vault.liquid();
        (,, uint24 fee,) = manager.getSlot0(key.toId());
        return keccak256(
            abi.encode(
                u,
                st,
                ub,
                sb,
                vault.totalShares(),
                ERC20(USDC).balanceOf(sup),
                ERC20(STATA).balanceOf(sup),
                ERC20(USDC).balanceOf(recipient),
                ERC20(STATA).balanceOf(recipient),
                ERC20(USDC).balanceOf(jar),
                ERC20(STATA).balanceOf(jar),
                ERC20(USDC).balanceOf(POOL_MANAGER),
                ERC20(STATA).balanceOf(POOL_MANAGER),
                ERC20(USDC).balanceOf(hookAddr) + ERC20(STATA).balanceOf(hookAddr),
                fee
            )
        );
    }

    // Canonical pool only (O1)

    /// Another key with the same currencies and hook but LP fee 3000 and tick spacing 60 used to reach
    /// the same vault with its own (zero) protocol fee. It is rejected in both directions.
    function test_alternativeKey_fee3000_tick60_rejected() public {
        _assertAlternativeKeyRejected(3000, 60);
    }

    /// Only the LP fee differs from the canonical key.
    function test_alternativeKey_feeChanged_rejected() public {
        _assertAlternativeKeyRejected(3000, 1);
    }

    /// Only the tick spacing differs from the canonical key.
    function test_alternativeKey_tickSpacingChanged_rejected() public {
        _assertAlternativeKeyRejected(0, 60);
    }

    function _assertAlternativeKeyRejected(uint24 lpFee, int24 tickSpacing) internal {
        _setFee(key, FEE);
        PoolKey memory other = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), lpFee, tickSpacing, IHooks(hookAddr));
        manager.initialize(other, SQRT_PRICE_1_1);
        bytes memory err = _wrapped(abi.encodeWithSelector(ReserveHook.WrongPool.selector));

        for (uint256 d; d < 2; ++d) {
            bytes32 before = _fullStateHash();
            vm.prank(sup);
            vm.expectRevert(err);
            router.swapExactInput(other, d == 1, 10_000e6, 0, recipient, block.timestamp);
            assertEq(_fullStateHash(), before, "a rejected key changed balances, claims, shares or fees");
        }

        // The canonical pool still trades and pays its configured fee.
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 1;
            uint256 gross = _grossOut(zeroForOne, 10_000e6);
            Observed memory o = _swap(zeroForOne, 10_000e6, 0);
            _assertCharged(o, 10_000e6, gross, _ceilFee(gross, 1000));
            assertGt(o.jarGot, 0);
        }
    }

    /// `_stateHash` plus the vault's PoolManager claims and the LP's shares, stated explicitly.
    function _fullStateHash() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                _stateHash(),
                manager.balanceOf(address(vault), Currency.wrap(USDC).toId()),
                manager.balanceOf(address(vault), Currency.wrap(STATA).toId()),
                vault.shares(lp)
            )
        );
    }

    /// A zero fee never looks up a destination, so a missing controller does not block trading.
    function test_zeroFeeNeedsNoDestination() public {
        _setFee(key, 0);
        uint256 gross = _grossOut(true, 10_000e6);
        IPoolManagerOwnerP pm = IPoolManagerOwnerP(POOL_MANAGER);
        vm.prank(pm.owner());
        pm.setProtocolFeeController(address(0));
        Observed memory o = _swap(true, 10_000e6, 0);
        _assertCharged(o, 10_000e6, gross, 0);
    }

    // Control

    /// Control: a hookless pool with the same protocol fee accrues it in the PoolManager on the input
    /// currency, and the adapter collects it to the TokenJar.
    function test_controlHooklessPoolAccruesProtocolFee() public {
        PoolKey memory plain = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), 500, 10, IHooks(address(0)));
        manager.initialize(plain, SQRT_PRICE_1_1);
        PoolModifyLiquidityTest liq = new PoolModifyLiquidityTest(manager);
        PoolSwapTest swapper = new PoolSwapTest(manager);
        deal(USDC, address(this), 10_000_000e6);
        deal(STATA, address(this), 10_000_000e6);
        ERC20(USDC).approve(address(liq), type(uint256).max);
        ERC20(STATA).approve(address(liq), type(uint256).max);
        ERC20(USDC).approve(address(swapper), type(uint256).max);
        ERC20(STATA).approve(address(swapper), type(uint256).max);
        liq.modifyLiquidity(plain, ModifyLiquidityParams(-600, 600, 1e13, 0), "");

        _setFee(plain, FEE);
        uint256 amountIn = 10_000e6;

        for (uint256 i; i < 2; ++i) {
            bool zeroForOne = i == 0;
            Currency inC = zeroForOne ? plain.currency0 : plain.currency1;
            uint256 acc = manager.protocolFeesAccrued(inC);
            swapper.swap(
                plain,
                SwapParams(
                    zeroForOne,
                    -int256(amountIn),
                    zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                ),
                PoolSwapTest.TestSettings(false, false),
                ""
            );
            uint256 accrued = manager.protocolFeesAccrued(inC) - acc;
            emit log_named_uint(
                zeroForOne ? "control: USDC in, protocol fee accrued" : "control: StataToken in, accrued", accrued
            );
            assertApproxEqAbs(accrued, amountIn * 1000 / 1e6, 1, "0.1% of the input accrues to the protocol");

            uint256 jarBefore = ERC20(Currency.unwrap(inC)).balanceOf(jar);
            IV4FeeAdapterP.CollectParams[] memory c = new IV4FeeAdapterP.CollectParams[](1);
            c[0] = IV4FeeAdapterP.CollectParams(inC, accrued);
            adapter.collect(c);
            assertEq(ERC20(Currency.unwrap(inC)).balanceOf(jar) - jarBefore, accrued, "collected to the TokenJar");
        }
    }

    // Helpers

    function _ceilFee(uint256 gross, uint256 rate) internal pure returns (uint256) {
        return (gross * rate + 1e6 - 1) / 1e6;
    }

    /// Gross output of a swap: the same swap at a zero fee, in a snapshot that is then reverted.
    function _grossOut(bool zeroForOne, uint256 amountIn) internal returns (uint256 gross) {
        uint256 snap = vm.snapshotState();
        _setFee(key, 0);
        Observed memory o = _swap(zeroForOne, amountIn, 0);
        gross = o.recipientGot;
        assertEq(gross, o.vaultOutLoss, "at a zero fee the recipient gets everything the vault paid");
        vm.revertToState(snap);
    }

    function _grossOutOrZero(bool zeroForOne, uint256 amountIn) internal returns (uint256 gross) {
        uint256 snap = vm.snapshotState();
        _setFee(key, 0);
        vm.prank(sup);
        try router.swapExactInput(key, zeroForOne, amountIn, 0, recipient, block.timestamp) returns (uint256 out) {
            gross = out;
        } catch {}
        vm.revertToState(snap);
    }

    struct Balances {
        uint256 payer;
        uint256 recipient;
        uint256 jar;
        uint256 managerIn;
        uint256 managerOut;
        uint256 accrued;
        uint256 vaultIn;
        uint256 vaultOut;
        uint256 nav;
    }

    function _balances(address inT, address outT) internal view returns (Balances memory b) {
        b.payer = ERC20(inT).balanceOf(sup);
        b.recipient = ERC20(outT).balanceOf(recipient);
        b.jar = ERC20(outT).balanceOf(jar);
        // PoolManager tokens not owed to the vault as claims. A payout may first redeem the vault's
        // claims on the output token, so the raw PoolManager balance alone is not conserved.
        b.managerIn = ERC20(inT).balanceOf(POOL_MANAGER) - manager.balanceOf(address(vault), Currency.wrap(inT).toId());
        b.managerOut =
            ERC20(outT).balanceOf(POOL_MANAGER) - manager.balanceOf(address(vault), Currency.wrap(outT).toId());
        b.accrued = manager.protocolFeesAccrued(Currency.wrap(inT)) + manager.protocolFeesAccrued(Currency.wrap(outT));
        (uint256 u, uint256 st) = vault.inventory();
        (b.vaultIn, b.vaultOut) = inT == USDC ? (u, st) : (st, u);
        b.nav = vault.nav();
    }

    function _swap(bool zeroForOne, uint256 amountIn, uint256 minOut) internal returns (Observed memory o) {
        (address inT, address outT) = zeroForOne ? (USDC, STATA) : (STATA, USDC);
        Balances memory a = _balances(inT, outT);
        vm.prank(sup);
        uint256 out = router.swapExactInput(key, zeroForOne, amountIn, minOut, recipient, block.timestamp);
        Balances memory b = _balances(inT, outT);

        o.payerPaid = a.payer - b.payer;
        o.recipientGot = b.recipient - a.recipient;
        o.jarGot = b.jar - a.jar;
        o.vaultInGain = b.vaultIn - a.vaultIn;
        o.vaultOutLoss = a.vaultOut - b.vaultOut;
        o.navChange = int256(b.nav) - int256(a.nav);
        o.managerInChange = int256(b.managerIn) - int256(a.managerIn);
        o.managerOutChange = int256(b.managerOut) - int256(a.managerOut);
        o.accruedChange = b.accrued - a.accrued;
        assertEq(out, o.recipientGot, "router return equals the recipient's balance increase");
        _assertNothingStuck();
    }

    /// Every unit is accounted for: payer -> vault (as claims), vault -> recipient + TokenJar.
    function _assertCharged(Observed memory o, uint256 amountIn, uint256 gross, uint256 fee) internal pure {
        assertEq(o.payerPaid, amountIn, "payer charged exactly the input");
        assertEq(o.vaultInGain, amountIn, "vault gained exactly the input");
        assertEq(o.vaultOutLoss, gross, "vault paid exactly the gross output");
        assertEq(o.jarGot, fee, "TokenJar received exactly the protocol fee");
        assertEq(o.recipientGot, gross - fee, "recipient received gross minus fee");
        assertGe(o.navChange, 0, "vault value did not fall");
        assertEq(o.managerInChange, 0, "PoolManager input tokens rose exactly by the vault's new claims");
        assertEq(
            o.managerOutChange, 0, "PoolManager output tokens net of vault claims unchanged: gross in, net plus fee out"
        );
        assertEq(o.accruedChange, 0, "the fee is paid to the TokenJar directly, not accrued in the PoolManager");
    }

    function _assertNothingStuck() internal view {
        for (uint256 i; i < 2; ++i) {
            address t = i == 0 ? USDC : STATA;
            assertEq(ERC20(t).balanceOf(hookAddr), 0, "hook holds tokens");
            assertEq(ERC20(t).balanceOf(address(router)), 0, "router holds tokens");
            assertEq(manager.balanceOf(hookAddr, Currency.wrap(t).toId()), 0, "hook holds claims");
        }
    }

    function _wrapped(bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            hookAddr,
            IHooks.beforeSwap.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// Sets a pool's protocol fee the way governance does: fee-setter override, then a permissionless trigger.
    function _setFee(PoolKey memory k, uint24 fee) internal {
        vm.prank(adapter.feeSetter());
        adapter.setPoolOverride(k.toId(), fee);
        adapter.triggerFeeUpdate(k);
        (,, uint24 stored,) = manager.getSlot0(k.toId());
        assertEq(stored, fee, "fee pushed to the PoolManager");
    }
}
