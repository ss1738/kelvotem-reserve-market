// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveVault} from "../src/ReserveVault.sol";
import {ReserveRouter} from "../src/ReserveRouter.sol";

contract BoundaryToken is ERC20 {
    constructor(string memory name) ERC20(name, name, 6) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// A StataToken stand-in whose exchange rate adds a fixed offset to any nonzero amount, so a test
/// can place the converted amount exactly at a boundary. Redemption is never available.
contract BoundaryStata is BoundaryToken {
    uint256 public offset;

    constructor() BoundaryToken("STATA") {}

    function setOffset(uint256 o) external {
        offset = o;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        return shares == 0 ? 0 : shares + offset;
    }

    function convertToShares(uint256 assets) external view returns (uint256) {
        return assets > offset ? assets - offset : 0;
    }

    function maxRedeem(address) external pure returns (uint256) {
        return 0;
    }
}

/// Boundary of the hook's checked conversion of the net output to int128, on a local PoolManager
/// with stand-in tokens. Real token supplies are far below 2^127; the stand-ins let the swap reach
/// it. The curve runs with a zero spread (base, slope and max all 0) and no protocol fee, so the
/// output equals the converted input exactly. No RPC needed.
contract OutputCastBoundaryTest is Test {
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint256 constant INT128_MAX = uint256(uint128(type(int128).max));
    address constant USDC_ADDR = address(0x1000);
    address constant STATA_ADDR = address(0x2000);

    PoolManager manager;
    ReserveVault vault;
    ReserveRouter router;
    PoolKey key;
    address hookAddr;
    BoundaryStata stata;
    BoundaryToken usdc;
    address lp = makeAddr("lp");
    address seller = makeAddr("seller");
    address recipient = makeAddr("recipient");

    function setUp() public {
        manager = new PoolManager(address(this));
        deployCodeTo("OutputCastBoundary.t.sol:BoundaryToken", abi.encode("USDC"), USDC_ADDR);
        deployCodeTo("OutputCastBoundary.t.sol:BoundaryStata", "", STATA_ADDR);
        usdc = BoundaryToken(USDC_ADDR);
        stata = BoundaryStata(STATA_ADDR);

        vault = new ReserveVault(USDC_ADDR, STATA_ADDR, manager, address(this), makeAddr("guardian"), lp);
        hookAddr = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo(
            "ReserveHook.sol:ReserveHook",
            abi.encode(IPoolManager(address(manager)), vault, USDC_ADDR, STATA_ADDR, InventoryCurve.Params(0, 0, 0)),
            hookAddr
        );
        vault.setHook(hookAddr);
        vault.setLimits(8_000, type(uint256).max);
        key = PoolKey(Currency.wrap(USDC_ADDR), Currency.wrap(STATA_ADDR), 0, 1, IHooks(hookAddr));
        manager.initialize(key, SQRT_PRICE_1_1);
        router = new ReserveRouter(manager);

        // 2^130 USDC of LP capital: the sale below is under half of it and the StataToken share stays low.
        usdc.mint(lp, 1 << 130);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1 << 130, lp);
        vm.stopPrank();

        stata.mint(seller, 1 << 128);
        vm.prank(seller);
        stata.approve(address(router), type(uint256).max);
    }

    /// Net output exactly int128.max is accepted and paid in full.
    function test_netOutputAtInt128MaxIsPaid() public {
        stata.setOffset(1);
        uint256 amountIn = INT128_MAX - 1; // converts to INT128_MAX
        vm.prank(seller);
        uint256 out = router.swapExactInput(key, false, amountIn, 0, recipient, block.timestamp);
        assertEq(out, INT128_MAX);
        assertEq(usdc.balanceOf(recipient), INT128_MAX);
    }

    /// Net output of 2^127 is one above the bound: the hook reverts with SafeCastOverflow before any effect.
    function test_netOutputOneAboveInt128MaxReverts() public {
        stata.setOffset(1);
        _expectOverflow(INT128_MAX); // converts to 2^127
    }

    /// Net output far above the bound (2^128 + 5, which a bare uint128 cast would truncate to 5) reverts.
    function test_netOutputThatWouldTruncateReverts() public {
        uint256 amountIn = INT128_MAX;
        stata.setOffset((1 << 128) + 5 - amountIn);
        usdc.mint(address(vault), 1 << 131); // enough inventory to pay it
        _expectOverflow(amountIn);
    }

    function _expectOverflow(uint256 amountIn) internal {
        uint256 sellerBefore = stata.balanceOf(seller);
        (uint256 u0, uint256 s0) = vault.inventory();
        // The check runs before any effect: the vault pays nothing out and nothing is settled or minted.
        // (Without it, the PoolManager's own checked cast in settle() would still revert, but only after
        // the vault had transferred the output.)
        vm.expectCall(address(vault), abi.encodeWithSelector(ReserveVault.payOut.selector), 0);
        vm.expectCall(address(manager), abi.encodeWithSelector(IPoolManager.settle.selector), 0);
        vm.expectCall(address(manager), abi.encodeWithSelector(IPoolManager.mint.selector), 0);
        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                hookAddr,
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(SafeCast.SafeCastOverflow.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        router.swapExactInput(key, false, amountIn, 0, recipient, block.timestamp);
        (uint256 u1, uint256 s1) = vault.inventory();
        assertEq(u1, u0);
        assertEq(s1, s0);
        assertEq(stata.balanceOf(seller), sellerBefore);
        assertEq(usdc.balanceOf(recipient), 0);
    }
}
