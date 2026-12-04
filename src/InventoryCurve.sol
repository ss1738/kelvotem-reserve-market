// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

/// Prices StataToken against USDC from the reserve's side. The reserve quotes the mid price
/// (the StataToken exchange rate) less a spread that is charged on every unit of the trade at
/// the inventory level that unit moves the reserve to. The cost of a trade is the integral of
/// that marginal spread over the trade.
///
/// The inventory level is the value of the asset the reserve is receiving, divided by `capital`,
/// a quantity that trading does not change (ReserveHook passes the vault's LP share total). The
/// reserve receives the whole input, so the level moves by exactly the input. Because the level
/// does not depend on the spread, the integral has an exact closed form, and a trade priced in
/// one swap costs the same, up to integer rounding, as the same input split into several.
library InventoryCurve {
    uint256 internal constant BIPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 private constant BIPS_TO_WAD = 1e14;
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

    function validate(Params memory p) internal pure {
        if (p.baseBips > p.maxBips || p.maxBips >= BIPS || p.baseBips > MAX_BASE_BIPS || p.slopeBips > MAX_SLOPE_BIPS) {
            revert InvalidParams();
        }
    }

    /// Share of inventory value held in StataToken, in basis points. Zero when empty.
    /// Used for the exposure limit, not for pricing.
    function stataShareBips(uint256 stataValue, uint256 usdc) internal pure returns (uint256) {
        uint256 total = stataValue + usdc;
        return total == 0 ? 0 : stataValue * BIPS / total;
    }

    /// Marginal spread as a WAD fraction at inventory level `g` (WAD, levels above 1 count as 1):
    /// `base + slope * g`, capped at `max`. It always lies between `base` and `max`.
    function marginalSpreadWad(Params memory p, uint256 g) internal pure returns (uint256 s) {
        uint256 c = g >= WAD ? WAD : g;
        s = uint256(p.baseBips) * BIPS_TO_WAD + uint256(p.slopeBips) * BIPS_TO_WAD * c / WAD;
        uint256 cap = uint256(p.maxBips) * BIPS_TO_WAD;
        if (s > cap) s = cap;
    }

    /// Spread cost in USDC units of a trade of `value` (USDC), never less than the exact integral
    /// of the marginal spread rounded up to a whole unit. `inventory` is the value of the asset
    /// the reserve receives, held before the trade: the StataToken value when the reserve buys
    /// StataToken, the USDC amount when it sells it. That inventory rises by exactly `value`
    /// during the trade, so the inventory level moves from `inventory / capital` by
    /// `value / capital`, and the cost is the integral of `marginalSpreadWad` over that move.
    /// The integral is closed-form: the spread rises linearly from `base` and stays flat once it
    /// reaches the cap or level 1. Every division inside rounds up when it is inexact, so no
    /// fractional area is lost. The result is never below the exact integral rounded up. In the
    /// tested domain (capital up to 1e15) it is at most one unit above it, and in the sampled cases
    /// that extra unit appeared only where the exact cost is a whole number and the capital does not
    /// divide the level evenly (for example base 10, slope 0, capital 3, value 1000: exact 1, result 2).
    /// Each rounding step can add about capital / 1e18 units, so the margin grows with larger capital.
    function spreadCost(Params memory p, uint256 inventory, uint256 capital, uint256 value)
        internal
        pure
        returns (uint256)
    {
        uint256 g0 = FixedPointMathLib.mulDivUp(inventory, WAD, capital);
        uint256 g1 = g0 + FixedPointMathLib.mulDivUp(value, WAD, capital);
        return FixedPointMathLib.mulDivUp(capital, _integral(p, g0, g1), WAD);
    }

    /// Integral of the marginal spread over levels g0 to g1 (WAD in, WAD out), rounded up.
    function _integral(Params memory p, uint256 g0, uint256 g1) private pure returns (uint256 area) {
        uint256 a = uint256(p.baseBips) * BIPS_TO_WAD;
        uint256 b = uint256(p.slopeBips) * BIPS_TO_WAD;
        uint256 cap = uint256(p.maxBips) * BIPS_TO_WAD;
        // The slope stops at level `knee`: where the spread reaches the cap, or level 1.
        uint256 knee = b == 0 ? WAD : FixedPointMathLib.mulDivUp(cap - a, WAD, b);
        if (knee > WAD) knee = WAD;

        if (g0 < knee) {
            uint256 hi = g1 < knee ? g1 : knee;
            uint256 d = hi - g0;
            uint256 sq = FixedPointMathLib.mulDivUp(d, hi + g0, WAD); // hi^2 - g0^2
            area = FixedPointMathLib.mulDivUp(a, d, WAD) + FixedPointMathLib.mulDivUp(b, sq, 2 * WAD);
        }
        uint256 lo = g0 > knee ? g0 : knee;
        if (g1 > lo) {
            uint256 flat = a + FixedPointMathLib.mulDivUp(b, knee, WAD);
            area += FixedPointMathLib.mulDivUp(flat, g1 - lo, WAD);
        }
    }
}
