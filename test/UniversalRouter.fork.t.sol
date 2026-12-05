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
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveHook} from "../src/ReserveHook.sol";

interface IUniversalRouterU {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2U {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IV4FeeAdapterU {
    function TOKEN_JAR() external view returns (address);
    function feeSetter() external view returns (address);
    function setPoolOverride(PoolId poolId, uint24 feeValue) external;
    function triggerFeeUpdate(PoolKey calldata key) external;
}

/// Exact-input swaps against the reserve pool through the deployed Universal Router 2.1.2 on a
/// mainnet fork, using its real v4 path: command V4_SWAP (0x10) with actions SWAP_EXACT_IN_SINGLE,
/// SETTLE_ALL and TAKE, empty hookData, and Permit2 for the payer's tokens. ReserveRouter is not
/// used for any swap here. Run with `forge test --fork-url $ETH_RPC_URL --match-contract UniversalRouter`.
contract UniversalRouterForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant STATA = 0xD4fa2D31b7968E448877f69A96DE69f5de8cD23E;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    /// Universal Router 2.1.2 and Permit2, from Uniswap's Ethereum mainnet deployments page.
    address constant UNIVERSAL_ROUTER = 0x23617e59A5925b2A4Bf75d73ff6711cD0b29De85;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint8 constant V4_SWAP = 0x10;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint24 constant FEE = 1000 | (1000 << 12);

    IPoolManager manager = IPoolManager(POOL_MANAGER);
    IUniversalRouterU ur = IUniversalRouterU(UNIVERSAL_ROUTER);
    IV4FeeAdapterU adapter;
    address jar;
    ReserveVault vault;
    PoolKey key;
    address lp = makeAddr("lp");
    address payer = makeAddr("payer");
    address recipient = makeAddr("recipient");

    function setUp() public {
        require(UNIVERSAL_ROUTER.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        adapter = IV4FeeAdapterU(manager.protocolFeeController());
        jar = adapter.TOKEN_JAR();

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

        deal(USDC, lp, 1_000_000e6);
        vm.startPrank(lp);
        ERC20(USDC).approve(address(vault), type(uint256).max);
        vault.deposit(1_000_000e6, lp);
        vm.stopPrank();

        deal(USDC, payer, 1_000_000e6);
        deal(STATA, payer, 1_000_000e6);
        vm.startPrank(payer);
        ERC20(USDC).approve(PERMIT2, type(uint256).max);
        ERC20(STATA).approve(PERMIT2, type(uint256).max);
        IPermit2U(PERMIT2).approve(USDC, UNIVERSAL_ROUTER, type(uint160).max, type(uint48).max);
        IPermit2U(PERMIT2).approve(STATA, UNIVERSAL_ROUTER, type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function test_bothDirections_zeroFee() public {
        _setFee(0);
        _sellThenBuy(0);
    }

    function test_bothDirections_withProtocolFee() public {
        _setFee(FEE);
        _sellThenBuy(1000);
    }

    /// Sells StataToken (oneForZero), then buys it back (zeroForOne) from the inventory the sale created.
    function _sellThenBuy(uint256 rate) internal {
        for (uint256 i; i < 2; ++i) {
            bool zeroForOne = i == 1;
            uint256 amountIn = 50_000e6;
            uint256 gross = _grossOut(zeroForOne, amountIn);
            uint256 fee = (gross * rate + 1e6 - 1) / 1e6;
            uint256 net = gross - fee;
            (address inT, address outT) = zeroForOne ? (USDC, STATA) : (STATA, USDC);

            uint256 payerBefore = ERC20(inT).balanceOf(payer);
            uint256 recBefore = ERC20(outT).balanceOf(recipient);
            uint256 jarBefore = ERC20(outT).balanceOf(jar);
            // The minimum is exactly the net output, so this also checks that the router sees net.
            _execute(zeroForOne, amountIn, net);
            assertEq(payerBefore - ERC20(inT).balanceOf(payer), amountIn, "payer debited exactly the input");
            assertEq(ERC20(outT).balanceOf(recipient) - recBefore, net, "recipient credited the net output");
            assertEq(ERC20(outT).balanceOf(jar) - jarBefore, fee, "TokenJar credited the protocol fee");
            assertEq(ERC20(inT).balanceOf(UNIVERSAL_ROUTER), 0, "router keeps no input");
            assertEq(ERC20(outT).balanceOf(UNIVERSAL_ROUTER), 0, "router keeps no output");
            emit log_named_uint(zeroForOne ? "UR buy: net to recipient" : "UR sell: net to recipient", net);
            emit log_named_uint("  protocol fee to TokenJar", fee);
        }
    }

    function test_minimumOutputEnforcedOnNet() public {
        _setFee(FEE);
        uint256 gross = _grossOut(false, 50_000e6);
        uint256 net = gross - (gross * 1000 + 1e6 - 1) / 1e6;
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IV4Router.V4TooLittleReceived.selector, gross, net));
        ur.execute(abi.encodePacked(V4_SWAP), _inputs(false, 50_000e6, gross), block.timestamp);
    }

    /// Exact output stays unsupported: the hook rejects it, and the router call reverts.
    function test_exactOutputRejected() public {
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_OUT_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(IV4Router.ExactOutputSingleParams(key, false, uint128(1_000e6), uint128(2_000e6), 0, ""));
        params[1] = abi.encode(key.currency1, uint256(2_000e6));
        params[2] = abi.encode(key.currency0, recipient, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        vm.prank(payer);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(key.hooks),
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(ReserveHook.ExactOutputUnsupported.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        ur.execute(abi.encodePacked(V4_SWAP), inputs, block.timestamp);
    }

    function _execute(bool zeroForOne, uint256 amountIn, uint256 minOut) internal {
        vm.prank(payer);
        ur.execute(abi.encodePacked(V4_SWAP), _inputs(zeroForOne, amountIn, minOut), block.timestamp);
    }

    function _inputs(bool zeroForOne, uint256 amountIn, uint256 minOut) internal view returns (bytes[] memory inputs) {
        (Currency inC, Currency outC) = zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE));
        bytes[] memory params = new bytes[](3);
        params[0] =
            abi.encode(IV4Router.ExactInputSingleParams(key, zeroForOne, uint128(amountIn), uint128(minOut), 0, ""));
        params[1] = abi.encode(inC, amountIn);
        // Amount 0 is OPEN_DELTA: take the whole credit, which is the swap's net output.
        params[2] = abi.encode(outC, recipient, uint256(0));
        inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
    }

    /// Gross output measured by the same Universal Router swap at a zero fee, in a reverted snapshot.
    function _grossOut(bool zeroForOne, uint256 amountIn) internal returns (uint256 gross) {
        uint256 snap = vm.snapshotState();
        _setFee(0);
        address outT = zeroForOne ? STATA : USDC;
        uint256 before = ERC20(outT).balanceOf(recipient);
        _execute(zeroForOne, amountIn, 0);
        gross = ERC20(outT).balanceOf(recipient) - before;
        vm.revertToState(snap);
    }

    function _setFee(uint24 fee) internal {
        vm.prank(adapter.feeSetter());
        adapter.setPoolOverride(key.toId(), fee);
        adapter.triggerFeeUpdate(key);
        (,, uint24 stored,) = manager.getSlot0(key.toId());
        assertEq(stored, fee);
    }
}
