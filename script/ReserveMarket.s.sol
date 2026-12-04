// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {console2} from "forge-std/console2.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {HookMiner} from "@uniswap/v4-hooks/utils/HookMiner.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveHook} from "../src/ReserveHook.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";

interface IStataDeposit {
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
}

/// Mines a flagged address for ReserveHook and deploys ReserveVault, ReserveHook and ReserveRouter
/// against the live Ethereum PoolManager, Aave USDC StataToken and USDC.
///
/// `simulate()` runs a whole cycle in-process on a fork and needs no key and no broadcast.
/// `run()` deploys through the CREATE2 deployer proxy and is meant for a local fork node. Do not
/// point either at mainnet with `--broadcast`: this prototype is unaudited.
contract ReserveMarketScript is Script, StdCheats {
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    IPoolManager constant MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    /// The deployer `forge script` uses for `new Contract{salt: ...}()` while broadcasting.
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    struct Deployment {
        ReserveVault vault;
        ReserveHook hook;
        ReserveRouter router;
        PoolKey key;
        bytes32 salt;
    }

    struct CycleResult {
        Deployment deployment;
        uint256 bootstrapDeposit;
        uint256 stataSold;
        uint256 usdcReceived;
        uint256 stataRedeemed;
        uint256 usdcFromRedeem;
        uint256 usdcWithdrawn;
        uint256 stataWithdrawn;
    }

    /// Deploys through the CREATE2 proxy. The broadcaster becomes the vault owner and calls `setHook`.
    /// Optional environment variables: GUARDIAN, BOOTSTRAP_FUNDER (default: the broadcaster),
    /// BASE_BIPS, SLOPE_BIPS, MAX_BIPS (default 10, 90, 200).
    function run() external returns (Deployment memory d) {
        vm.startBroadcast();
        (, address broadcaster,) = vm.readCallers();
        InventoryCurve.Params memory p = parseParams(
            vm.envOr("BASE_BIPS", uint256(10)), vm.envOr("SLOPE_BIPS", uint256(90)), vm.envOr("MAX_BIPS", uint256(200))
        );
        d = _deploy(
            CREATE2_DEPLOYER,
            broadcaster,
            vm.envOr("GUARDIAN", broadcaster),
            vm.envOr("BOOTSTRAP_FUNDER", broadcaster),
            p
        );
        vm.stopBroadcast();
        console2.log("vault ", address(d.vault));
        console2.log("hook  ", address(d.hook));
        console2.log("router", address(d.router));
        console2.log("salt  ", uint256(d.salt));
    }

    error ValueTooLarge(string name, uint256 value);

    /// Narrows raw pricing values to uint16 without wrapping, then applies the curve's own limits.
    /// A value such as 65536 reverts here instead of silently becoming 0.
    function parseParams(uint256 baseBips, uint256 slopeBips, uint256 maxBips)
        public
        pure
        returns (InventoryCurve.Params memory p)
    {
        if (baseBips > type(uint16).max) revert ValueTooLarge("BASE_BIPS", baseBips);
        if (slopeBips > type(uint16).max) revert ValueTooLarge("SLOPE_BIPS", slopeBips);
        if (maxBips > type(uint16).max) revert ValueTooLarge("MAX_BIPS", maxBips);
        p = InventoryCurve.Params(uint16(baseBips), uint16(slopeBips), uint16(maxBips));
        InventoryCurve.validate(p);
    }

    /// Deploys and runs one cycle on a fork: bootstrap deposit, a swap that sells StataToken for
    /// USDC, a redemption of the vault's StataToken through Aave, and a full LP withdrawal.
    function simulate() external returns (CycleResult memory r) {
        address guardian = vm.addr(uint256(keccak256("guardian")));
        address funder = vm.addr(uint256(keccak256("bootstrap funder")));
        address supplier = vm.addr(uint256(keccak256("supplier")));

        // A pranked deployer address deploys and owns everything. It is the CREATE2 deployer for the hook.
        // Script contract addresses are ephemeral, so `address(this)` is not used.
        address deployer = vm.addr(uint256(keccak256("deployer")));
        vm.startPrank(deployer);
        r.deployment = _deploy(deployer, deployer, guardian, funder, InventoryCurve.Params(10, 90, 200));
        vm.stopPrank();
        ReserveVault vault = r.deployment.vault;
        PoolKey memory key = r.deployment.key;

        // 1. Bootstrap deposit by the designated funder.
        r.bootstrapDeposit = 1_000_000e6;
        deal(USDC, funder, r.bootstrapDeposit);
        vm.startPrank(funder);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vault.deposit(r.bootstrapDeposit, funder);
        vm.stopPrank();

        // 2. A supplier wraps USDC into StataToken, then sells it to the reserve for USDC.
        deal(USDC, supplier, 100_000e6);
        vm.startPrank(supplier);
        ERC20(USDC).approve(STATA, type(uint256).max);
        r.stataSold = IStataDeposit(STATA).deposit(100_000e6, supplier);
        ERC20(STATA).approve(address(r.deployment.router), type(uint256).max);
        uint256 usdcBefore = ERC20(USDC).balanceOf(supplier);
        r.deployment.router.swapExactInput(key, false, r.stataSold, 1, supplier, block.timestamp);
        r.usdcReceived = ERC20(USDC).balanceOf(supplier) - usdcBefore;
        vm.stopPrank();

        // 3. Anyone can redeem the StataToken the vault now holds, through Aave.
        (, uint256 stataHeld) = vault.inventory();
        r.stataRedeemed = stataHeld;
        r.usdcFromRedeem = vault.redeemAvailable();

        // 4. The funder withdraws all shares.
        uint256 shares = vault.shares(funder);
        uint256 usdcBeforeW = ERC20(USDC).balanceOf(funder);
        uint256 stataBeforeW = ERC20(STATA).balanceOf(funder);
        vm.prank(funder);
        vault.withdraw(shares, funder);
        r.usdcWithdrawn = ERC20(USDC).balanceOf(funder) - usdcBeforeW;
        r.stataWithdrawn = ERC20(STATA).balanceOf(funder) - stataBeforeW;

        _check(r, vault);
        console2.log("hook address       ", address(r.deployment.hook));
        console2.log("salt               ", uint256(r.deployment.salt));
        console2.log("bootstrap deposit  ", r.bootstrapDeposit);
        console2.log("StataToken sold    ", r.stataSold);
        console2.log("USDC received      ", r.usdcReceived);
        console2.log("StataToken redeemed", r.stataRedeemed);
        console2.log("USDC from redeem   ", r.usdcFromRedeem);
        console2.log("USDC withdrawn     ", r.usdcWithdrawn);
        console2.log("StataToken withdrawn", r.stataWithdrawn);
    }

    /// Mines a salt so the hook address carries the required flag bits, then deploys everything.
    /// `create2Deployer` must be the address that performs the `new ReserveHook{salt: ...}` call.
    function _deploy(
        address create2Deployer,
        address owner,
        address guardian,
        address funder,
        InventoryCurve.Params memory p
    ) internal returns (Deployment memory d) {
        d.vault = new ReserveVault(USDC, STATA, MANAGER, owner, guardian, funder);
        bytes memory args = abi.encode(MANAGER, d.vault, USDC, STATA, p);
        address expected;
        (expected, d.salt) = HookMiner.find(create2Deployer, FLAGS, type(ReserveHook).creationCode, args);
        d.hook = new ReserveHook{salt: d.salt}(MANAGER, d.vault, USDC, STATA, p);
        require(address(d.hook) == expected, "hook deployed to an unexpected address");
        require(uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK == FLAGS, "hook address flags are wrong");

        d.vault.setHook(address(d.hook));
        d.router = new ReserveRouter(MANAGER);
        d.key = PoolKey(Currency.wrap(USDC), Currency.wrap(STATA), 0, 1, IHooks(address(d.hook)));
        MANAGER.initialize(d.key, SQRT_PRICE_1_1);
    }

    function _check(CycleResult memory r, ReserveVault vault) internal view {
        require(r.usdcReceived > 0, "the swap paid nothing");
        require(r.stataRedeemed > 0, "the vault held no StataToken to redeem");
        require(r.usdcFromRedeem > 0, "redemption returned nothing");
        require(vault.totalShares() == 0, "shares remain after the full withdrawal");
        (uint256 usdcLeft, uint256 stataLeft) = vault.inventory();
        require(stataLeft == 0, "StataToken remains in the vault");
        require(usdcLeft <= 1, "USDC remains in the vault");
        require(r.usdcWithdrawn + 1 >= r.bootstrapDeposit, "the funder lost more than rounding");
    }
}
