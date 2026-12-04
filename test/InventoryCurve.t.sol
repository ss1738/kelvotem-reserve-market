// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";

contract InventoryCurveTest is Test {
    uint256 constant WAD = 1e18;

    /// Parameters inside the limits that `validate` accepts: base <= 10, slope <= 500, base <= max < 10_000.
    function _params(uint16 base, uint16 slope, uint16 max) internal pure returns (InventoryCurve.Params memory p) {
        base = uint16(bound(base, 0, 10));
        slope = uint16(bound(slope, 0, 500));
        max = uint16(bound(max, base, 9_999));
        p = InventoryCurve.Params(base, slope, max);
    }

    // Marginal spread

    function testFuzz_marginalSpreadIsBoundedAndMonotonic(uint16 base, uint16 slope, uint16 max, uint256 a, uint256 b)
        public
        pure
    {
        InventoryCurve.Params memory p = _params(base, slope, max);
        a = bound(a, 0, 3e18);
        b = bound(b, 0, 3e18);
        (uint256 lo, uint256 hi) = a <= b ? (a, b) : (b, a);
        uint256 sLo = InventoryCurve.marginalSpreadWad(p, lo);
        uint256 sHi = InventoryCurve.marginalSpreadWad(p, hi);
        assertLe(sLo, sHi, "a higher level never lowers the spread");
        assertGe(sLo, uint256(p.baseBips) * 1e14);
        assertLe(sHi, uint256(p.maxBips) * 1e14);
    }

    function test_shareEdges() public pure {
        assertEq(InventoryCurve.stataShareBips(0, 0), 0);
        assertEq(InventoryCurve.stataShareBips(0, 1e6), 0);
        assertEq(InventoryCurve.stataShareBips(1e6, 0), 10_000);
        assertEq(InventoryCurve.stataShareBips(1e6, 1e6), 5_000);
    }

    function test_validateBoundaries() public {
        this.validate(InventoryCurve.Params(0, 0, 0));
        this.validate(InventoryCurve.Params(10, 500, 510));
        this.validate(InventoryCurve.Params(10, 500, 60)); // a cap the spread can reach is now priced exactly
        this.validate(InventoryCurve.Params(10, 0, 10));
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(200, 0, 100)); // base above max
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(0, 0, 10_000)); // max must stay below 100%
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(11, 0, 11)); // base one above the limit
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(10, 501, 600)); // slope one above the limit
    }

    // Exact integrals, one test per piece of the spread function. K = 1e12 units of capital.

    function test_costLinearRegionIsExact() public pure {
        // base 0, slope 5%, no cap in range: integral of 0.05 g from 0 to 0.5 is 0.00625.
        InventoryCurve.Params memory p = InventoryCurve.Params(0, 500, 9_999);
        assertEq(InventoryCurve.spreadCost(p, 0, 1e12, 5e11), 6_250_000_000);
    }

    function test_costKneeAtTheCapIsExact() public pure {
        // Slope 5% capped at 2.5% reaches the cap at level 0.5. 0.00625 + 0.025 * 0.5 = 0.01875.
        InventoryCurve.Params memory p = InventoryCurve.Params(0, 500, 250);
        assertEq(InventoryCurve.spreadCost(p, 0, 1e12, 1e12), 18_750_000_000);
    }

    function test_costAboveLevelOneIsFlat() public pure {
        // Inventory at 2x capital: levels 2 to 2.5 all count as level 1, so the spread is the cap, 1%.
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 500, 100);
        assertEq(InventoryCurve.spreadCost(p, 2e12, 1e12, 5e11), 5_000_000_000);
    }

    function test_costAcrossTheKnee() public pure {
        // Levels 0.1 to 1.5 with base 0.1%, slope 5%, cap 1% (knee 0.18):
        // linear 0.001*0.08 + 0.05*(0.18^2 - 0.1^2)/2 = 0.00064, flat 0.01 * 1.32 = 0.0132.
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 500, 100);
        assertEq(InventoryCurve.spreadCost(p, 1e11, 1e12, 1.4e12), 13_840_000_000);
    }

    function test_costPastLevelOneStaysFlatWhenTheCapIsHigher() public pure {
        // Base 0.1%, slope 1%, cap 5%: the slope ends at level 1 (spread 1.1%), well below the cap.
        // Levels 0.5 to 2: 0.001*0.5 + 0.01*(1 - 0.25)/2 + 0.011*1 = 0.01525.
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 100, 500);
        assertEq(InventoryCurve.spreadCost(p, 5e11, 1e12, 1.5e12), 15_250_000_000);
    }

    /// A slope-only spread over a tiny trade: the exact cost is positive, so the reserve charges a unit.
    function test_costSlopeOnlyCounterexampleRoundsUp() public pure {
        InventoryCurve.Params memory p = InventoryCurve.Params(0, 500, 510);
        // Exact cost: 5% * (1e-9)^2 / 2 * 1e12 = 2.5e-8 units.
        assertEq(InventoryCurve.spreadCost(p, 0, 1_000_000_000_000, 1_000), 1);
    }

    /// Independent reference in exact integers for the all-linear region (the cap is above base + slope,
    /// so levels up to 1 never reach it): cost = ceil(value * (2K*base + slope*(2 inv + value)) / (2K * 10_000)).
    /// The implementation must be at least that, and at most one unit more.
    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_costAgainstExactRationalReference(
        uint16 base,
        uint16 slope,
        uint16 extra,
        uint256 capital,
        uint256 inventory,
        uint256 value
    ) public pure {
        base = uint16(bound(base, 0, 10));
        slope = uint16(bound(slope, 0, 500));
        uint16 max = uint16(bound(extra, base + slope, 9_999));
        InventoryCurve.Params memory p = InventoryCurve.Params(base, slope, max);
        capital = bound(capital, 1e6, 1e15);
        inventory = bound(inventory, 0, capital - 1);
        value = bound(value, 1, capital - inventory);

        uint256 numerator = value * (2 * capital * base + uint256(slope) * (2 * inventory + value));
        uint256 denominator = 2 * capital * 10_000;
        uint256 exactCeil = (numerator + denominator - 1) / denominator;
        uint256 cost = InventoryCurve.spreadCost(p, inventory, capital, value);
        assertGe(cost, exactCeil, "never below the exact cost rounded up");
        assertLe(cost, exactCeil + 1, "at most one unit above it");
    }

    function test_costRoundsUpInFavourOfTheReserve() public pure {
        // 0.1% of 3 units is 0.003 units. The reserve still charges one whole unit.
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 0, 100);
        assertEq(InventoryCurve.spreadCost(p, 0, 1e12, 3), 1);
        // A zero spread costs nothing.
        assertEq(InventoryCurve.spreadCost(InventoryCurve.Params(0, 0, 0), 0, 1e12, 3), 0);
    }

    // Split orders

    /// Splitting a trade into parts costs the same as one trade, up to one unit of rounding per part.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_splitCostMatchesSingle(
        uint16 base,
        uint16 slope,
        uint16 max,
        uint256 capital,
        uint256 inventory,
        uint256 value,
        uint256 parts
    ) public pure {
        InventoryCurve.Params memory p = _params(base, slope, max);
        capital = bound(capital, 1e6, 1e15);
        parts = bound(parts, 2, 20);
        inventory = bound(inventory, 0, 3 * capital);
        value = bound(value, parts, 3 * capital);

        uint256 single = InventoryCurve.spreadCost(p, inventory, capital, value);
        uint256 sum;
        uint256 s = inventory;
        uint256 done;
        for (uint256 i; i < parts; ++i) {
            uint256 v = i + 1 == parts ? value - done : value / parts;
            sum += InventoryCurve.spreadCost(p, s, capital, v);
            done += v;
            s += v;
        }
        assertEq(done, value, "parts add up exactly");
        uint256 diff = single > sum ? single - sum : sum - single;
        assertLe(diff, parts, "split and single cost differ by at most one unit per part");
    }

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_costIsBoundedAndIncreasesWithSize(
        uint16 base,
        uint16 slope,
        uint16 max,
        uint256 capital,
        uint256 inventory,
        uint256 value,
        uint256 extra
    ) public pure {
        InventoryCurve.Params memory p = _params(base, slope, max);
        capital = bound(capital, 1e6, 1e15);
        inventory = bound(inventory, 0, 3 * capital);
        value = bound(value, 1, 3 * capital);
        extra = bound(extra, 0, 3 * capital);

        uint256 c = InventoryCurve.spreadCost(p, inventory, capital, value);
        assertGe(c + 1, value * p.baseBips / 10_000, "at least the base spread");
        // The cost may be one unit above the exact ceiling, so allow two above the floored cap amount.
        assertLe(c, value * p.maxBips / 10_000 + 2, "at most the cap");
        assertLe(c, InventoryCurve.spreadCost(p, inventory, capital, value + extra), "larger trades cost more");
    }

    /// The two cases that used to show 4.0 and 8.10 bips of discrepancy against a numerical path
    /// estimate (base 10, slope 500, cap 100, crossing the cap). The estimate is the mean marginal
    /// spread over 4000 midpoint steps. It has its own numerical error.
    function test_capCrossingMatchesNumericalEstimate() public {
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 500, 100);
        uint256 capital = 1e11; // 100,000 USDC
        (uint256 d1, uint256 e1) = _againstEstimate(p, capital, capital / 10, capital * 4 / 10);
        (uint256 d2, uint256 e2) = _againstEstimate(p, capital, 0, capital);
        emit log_named_uint("10%->50% |cost - estimate| in units", d1);
        emit log_named_uint("10%->50% estimate units", e1);
        emit log_named_uint("0%->100% |cost - estimate| in units", d2);
        emit log_named_uint("0%->100% estimate units", e2);
        // 0.1 bip of the trade value is value / 100_000.
        assertLe(d1, capital * 4 / 10 / 100_000, "10% to 50% is within 0.1 bip of the estimate");
        assertLe(d2, capital / 100_000, "0% to 100% is within 0.1 bip of the estimate");
    }

    function test_levelsPastOneMatchNumericalEstimate() public pure {
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 100, 500);
        uint256 capital = 1e11;
        (uint256 diff,) = _againstEstimate(p, capital, capital / 2, capital * 3 / 2);
        assertLe(diff, capital * 3 / 2 / 100_000, "within 0.1 bip of the estimate");
    }

    function _againstEstimate(InventoryCurve.Params memory p, uint256 capital, uint256 s0, uint256 value)
        internal
        pure
        returns (uint256 diff, uint256 estimate)
    {
        uint256 single = InventoryCurve.spreadCost(p, s0, capital, value);
        uint256 steps = 4_000;
        uint256 acc;
        for (uint256 i; i < steps; ++i) {
            uint256 mid = s0 * WAD / capital + value * WAD / capital * (2 * i + 1) / (2 * steps);
            acc += InventoryCurve.marginalSpreadWad(p, mid);
        }
        estimate = acc * value / steps / WAD;
        diff = single > estimate ? single - estimate : estimate - single;

        // The same trade as 100 exact pieces must also match the single trade.
        uint256 sum;
        uint256 s = s0;
        for (uint256 i; i < 100; ++i) {
            sum += InventoryCurve.spreadCost(p, s, capital, value / 100);
            s += value / 100;
        }
        uint256 rest = value - 100 * (value / 100);
        sum += InventoryCurve.spreadCost(p, s, capital, rest);
        uint256 d = single > sum ? single - sum : sum - single;
        assertLe(d, 101, "100 pieces cost the same as one trade, within one unit per piece");
    }

    function validate(InventoryCurve.Params memory p) external pure {
        InventoryCurve.validate(p);
    }
}
