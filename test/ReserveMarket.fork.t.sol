// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveHook} from "../src/ReserveHook.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";
import {IStataToken} from "../src/interfaces/IStataToken.sol";

interface IAddressesProvider {
    function getPoolConfigurator() external view returns (address);
    function getACLManager() external view returns (address);
    function getACLAdmin() external view returns (address);
}

interface IACLManager {
    function addEmergencyAdmin(address admin) external;
}

interface IPoolConfigurator {
    function setReservePause(address asset, bool paused) external;
    function setReservePause(address asset, bool paused, uint40 gracePeriod) external;
}

interface IStataDeposit {
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
}

/// Run with `forge test --fork-url $ETH_RPC_URL`. Uses the real Aave USDC StataToken and
/// the real v4 PoolManager on Ethereum; only the vault, hook and test router are deployed.
contract ReserveMarketForkTest is Test {
    using CurrencyLibrary for Currency;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant ADDRESSES_PROVIDER = 0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e;

    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint256 constant LP_DEPOSIT = 1_000_000e6;
    uint256 constant SUPPLY = 100_000e6;
    uint16 constant BASE = 10;
    uint16 constant SLOPE = 90;
    uint16 constant MAX = 200;

    IPoolManager manager = IPoolManager(POOL_MANAGER);
    PoolSwapTest router;
    ReserveVault vault;
    ReserveRouter prodRouter;
    ReserveHook hook;
    PoolKey key;
    address guardian = makeAddr("guardian");
    address lp = makeAddr("lp");
    address supplier = makeAddr("supplier");
    uint256 supplierShares;

    function setUp() public {
        require(USDC.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        vault = new ReserveVault(USDC, STATA, manager, address(this), guardian, lp);
        address hookAddr = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo(
            "ReserveHook.sol:ReserveHook",
            abi.encode(manager, vault, USDC, STATA, InventoryCurve.Params(BASE, SLOPE, MAX)),
            hookAddr
        );
        hook = ReserveHook(hookAddr);
        vault.setHook(hookAddr);

        key = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), 0, 1, IHooks(hookAddr));
        manager.initialize(key, 79228162514264337593543950336);
        router = new PoolSwapTest(manager);
        prodRouter = new ReserveRouter(manager);

        deal(USDC, lp, LP_DEPOSIT);
        vm.startPrank(lp);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vault.deposit(LP_DEPOSIT, lp);
        vm.stopPrank();

        // The supplier wraps USDC into StataToken, which supplies it to Aave.
        deal(USDC, supplier, SUPPLY + 100_000e6);
        vm.startPrank(supplier);
        ERC20(USDC).approve(STATA, type(uint256).max);
        supplierShares = IStataDeposit(STATA).deposit(SUPPLY, supplier);
        ERC20(USDC).approve(address(router), type(uint256).max);
        ERC20(STATA).approve(address(router), type(uint256).max);
        ERC20(USDC).approve(address(prodRouter), type(uint256).max);
        ERC20(STATA).approve(address(prodRouter), type(uint256).max);
        vm.stopPrank();
    }

    function test_supplierSellsStataWhileAaveRedemptionFails() public {
        _setUsdcReservePaused(true);
        assertEq(IStataToken(STATA).maxRedeem(supplier), 0, "Aave allows no redemption");
        vm.prank(supplier);
        vm.expectRevert();
        IStataToken(STATA).redeem(supplierShares, supplier, supplier);

        uint256 amountIn = 40_000e6;
        uint256 mid = IStataToken(STATA).convertToAssets(amountIn);
        uint256 expected = _expectedOut(true, amountIn);
        uint256 before_ = ERC20(USDC).balanceOf(supplier);
        uint256 navBefore = vault.nav();

        _sell(amountIn);

        uint256 received = ERC20(USDC).balanceOf(supplier) - before_;
        assertEq(received, expected);
        assertLt(received, mid, "the reserve charges a spread");
        assertGe(received, mid * (10_000 - MAX) / 10_000, "the spread is capped");
        assertGe(vault.nav(), navBefore);

        // The input sits as claims until settled. The hook itself holds nothing.
        (, uint256 stataLiquid) = vault.liquid();
        assertEq(stataLiquid, 0);
        assertEq(manager.balanceOf(address(vault), Currency.wrap(STATA).toId()), amountIn);
        assertEq(ERC20(USDC).balanceOf(address(hook)) + ERC20(STATA).balanceOf(address(hook)), 0);
    }

    function test_redeemReplenishesUsdcWhenLiquidityReturns() public {
        _setUsdcReservePaused(true);
        uint256 amountIn = 40_000e6;
        _sell(amountIn);

        assertEq(vault.redeemAvailable(), 0, "nothing redeems while Aave is constrained");
        (uint256 usdcMid, uint256 stataMid) = vault.liquid();
        assertEq(stataMid, amountIn, "claims were settled into tokens");

        _setUsdcReservePaused(false);
        uint256 navBefore = vault.nav();
        uint256 assets = vault.redeemAvailable();

        (uint256 usdcAfter, uint256 stataAfter) = vault.liquid();
        assertGt(assets, 0);
        assertEq(stataAfter, 0);
        assertEq(usdcAfter, usdcMid + assets);
        assertApproxEqAbs(vault.nav(), navBefore, 2);
    }

    function test_lpWithdrawsProportionalMix() public {
        _sell(40_000e6);
        vault.settleClaims();
        (uint256 usdcBal, uint256 stataBal) = vault.liquid();
        uint256 half = vault.shares(lp) / 2;
        uint256 total = vault.totalShares();

        vm.prank(lp);
        (uint256 usdcOut, uint256 stataOut) = vault.withdraw(half, lp);

        assertEq(usdcOut, usdcBal * half / total);
        assertEq(stataOut, stataBal * half / total);
        assertGt(usdcOut, 0);
        assertGt(stataOut, 0);
        assertEq(ERC20(STATA).balanceOf(lp), stataOut);

        uint256 rest = vault.shares(lp);
        vm.prank(lp);
        vault.withdraw(rest, lp);
        assertEq(vault.totalShares(), 0);
    }

    function test_depositRestrictedToFunderAndEmptyVault() public {
        address other = makeAddr("other");
        deal(USDC, other, 1_000e6);
        vm.startPrank(other);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vm.expectRevert(ReserveVault.Unauthorised.selector);
        vault.deposit(1_000e6, other);
        vm.stopPrank();

        // The funder cannot deposit again while shares exist.
        deal(USDC, lp, 1_000e6);
        vm.prank(lp);
        vm.expectRevert(ReserveVault.NotEmpty.selector);
        vault.deposit(1_000e6, lp);

        uint256 lpShares = vault.shares(lp);
        vm.startPrank(lp);
        vault.withdraw(lpShares, lp);

        // Even when empty, a stranger still cannot bootstrap, and shares cannot go to address(0).
        vm.expectRevert(ReserveVault.ZeroAddress.selector);
        vault.deposit(1_000e6, address(0));
        vault.deposit(1_000e6, lp);
        vm.stopPrank();
        assertEq(vault.shares(lp), 1_000e6);

        vm.expectRevert(ReserveVault.ZeroAddress.selector);
        new ReserveVault(USDC, STATA, manager, address(this), guardian, address(0));
    }

    function test_routerSwapPaysRecipientAndChargesPayer() public {
        address recipient = makeAddr("recipient");
        uint256 amountIn = 10_000e6;
        uint256 expected = _expectedOut(true, amountIn);
        uint256 payerBefore = ERC20(STATA).balanceOf(supplier);

        vm.prank(supplier);
        uint256 out = prodRouter.swapExactInput(key, false, amountIn, expected, recipient, block.timestamp);

        assertEq(out, expected);
        assertEq(ERC20(USDC).balanceOf(recipient), expected);
        assertEq(payerBefore - ERC20(STATA).balanceOf(supplier), amountIn);
        assertEq(ERC20(USDC).balanceOf(address(prodRouter)) + ERC20(STATA).balanceOf(address(prodRouter)), 0);
    }

    function test_routerRevertsOnInsufficientOutput() public {
        uint256 amountIn = 10_000e6;
        uint256 expected = _expectedOut(true, amountIn);
        uint256 stataBefore = ERC20(STATA).balanceOf(supplier);

        vm.prank(supplier);
        vm.expectRevert(abi.encodeWithSelector(ReserveRouter.TooLittleReceived.selector, expected, expected + 1));
        prodRouter.swapExactInput(key, false, amountIn, expected + 1, supplier, block.timestamp);

        assertEq(ERC20(STATA).balanceOf(supplier), stataBefore, "nothing was taken");
        assertEq(vault.totalShares(), LP_DEPOSIT);
        (uint256 usdcBal,) = vault.liquid();
        assertEq(usdcBal, LP_DEPOSIT, "vault untouched");
    }

    function test_routerRejectsExpiredZeroAmountAndZeroRecipient() public {
        uint256 now_ = block.timestamp;
        vm.startPrank(supplier);
        vm.expectRevert(ReserveRouter.Expired.selector);
        prodRouter.swapExactInput(key, false, 1_000e6, 0, supplier, now_ - 1);
        vm.expectRevert(ReserveRouter.ZeroAmount.selector);
        prodRouter.swapExactInput(key, false, 0, 0, supplier, now_);
        vm.expectRevert(ReserveRouter.ZeroRecipient.selector);
        prodRouter.swapExactInput(key, false, 1_000e6, 0, address(0), now_);
        vm.stopPrank();
    }

    function test_zeroOutputTradeReverts() public {
        // 1 unit of USDC converts to 0 StataToken units, so the hook rejects it before any inventory check.
        vm.prank(supplier);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, ReserveHook.ZeroOutput.selector));
        prodRouter.swapExactInput(key, true, 1, 0, supplier, block.timestamp);
    }

    function test_routerCannotSpendAnotherAccountsFunds() public {
        // The payer is msg.sender, so an account with no balance cannot trade with the supplier's approval.
        address thief = makeAddr("thief");
        vm.prank(thief);
        vm.expectRevert();
        prodRouter.swapExactInput(key, false, 10_000e6, 0, thief, block.timestamp);
        vm.prank(address(manager));
        vm.expectRevert();
        prodRouter.unlockCallback("");
    }

    /// USDC received for selling `total` StataToken in `parts` equal sales, then the state is rolled back.
    function _usdcForSales(uint256 total, uint256 parts) internal returns (uint256 received) {
        uint256 snap = vm.snapshotState();
        uint256 before_ = ERC20(USDC).balanceOf(supplier);
        for (uint256 i; i < parts; ++i) {
            _sell(total / parts);
        }
        received = ERC20(USDC).balanceOf(supplier) - before_;
        vm.revertToState(snap);
    }

    function test_largeSaleMatchesSplitSales() public {
        uint256 total = 80_000e6;
        uint256 large = _usdcForSales(total, 1);
        uint256 split4 = _usdcForSales(total, 4);
        uint256 split16 = _usdcForSales(total, 16);
        emit log_named_uint("large", large);
        emit log_named_uint("split x4", split4);
        emit log_named_uint("split x16", split16);

        // Each part rounds three times (conversion down, cost up, scaled cost up): at most three units per part.
        assertGe(large, split4, "the large order is not paid less than the splits");
        assertGe(large, split16, "the large order is not paid less than the splits");
        assertLe(large - split4, 3 * 4, "within three units per part (4 parts)");
        assertLe(large - split16, 3 * 16, "within three units per part (16 parts)");
    }

    function test_largePurchaseMatchesSplitPurchases() public {
        _sell(80_000e6);
        uint256 total = 40_000e6;
        uint256 large = _stataForPurchases(total, 1);
        uint256 split8 = _stataForPurchases(total, 8);
        emit log_named_uint("large", large);
        emit log_named_uint("split x8", split8);
        assertGe(large, split8, "the large order is not paid less than the splits");
        assertLe(large - split8, 3 * 8, "within three units per part (8 parts)");
    }

    function _stataForPurchases(uint256 totalUsdc, uint256 parts) internal returns (uint256 received) {
        uint256 snap = vm.snapshotState();
        uint256 before_ = ERC20(STATA).balanceOf(supplier);
        for (uint256 i; i < parts; ++i) {
            _buy(totalUsdc / parts);
        }
        received = ERC20(STATA).balanceOf(supplier) - before_;
        vm.revertToState(snap);
    }

    function testFuzz_navNeverDecreasesFromTrading(uint256 amount, bool reserveBuysStata) public {
        _sell(30_000e6);
        uint256 navBefore = vault.nav();
        uint256 tradeValue;
        if (reserveBuysStata) {
            amount = bound(amount, 1e3, supplierShares - 30_000e6);
            tradeValue = IStataToken(STATA).convertToAssets(amount);
            _sell(amount);
        } else {
            amount = bound(amount, 1e3, 30_000e6);
            tradeValue = amount;
            _buy(amount);
        }
        uint256 navAfter = vault.nav();
        assertGe(navAfter, navBefore, "trading never lowers vault value");
        assertLe(navAfter, navBefore + tradeValue * MAX / 10_000 + 2, "the gain is at most the spread cap");
    }

    function test_unauthorisedCallbacksRevert() public {
        SwapParams memory params = SwapParams(true, -1, 0);
        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.beforeSwap(address(this), key, params, "");
        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.afterSwap(address(this), key, params, BalanceDelta.wrap(0), "");

        vm.expectRevert(ReserveVault.Unauthorised.selector);
        vault.payOut(USDC, POOL_MANAGER, 1);
        vm.expectRevert(ReserveVault.Unauthorised.selector);
        vault.unlockCallback("");
        vm.expectRevert(ReserveVault.Unauthorised.selector);
        vault.setPaused(true);
        vm.expectRevert(ReserveVault.HookAlreadySet.selector);
        vault.setHook(address(1));

        vm.startPrank(makeAddr("stranger"));
        vm.expectRevert(ReserveVault.Unauthorised.selector);
        vault.setLimits(1, 1);
        vm.expectRevert(ReserveVault.Unauthorised.selector);
        vault.setGuardian(address(1));
        vm.stopPrank();
    }

    function test_pausedVaultRejectsSwaps() public {
        vm.prank(guardian);
        vault.setPaused(true);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, ReserveHook.Paused.selector));
        _sell(1_000e6);

        vm.prank(guardian);
        vault.setPaused(false);
        _sell(1_000e6);
    }

    function test_exposureLimitRejectsSwaps() public {
        vault.setLimits(100, 1_000_000e6);
        vm.expectRevert(_wrapped(IHooks.afterSwap.selector, ReserveHook.ExposureExceeded.selector));
        _sell(40_000e6);

        vault.setLimits(10_000, 1_000e6);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, ReserveHook.TradeTooLarge.selector));
        _sell(40_000e6);
    }

    function test_rejectsExactOutputAndForeignPools() public {
        vm.prank(supplier);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, ReserveHook.ExactOutputUnsupported.selector));
        router.swap(key, SwapParams(false, 1_000e6, TickMath.MAX_SQRT_PRICE - 1), _settings(), "");

        PoolKey memory foreign = PoolKey(Currency.wrap(USDC), Currency.wrap(WETH), 0, 1, IHooks(address(hook)));
        manager.initialize(foreign, 79228162514264337593543950336);
        vm.prank(supplier);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, ReserveHook.WrongPool.selector));
        router.swap(foreign, SwapParams(true, -1_000e6, TickMath.MIN_SQRT_PRICE + 1), _settings(), "");
    }

    function test_insufficientInventoryRejectsBuy() public {
        // The vault holds no StataToken until someone sells it some.
        vm.prank(supplier);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, ReserveHook.InsufficientInventory.selector));
        router.swap(key, SwapParams(true, -10_000e6, TickMath.MIN_SQRT_PRICE + 1), _settings(), "");
    }

    // Helpers

    function _sell(uint256 stataIn) internal {
        vm.prank(supplier);
        router.swap(key, SwapParams(false, -int256(stataIn), TickMath.MAX_SQRT_PRICE - 1), _settings(), "");
    }

    function _buy(uint256 usdcIn) internal {
        vm.prank(supplier);
        router.swap(key, SwapParams(true, -int256(usdcIn), TickMath.MIN_SQRT_PRICE + 1), _settings(), "");
    }

    function _settings() internal pure returns (PoolSwapTest.TestSettings memory) {
        return PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
    }

    /// The payout the curve gives for the vault's current inventory, mirroring the hook.
    function _expectedOut(bool reserveBuysStata, uint256 amountIn) internal view returns (uint256) {
        (uint256 usdcTotal, uint256 stataTotal) = vault.inventory();
        uint256 stataValue = IStataToken(STATA).convertToAssets(stataTotal);
        uint256 mid = reserveBuysStata
            ? IStataToken(STATA).convertToAssets(amountIn)
            : IStataToken(STATA).convertToShares(amountIn);
        uint256 tradeValue = reserveBuysStata ? mid : amountIn;
        uint256 cost = InventoryCurve.spreadCost(
            InventoryCurve.Params(BASE, SLOPE, MAX),
            reserveBuysStata ? stataValue : usdcTotal,
            vault.totalShares(),
            tradeValue
        );
        return mid - FixedPointMathLib.mulDivUp(mid, cost, tradeValue);
    }

    /// Pauses the Aave USDC reserve, which stops StataToken redemptions, as Aave's emergency admin would.
    function _setUsdcReservePaused(bool paused) internal {
        IAddressesProvider provider = IAddressesProvider(ADDRESSES_PROVIDER);
        address aclAdmin = provider.getACLAdmin();
        IACLManager acl = IACLManager(provider.getACLManager());
        IPoolConfigurator configurator = IPoolConfigurator(provider.getPoolConfigurator());
        vm.prank(aclAdmin);
        acl.addEmergencyAdmin(address(this));
        try configurator.setReservePause(USDC, paused) {}
        catch {
            configurator.setReservePause(USDC, paused, 0);
        }
    }

    /// The PoolManager wraps a reverting hook callback in WrappedError.
    function _wrapped(bytes4 callbackSelector, bytes4 reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            callbackSelector,
            abi.encodePacked(reason),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }
}
