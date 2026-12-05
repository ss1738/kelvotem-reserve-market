// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";
import {IStataToken} from "../src/interfaces/IStataToken.sol";

interface IAavePoolL {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);
    function getVirtualUnderlyingBalance(address asset) external view returns (uint128);
}

/// The StataToken entry point the supplier uses to acquire shares.
interface IStataDepositL {
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function previewDeposit(uint256 assets) external view returns (uint256 shares);
}

interface IAddressesProviderL {
    function getPool() external view returns (address);
    function getPoolConfigurator() external view returns (address);
    function getACLManager() external view returns (address);
    function getACLAdmin() external view returns (address);
}

interface IACLManagerL {
    function addRiskAdmin(address admin) external;
}

interface IPoolConfiguratorL {
    function setSupplyCap(address asset, uint256 newSupplyCap) external;
    function setBorrowCap(address asset, uint256 newBorrowCap) external;
}

/// Aave USDC liquidity exhaustion on a mainnet fork, with the reserve active and unpaused.
/// A borrower posts WETH and borrows every unit of free USDC in the Aave V3 USDC reserve. Run with
/// `forge test --fork-url $ETH_RPC_URL --match-contract AaveLiquidityExhaustion`.
///
/// This is the case the reserve exists for: StataToken is fully backed but cannot be redeemed,
/// because the USDC it is owed is lent out. The test drains liquidity, shows direct redemption
/// fails, sells StataToken to the reserve for USDC, partly then fully restores liquidity, and
/// redeems. Solvency and proportional LP ownership are checked after every step.
contract AaveLiquidityExhaustionForkTest is Test {
    using CurrencyLibrary for Currency;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant ADDRESSES_PROVIDER = 0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 constant DEPOSIT = 1_000_000e6;
    uint256 constant TOL = 3;

    IPoolManager manager = IPoolManager(POOL_MANAGER);
    IAavePoolL aave;
    IStataToken stata = IStataToken(STATA);
    ReserveVault vault;
    ReserveRouter router;
    PoolKey key;
    address lp = makeAddr("lp");
    address sup = makeAddr("supplier");
    address borrower = makeAddr("borrower");

    /// USDC the supplier deposited into the StataToken, and the shares it received.
    uint256 constant SUPPLIER_DEPOSIT = 500_000e6;
    uint256 supplierShares;

    /// Observed balance increases of the LP, not the values withdraw() returned.
    uint256 paidUsdc;
    uint256 paidStata;
    uint256 sharesWithdrawn;

    function setUp() public {
        require(USDC.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        aave = IAavePoolL(IAddressesProviderL(ADDRESSES_PROVIDER).getPool());

        vault = new ReserveVault(USDC, STATA, manager, address(this), makeAddr("guardian"), lp);
        address hookAddr = address(FLAGS | (uint160(0x4444) << 144));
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

        // The supplier gets StataToken the real way: USDC deposited through the StataToken into
        // Aave, while Aave still has liquidity. Only the USDC is injected.
        deal(USDC, sup, SUPPLIER_DEPOSIT);
        uint256 expectedShares = IStataDepositL(STATA).previewDeposit(SUPPLIER_DEPOSIT);
        uint256 aaveCashBefore = aave.getVirtualUnderlyingBalance(USDC);
        vm.startPrank(sup);
        ERC20(USDC).approve(STATA, SUPPLIER_DEPOSIT);
        supplierShares = IStataDepositL(STATA).deposit(SUPPLIER_DEPOSIT, sup);
        ERC20(STATA).approve(address(router), type(uint256).max);
        vm.stopPrank();
        assertEq(ERC20(USDC).balanceOf(sup), 0, "the supplier's whole USDC deposit was taken");
        assertEq(ERC20(STATA).balanceOf(sup), supplierShares, "the supplier holds exactly the minted shares");
        assertEq(supplierShares, expectedShares, "minted shares match previewDeposit");
        assertGt(supplierShares, 0);
        assertLe(stata.convertToAssets(supplierShares), SUPPLIER_DEPOSIT, "shares are worth no more than paid");
        assertApproxEqAbs(stata.convertToAssets(supplierShares), SUPPLIER_DEPOSIT, 2, "and at most 2 units less");
        assertEq(aave.getVirtualUnderlyingBalance(USDC) - aaveCashBefore, SUPPLIER_DEPOSIT, "the USDC reached Aave");
    }

    function test_liquidityExhaustion_supplierExitsThroughReserve() public {
        _check("start", _total());

        // 1. Drain: borrow every unit of free USDC in the Aave reserve.
        uint256 drained = _drainAaveUsdc();
        assertGt(drained, 1_000_000e6, "a real amount of liquidity was drained");
        assertEq(aave.getVirtualUnderlyingBalance(USDC), 0, "Aave has no free USDC");
        emit log_named_uint("fork block", block.number);
        emit log_named_uint("USDC drained from Aave", drained);
        emit log_named_uint("supplier USDC deposited into StataToken", SUPPLIER_DEPOSIT);
        emit log_named_uint("supplier StataToken shares received", supplierShares);

        // 2. Direct StataToken redemption is blocked although the reserve is active and unpaused.
        assertEq(stata.maxRedeem(sup), 0, "maxRedeem is zero for the supplier");
        uint256 supStata = ERC20(STATA).balanceOf(sup);
        uint256 supUsdc0 = ERC20(USDC).balanceOf(sup);
        vm.prank(sup);
        vm.expectRevert();
        stata.redeem(1_000e6, sup, sup);
        assertEq(ERC20(STATA).balanceOf(sup), supStata, "the failed redemption took no StataToken");
        assertEq(ERC20(USDC).balanceOf(sup), supUsdc0, "the failed redemption paid no USDC");

        // 3. The supplier sells StataToken to the reserve and receives USDC.
        uint256 sellAmount = 300_000e6;
        uint256 fairValue = stata.convertToAssets(sellAmount);
        uint256 v = _total();
        vm.prank(sup);
        uint256 out = router.swapExactInput(key, false, sellAmount, 0, sup, block.timestamp);
        assertEq(ERC20(USDC).balanceOf(sup) - supUsdc0, out, "the supplier received the quoted USDC");
        assertEq(supStata - ERC20(STATA).balanceOf(sup), sellAmount, "exactly the input was charged");
        assertEq(supStata, supplierShares, "the supplier sells shares it acquired by deposit");
        assertLt(out, fairValue, "the reserve paid below the exchange rate (spread kept by LPs)");
        assertGt(out, fairValue * 99 / 100, "the spread is under 1 percent");
        _check("sell while drained", v);
        emit log_named_uint("StataToken sold", sellAmount);
        emit log_named_uint("its value at the exchange rate", fairValue);
        emit log_named_uint("USDC paid by the reserve", out);

        // A second sale in the same drained state also clears.
        v = _total();
        vm.prank(sup);
        uint256 out2 = router.swapExactInput(key, false, 100_000e6, 0, sup, block.timestamp);
        assertGt(out2, 0);
        _check("second sell while drained", v);

        // The vault itself cannot redeem while drained: it keeps the StataToken.
        v = _total();
        assertEq(vault.redeemAvailable(), 0, "the vault cannot redeem while Aave is drained");
        (, uint256 vaultStata) = vault.liquid();
        assertEq(vaultStata, 400_000e6, "claims were settled into StataToken, none redeemed");
        _check("redeem attempt while drained", v);

        // The LP takes a partial exit while drained and gets a proportional mix of both tokens.
        _withdrawAndCheck(DEPOSIT / 10);
        _check("partial LP exit while drained", _total());

        // Drained Aave reserve accrues interest at 100 percent utilisation; StataToken value rises.
        uint256 navBeforeWarp = vault.nav();
        uint256 totalBeforeWarp = _total();
        vm.warp(block.timestamp + 1 days);
        assertGt(vault.nav(), navBeforeWarp, "StataToken held by the vault accrued yield while drained");
        _check("one day drained", totalBeforeWarp);
        assertEq(stata.maxRedeem(address(vault)), 0, "still nothing to redeem after a day");

        // 4a. Partial restore: repay less than the vault holds. The vault redeems exactly what Aave allows.
        uint256 partialRepay = 50_000e6;
        _repay(partialRepay);
        uint256 allowed = stata.maxRedeem(address(vault));
        (, vaultStata) = vault.liquid();
        assertGt(allowed, 0, "some StataToken is redeemable again");
        assertLt(allowed, vaultStata, "but less than the vault holds");
        v = _total();
        uint256 assetsPartial = vault.redeemAvailable();
        assertGt(assetsPartial, 0);
        assertLe(assetsPartial, partialRepay, "redeemed no more than the restored liquidity");
        (, uint256 vaultStataAfter) = vault.liquid();
        assertEq(vaultStata - vaultStataAfter, allowed, "redeemed exactly maxRedeem");
        _check("partial restore redeem", v);
        emit log_named_uint("partial restore: maxRedeem", allowed);
        emit log_named_uint("partial restore: USDC redeemed", assetsPartial);

        // 4b. Full restore: the borrower repays everything. The vault redeems the rest.
        _repay(type(uint256).max);
        assertGt(aave.getVirtualUnderlyingBalance(USDC), drained, "liquidity is back");
        v = _total();
        uint256 navBefore = vault.nav();
        assertGt(vault.redeemAvailable(), 0, "the vault redeems after liquidity returns");
        assertApproxEqAbs(vault.nav(), navBefore, TOL, "redemption does not change value");
        (, uint256 stataLeft) = vault.inventory();
        assertEq(stataLeft, 0, "all StataToken redeemed");
        _check("full restore redeem", v);

        // The LP exits completely and is whole.
        _withdrawAndCheck(vault.shares(lp));
        assertEq(vault.totalShares(), 0);
        (uint256 u, uint256 s) = vault.inventory();
        assertEq(u + s, 0, "vault is empty");
        assertEq(sharesWithdrawn, DEPOSIT);
        // The LP held nothing after its deposit, so its final balances are exactly the observed payouts.
        assertEq(ERC20(USDC).balanceOf(lp), paidUsdc, "LP USDC balance equals accumulated payouts");
        assertEq(ERC20(STATA).balanceOf(lp), paidStata, "LP StataToken balance equals accumulated payouts");
        assertGe(paidUsdc + stata.convertToAssets(paidStata), DEPOSIT, "the LP got back at least the deposit");
        emit log_named_uint("LP deposit", DEPOSIT);
        emit log_named_uint("LP received (USDC value)", paidUsdc + stata.convertToAssets(paidStata));
    }

    // Aave

    function _drainAaveUsdc() internal returns (uint256 amount) {
        IAddressesProviderL provider = IAddressesProviderL(ADDRESSES_PROVIDER);
        // Fork-only: lift the WETH supply cap so a single borrower can post enough collateral.
        address aclAdmin = provider.getACLAdmin();
        IACLManagerL acl = IACLManagerL(provider.getACLManager());
        IPoolConfiguratorL configurator = IPoolConfiguratorL(provider.getPoolConfigurator());
        vm.prank(aclAdmin);
        acl.addRiskAdmin(address(this));
        configurator.setSupplyCap(WETH, 0);
        // Existing USDC debt plus the free liquidity exceeds the live borrow cap, so lift it too.
        configurator.setBorrowCap(USDC, 0);

        amount = aave.getVirtualUnderlyingBalance(USDC);
        uint256 collateral = 3_000_000 ether;
        deal(WETH, borrower, collateral);
        vm.startPrank(borrower);
        ERC20(WETH).approve(address(aave), collateral);
        aave.supply(WETH, collateral, borrower, 0);
        aave.borrow(USDC, amount, 2, 0, borrower);
        vm.stopPrank();
        assertEq(ERC20(USDC).balanceOf(borrower), amount);
    }

    function _repay(uint256 amount) internal {
        deal(USDC, borrower, ERC20(USDC).balanceOf(borrower) + 10_000_000e6);
        vm.startPrank(borrower);
        ERC20(USDC).approve(address(aave), type(uint256).max);
        aave.repay(USDC, amount, 2, borrower);
        vm.stopPrank();
    }

    // Checks

    function _withdrawAndCheck(uint256 amount) internal {
        // Entitlement computed from raw token and claim balances, not from vault views.
        uint256 usdcHeld =
            ERC20(USDC).balanceOf(address(vault)) + manager.balanceOf(address(vault), Currency.wrap(USDC).toId());
        uint256 stataHeld =
            ERC20(STATA).balanceOf(address(vault)) + manager.balanceOf(address(vault), Currency.wrap(STATA).toId());
        uint256 total = vault.totalShares();
        uint256 expectedUsdc = usdcHeld * amount / total;
        uint256 expectedStata = stataHeld * amount / total;

        uint256 lpUsdcBefore = ERC20(USDC).balanceOf(lp);
        uint256 lpStataBefore = ERC20(STATA).balanceOf(lp);
        vm.prank(lp);
        (uint256 usdcOut, uint256 stataOut) = vault.withdraw(amount, lp);
        uint256 gotUsdc = ERC20(USDC).balanceOf(lp) - lpUsdcBefore;
        uint256 gotStata = ERC20(STATA).balanceOf(lp) - lpStataBefore;

        assertEq(gotUsdc, usdcOut, "LP USDC balance rose by the returned amount");
        assertEq(gotStata, stataOut, "LP StataToken balance rose by the returned amount");
        assertEq(gotUsdc, expectedUsdc, "USDC withdrawal is exactly the proportional entitlement");
        assertEq(gotStata, expectedStata, "StataToken withdrawal is exactly the proportional entitlement");
        paidUsdc += gotUsdc;
        paidStata += gotStata;
        sharesWithdrawn += amount;
    }

    /// Solvency: claims and tokens the vault reports are actually held, value (inventory plus
    /// payouts) did not fall, and LP shares are exactly accounted for.
    function _check(string memory step, uint256 valueBefore) internal view {
        (uint256 ub, uint256 sb) = vault.liquid();
        (uint256 u, uint256 s) = vault.inventory();
        assertEq(ub, ERC20(USDC).balanceOf(address(vault)), step);
        assertEq(sb, ERC20(STATA).balanceOf(address(vault)), step);
        assertEq(u - ub, manager.balanceOf(address(vault), Currency.wrap(USDC).toId()), step);
        assertEq(s - sb, manager.balanceOf(address(vault), Currency.wrap(STATA).toId()), step);
        // Every claim the vault holds is backed by tokens in the PoolManager.
        assertGe(ERC20(USDC).balanceOf(POOL_MANAGER), u - ub, step);
        assertGe(ERC20(STATA).balanceOf(POOL_MANAGER), s - sb, step);
        assertGe(_total() + TOL, valueBefore, string.concat("value fell: ", step));
        assertEq(vault.totalShares(), DEPOSIT - sharesWithdrawn, string.concat("total shares: ", step));
        assertEq(vault.shares(lp), vault.totalShares(), string.concat("LP owns all shares: ", step));
        // Value per share has not dropped below the 1 USDC the bootstrap deposit set.
        if (vault.totalShares() > 0) {
            assertGe(vault.nav() + TOL, vault.totalShares(), string.concat("NAV/share: ", step));
        }
    }

    function _total() internal view returns (uint256) {
        return vault.nav() + paidUsdc + stata.convertToAssets(paidStata);
    }
}
