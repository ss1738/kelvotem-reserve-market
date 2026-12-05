// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ProtocolFeeLibrary} from "@uniswap/v4-core/src/libraries/ProtocolFeeLibrary.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {BaseHook} from "@uniswap/v4-hooks/base/BaseHook.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {InventoryCurve} from "./InventoryCurve.sol";
import {ReserveVault} from "./ReserveVault.sol";
import {IStataToken} from "./interfaces/IStataToken.sol";

/// The PoolManager's protocol fee controller (Uniswap's V4FeeAdapter) names where fees go.
interface IProtocolFeeAdapter {
    function TOKEN_JAR() external view returns (address);
}

/// Trades exact-input swaps of USDC and StataToken against the vault's inventory instead
/// of pool liquidity. The hook takes the whole swap amount through its before-swap delta,
/// so the pool itself needs no liquidity. Pool key: currency0 = USDC, currency1 = StataToken.
contract ReserveHook is BaseHook {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using ProtocolFeeLibrary for uint24;

    /// The one pool this hook serves: (USDC, StataToken, POOL_FEE, POOL_TICK_SPACING, this hook).
    uint24 public constant POOL_FEE = 0;
    int24 public constant POOL_TICK_SPACING = 1;

    ReserveVault public immutable vault;
    address public immutable usdc;
    address public immutable stata;
    uint16 public immutable baseBips;
    uint16 public immutable slopeBips;
    uint16 public immutable maxBips;

    // Recorded before a swap so afterSwap can check the result. Only meaningful inside one swap.
    uint256 internal _navBefore;
    uint256 internal _shareBefore;

    error Paused();
    error WrongPool();
    error ExactOutputUnsupported();
    error AmountTooLarge();
    error TradeTooLarge();
    error TradeExceedsHalfInventory();
    error InsufficientInventory();
    error ExposureExceeded();
    error NavDecreased();
    error ZeroOutput();
    error ProtocolFeeRecipientUnavailable();

    event ProtocolFeesCollected(address indexed recipient, Currency indexed currency, uint256 amount);

    constructor(
        IPoolManager manager,
        ReserveVault vault_,
        address usdc_,
        address stata_,
        InventoryCurve.Params memory p
    ) BaseHook(manager) {
        InventoryCurve.validate(p);
        vault = vault_;
        usdc = usdc_;
        stata = stata_;
        baseBips = p.baseBips;
        slopeBips = p.slopeBips;
        maxBips = p.maxBips;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeSwap = true;
        p.afterSwap = true;
        p.beforeSwapReturnDelta = true;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (vault.paused()) revert Paused();
        // Only the canonical key may reach the vault. `key.hooks == this` is guaranteed: the PoolManager
        // calls the hook named in the key, and BaseHook accepts calls only from the PoolManager.
        if (
            Currency.unwrap(key.currency0) != usdc || Currency.unwrap(key.currency1) != stata || key.fee != POOL_FEE
                || key.tickSpacing != POOL_TICK_SPACING
        ) revert WrongPool();
        if (params.amountSpecified >= 0) revert ExactOutputUnsupported();
        uint256 amountIn = uint256(-params.amountSpecified);
        if (amountIn > uint256(uint128(type(int128).max))) revert AmountTooLarge();

        bool reserveBuysStata = !params.zeroForOne;
        (uint256 stataValue, uint256 usdcBefore) = _recordState();
        (Currency inCurrency, Currency outCurrency) =
            reserveBuysStata ? (key.currency1, key.currency0) : (key.currency0, key.currency1);

        uint256 mid = reserveBuysStata
            ? IStataToken(stata).convertToAssets(amountIn)
            : IStataToken(stata).convertToShares(amountIn);
        // Trade value in USDC. Each swap may use at most half of the pre-trade inventory value
        // (tokens plus claims). This limits one pricing calculation, not the total across swaps.
        uint256 tradeValue = reserveBuysStata ? mid : amountIn;
        if (tradeValue > vault.maxTradeUsdc()) revert TradeTooLarge();
        if (tradeValue * 2 > stataValue + usdcBefore) revert TradeExceedsHalfInventory();

        // The spread is the integral of the marginal spread over this trade, measured against LP
        // capital. Trading leaves LP capital unchanged, so splitting an order cannot change its cost.
        uint256 capital = vault.totalShares();
        if (capital == 0) revert InsufficientInventory();
        // The level is the inventory of the asset the reserve receives, which rises by the whole input.
        uint256 cost = InventoryCurve.spreadCost(
            InventoryCurve.Params(baseBips, slopeBips, maxBips),
            reserveBuysStata ? stataValue : usdcBefore,
            capital,
            tradeValue
        );
        // `mid` is in output units and `cost` in USDC, so scale the cost by mid / tradeValue.
        // Gross output, paid by the vault. The pool's protocol fee for this direction comes out of it,
        // as in Uniswap's custom-accounting ProtocolFees: on the unspecified (output) side, rounded up.
        uint256 grossOut = mid - FixedPointMathLib.mulDivUp(mid, cost, tradeValue);
        (,, uint24 protocolFees,) = poolManager.getSlot0(key.toId());
        uint256 feeRate = params.zeroForOne ? protocolFees.getZeroForOneFee() : protocolFees.getOneForZeroFee();
        uint256 protocolFee =
            feeRate == 0 ? 0 : FixedPointMathLib.mulDivUp(grossOut, feeRate, ProtocolFeeLibrary.PIPS_DENOMINATOR);
        uint256 netOut = grossOut - protocolFee;
        if (netOut == 0) revert ZeroOutput();
        // Checked narrowing before any effect: reverts SafeCastOverflow if netOut >= 2^127.
        int128 netOutDelta = SafeCast.toInt128(netOut);
        (uint256 usdcTotal, uint256 stataTotal) = vault.inventory();
        if (grossOut > (reserveBuysStata ? usdcTotal : stataTotal)) revert InsufficientInventory();

        // The input is recorded as claims for the vault. The gross output is paid from its tokens.
        poolManager.mint(address(vault), inCurrency.toId(), amountIn);
        vault.release(Currency.unwrap(outCurrency), grossOut);
        poolManager.sync(outCurrency);
        vault.payOut(Currency.unwrap(outCurrency), address(poolManager), grossOut);
        poolManager.settle();
        if (protocolFee != 0) {
            address jar = _tokenJar();
            poolManager.take(outCurrency, jar, protocolFee);
            emit ProtocolFeesCollected(jar, outCurrency, protocolFee);
        }

        // Hook deltas, per currency. Input: -amountIn (mint) + amountIn (returned) = 0.
        // Output: +grossOut (settle) - protocolFee (take) - netOut (returned) = 0, as grossOut = netOut + protocolFee.
        // amountIn <= int128.max was checked above; netOutDelta was checked by SafeCast.
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(int128(uint128(amountIn)), -netOutDelta), 0);
    }

    /// The TokenJar of the PoolManager's current fee controller. Reverts rather than waive a
    /// configured fee when the controller does not name a destination: no code, a reverting or
    /// malformed TOKEN_JAR() answer, or the zero address all give ProtocolFeeRecipientUnavailable.
    function _tokenJar() internal view returns (address) {
        (bool ok, bytes memory data) =
            poolManager.protocolFeeController().staticcall(abi.encodeCall(IProtocolFeeAdapter.TOKEN_JAR, ()));
        if (!ok || data.length != 32) revert ProtocolFeeRecipientUnavailable();
        uint256 word = abi.decode(data, (uint256));
        if (word == 0 || word > type(uint160).max) revert ProtocolFeeRecipientUnavailable();
        return address(uint160(word));
    }

    function _afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        view
        override
        returns (bytes4, int128)
    {
        (uint256 usdcTotal, uint256 stataTotal) = vault.inventory();
        uint256 stataValue = IStataToken(stata).convertToAssets(stataTotal);
        if (usdcTotal + stataValue < _navBefore) revert NavDecreased();

        // A swap may reduce exposure that is already above the limit, but not raise it.
        uint256 share = InventoryCurve.stataShareBips(stataValue, usdcTotal);
        if (share > vault.maxStataShareBips() && share > _shareBefore) revert ExposureExceeded();
        return (IHooks.afterSwap.selector, 0);
    }

    function _recordState() internal returns (uint256 stataValue, uint256 usdcTotal) {
        uint256 stataTotal;
        (usdcTotal, stataTotal) = vault.inventory();
        stataValue = IStataToken(stata).convertToAssets(stataTotal);
        _navBefore = usdcTotal + stataValue;
        _shareBefore = InventoryCurve.stataShareBips(stataValue, usdcTotal);
    }
}
