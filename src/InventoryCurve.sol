// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// Prices StataToken against USDC from the reserve's side. The reserve quotes the mid
/// price (the StataToken exchange rate) less a spread that depends on how much of its
/// inventory value is held in StataToken. The share is measured before the trade.
library InventoryCurve {
    uint256 internal constant BIPS = 10_000;

    /// All values are in basis points of the traded amount.
    struct Params {
        uint16 baseBips;
        uint16 slopeBips;
        uint16 maxBips;
    }

    error InvalidParams();

    /// `baseBips + slopeBips <= maxBips` means the spread never reaches the cap, whatever the
    /// share or trade size, so the average-share pricing below is exact for every trade.
    function validate(Params memory p) internal pure {
        if (p.baseBips > p.maxBips || p.maxBips >= BIPS || uint256(p.baseBips) + p.slopeBips > p.maxBips) {
            revert InvalidParams();
        }
    }

    /// Share of inventory value held in StataToken, in basis points. Zero when empty.
    function stataShareBips(uint256 stataValue, uint256 usdc) internal pure returns (uint256) {
        uint256 total = stataValue + usdc;
        return total == 0 ? 0 : stataValue * BIPS / total;
    }

    /// The StataToken share a trade is priced at: the average of the share before and after
    /// it, with `value` the trade's size in USDC.
    /// Pricing is an average-share approximation. It is accurate when the trade does not cross
    /// the spread cap. `validate` rules the cap out for parameters used by ReserveHook.
    /// Parameters that skip `validate` can cross it, and then a large order is charged more
    /// than the same input split into small orders, never less.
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
