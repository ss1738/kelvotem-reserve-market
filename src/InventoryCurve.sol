// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// Prices StataToken against USDC from the reserve's side. The reserve quotes the mid
/// price (the StataToken exchange rate) less a spread that depends on how much of its
/// inventory value is held in StataToken. The share is measured before the trade.
library InventoryCurve {
    uint256 internal constant BIPS = 10_000;
    /// Provisional limits. Measurements only cover this region, and they do not prove a bound.
    uint256 internal constant MAX_BASE_BIPS = 10;
    uint256 internal constant MAX_SLOPE_BIPS = 500;

    /// All values are in basis points of the traded amount.
    struct Params {
        uint16 baseBips;
        uint16 slopeBips;
        uint16 maxBips;
    }

    error InvalidParams();

    /// `baseBips + slopeBips <= maxBips` stops the cap from clipping the spread anywhere in the
    /// valid share range (at equality the cap is only touched at a 100% share). That removes
    /// clipping error from the average-share pricing below. Retained spreads and integer
    /// rounding still make split and unsplit execution differ slightly.
    function validate(Params memory p) internal pure {
        if (
            p.baseBips > p.maxBips || p.maxBips >= BIPS || uint256(p.baseBips) + p.slopeBips > p.maxBips
                || p.baseBips > MAX_BASE_BIPS || p.slopeBips > MAX_SLOPE_BIPS
        ) revert InvalidParams();
    }

    /// Share of inventory value held in StataToken, in basis points. Zero when empty.
    function stataShareBips(uint256 stataValue, uint256 usdc) internal pure returns (uint256) {
        uint256 total = stataValue + usdc;
        return total == 0 ? 0 : stataValue * BIPS / total;
    }

    /// The StataToken share a trade is priced at: the average of the share before and after
    /// it, with `value` the trade's size in USDC.
    /// Pricing is an average-share approximation. It is accurate when the trade does not cross
    /// the spread cap. `validate` prevents clipping for the parameters ReserveHook accepts.
    /// Parameters that skip `validate` can cross the cap, and in the pure-curve cases measured
    /// in the tests a large order is then charged more than the same input split small.
    function tradeShareBips(uint256 stataValue, uint256 usdc, uint256 value, bool reserveBuysStata)
        internal
        pure
        returns (uint256)
    {
        uint256 total = stataValue + usdc;
        if (total == 0) return 0;
        uint256 afterValue = reserveBuysStata ? stataValue + value : (value >= stataValue ? 0 : stataValue - value);
        uint256 afterShare = afterValue >= total ? BIPS : afterValue * BIPS / total;
        return (stataValue * BIPS / total + afterShare) / 2;
    }

    /// Spread charged on a trade. When the reserve buys StataToken it rises with the
    /// StataToken share. When the reserve sells StataToken it falls with that share.
    /// The result always lies between `baseBips` and `maxBips`.
    function spreadBips(Params memory p, uint256 shareBips, bool reserveBuysStata) internal pure returns (uint256 s) {
        if (shareBips > BIPS) shareBips = BIPS;
        uint256 skew = reserveBuysStata ? shareBips : BIPS - shareBips;
        s = p.baseBips + uint256(p.slopeBips) * skew / BIPS;
        if (s > p.maxBips) s = p.maxBips;
    }

    /// The amount the reserve pays out for a mid-price amount, after the spread.
    function applySpread(uint256 midAmount, uint256 spread) internal pure returns (uint256) {
        return midAmount * (BIPS - spread) / BIPS;
    }
}
