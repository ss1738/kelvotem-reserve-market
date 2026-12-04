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

    function validate(Params memory p) internal pure {
        if (p.baseBips > p.maxBips || p.maxBips >= BIPS) revert InvalidParams();
    }

    /// Share of inventory value held in StataToken, in basis points. Zero when empty.
    function stataShareBips(uint256 stataValue, uint256 usdc) internal pure returns (uint256) {
        uint256 total = stataValue + usdc;
        return total == 0 ? 0 : stataValue * BIPS / total;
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
