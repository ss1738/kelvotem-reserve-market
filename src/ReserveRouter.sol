// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// Exact-input router for the reserve pool. The payer is always the caller, so nobody can
/// spend another account's approval. Output goes to an explicit recipient. ERC-20 tokens only.
contract ReserveRouter is IUnlockCallback {
    using SafeTransferLib for ERC20;

    IPoolManager public immutable poolManager;

    struct Callback {
        address payer;
        address recipient;
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    error NotPoolManager();
    error Expired();
    error ZeroAmount();
    error ZeroRecipient();
    error ZeroOutput();
    error TooLittleReceived(uint256 received, uint256 minimum);

    constructor(IPoolManager manager_) {
        poolManager = manager_;
    }

    /// Sells `amountIn` of the input token and sends at least `amountOutMinimum` of the other
    /// token to `recipient`. Reverts after `deadline`. Returns the amount received.
    function swapExactInput(
        PoolKey calldata key,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOutMinimum,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut) {
        if (block.timestamp > deadline) revert Expired();
        if (amountIn == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroRecipient();
        bytes memory result = poolManager.unlock(
            abi.encode(Callback(msg.sender, recipient, key, zeroForOne, amountIn, amountOutMinimum))
        );
        amountOut = abi.decode(result, (uint256));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        Callback memory c = abi.decode(raw, (Callback));

        BalanceDelta delta = poolManager.swap(
            c.key,
            SwapParams(
                c.zeroForOne,
                -int256(c.amountIn),
                c.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );
        (Currency inCur, Currency outCur, int128 inDelta, int128 outDelta) = c.zeroForOne
            ? (c.key.currency0, c.key.currency1, delta.amount0(), delta.amount1())
            : (c.key.currency1, c.key.currency0, delta.amount1(), delta.amount0());

        uint256 amountOut = outDelta > 0 ? uint256(uint128(outDelta)) : 0;
        if (amountOut == 0) revert ZeroOutput();
        if (amountOut < c.amountOutMinimum) revert TooLittleReceived(amountOut, c.amountOutMinimum);

        // The payer owes exactly what the swap took. Pay it, then send the output out.
        uint256 owed = inDelta < 0 ? uint256(uint128(-inDelta)) : 0;
        poolManager.sync(inCur);
        ERC20(Currency.unwrap(inCur)).safeTransferFrom(c.payer, address(poolManager), owed);
        poolManager.settle();
        poolManager.take(outCur, c.recipient, amountOut);
        return abi.encode(amountOut);
    }
}
