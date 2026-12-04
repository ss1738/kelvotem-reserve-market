// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {CostFixtures} from "./reference/CostFixtures.sol";

/// Independent exact references for `InventoryCurve.spreadCost`, covering the cap boundary, the
/// level-1 clamp, the flat region, zero slope and a zero spread.
///
/// Notation (bips are integers; K = capital, I = inventory, v = trade value, all raw integers):
///   a = baseBips, b = slopeBips, c = maxBips, L = 10_000.
/// The marginal spread at absolute inventory y is  min(a + b*min(y/K, 1), c) / L.
/// Because c >= a, that is  a + (b/K)*min(y, yk)  with the knee  yk = K*s/b  and  s = min(b, c - a).
/// So the cost of moving inventory from I to J = I + v is
///   cost = [ a*v + (b/K) * (G(J) - G(I)) ] / L,   G(y) = int_0^y min(t, yk) dt = m^2/2 + yk*(y - m),
///   m = min(y, yk).
/// Scale by b to clear the fraction (Y = y*b, YK = K*s, m_b = min(Y, YK)):
///   N(y) = m_b^2 + 2*YK*(Y - m_b)        (so G(y) = N(y) / (2 b^2)),
///   cost = (2*a*v*b*K + N(J) - N(I)) / (2*b*K*L)        for b > 0,
///   cost = a*v / L                                        for b = 0.
/// The integer ceiling is applied once, to this rational total. This uses no WAD values and no
/// rounding, and shares no helper with `InventoryCurve`: it is an antiderivative difference where the
/// production code sums a linear piece and a flat piece. `CostFixtures` is a second oracle, generated
/// by `test/reference/gen_cost_fixtures.py` from Python fractions with a different method (trapezoids
/// between breakpoints); the tests below require the two to agree exactly.
///
/// Overflow: with K <= 1e24 and I, v <= 4K every term stays below 2^256 (largest is about
/// (K*s)^2 * 4, near 1e56). Fixture cross-multiplication needs K <= 1e18.
///
/// Tested domain: base 0..10, slope 0..500, base <= max <= 9_999, capital 1..1e15 (1e24 in the wide
/// scan), inventory 0..3K, value 1..3K. A passing finite run is evidence for that domain, not a proof.
contract InventoryCurveReferenceTest is Test {
    uint256 constant L = 10_000;

    // Reference

    function _ref(uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v)
        internal
        pure
        returns (uint256 num, uint256 den)
    {
        if (b == 0) return (a * v, L);
        uint256 yk = K * _min(b, c - a); // YK, in units scaled by b
        num = 2 * a * v * b * K + _n(b, yk, I + v) - _n(b, yk, I);
        den = 2 * b * K * L;
    }

    function _n(uint256 b, uint256 yk, uint256 y) private pure returns (uint256) {
        uint256 yb = y * b;
        uint256 m = _min(yb, yk);
        return m * m + 2 * yk * (yb - m);
    }

    function _ceil(uint256 num, uint256 den) internal pure returns (uint256) {
        return (num + den - 1) / den;
    }

    function _min(uint256 x, uint256 y) private pure returns (uint256) {
        return x < y ? x : y;
    }

    function _cost(uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) internal pure returns (uint256) {
        return InventoryCurve.spreadCost(InventoryCurve.Params(uint16(a), uint16(b), uint16(c)), I, K, v);
    }

    /// Production against the exact ceiling. Returns (under, over) in units; one of them is zero.
    function _gap(uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v)
        internal
        pure
        returns (uint256 under, uint256 over)
    {
        (uint256 num, uint256 den) = _ref(a, b, c, K, I, v);
        uint256 exact = _ceil(num, den);
        uint256 cost = _cost(a, b, c, K, I, v);
        if (cost < exact) under = exact - cost;
        else over = cost - exact;
    }

    function _assertWithin(uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) internal pure {
        (uint256 num, uint256 den) = _ref(a, b, c, K, I, v);
        uint256 exact = _ceil(num, den);
        uint256 cost = _cost(a, b, c, K, I, v);
        if (cost < exact || cost > exact + 1) {
            revert(
                string.concat(
                    "cost outside [ceil, ceil+1]: base ",
                    vm.toString(a),
                    " slope ",
                    vm.toString(b),
                    " max ",
                    vm.toString(c),
                    " capital ",
                    vm.toString(K),
                    " inventory ",
                    vm.toString(I),
                    " value ",
                    vm.toString(v),
                    " num ",
                    vm.toString(num),
                    " den ",
                    vm.toString(den),
                    " exactCeil ",
                    vm.toString(exact),
                    " cost ",
                    vm.toString(cost)
                )
            );
        }
    }

    // Reference sanity

    /// Hand-computed exact values, so the reference is not only checked against production.
    function test_referenceHandValues() public pure {
        // Linear region, base 0, slope 100, K=1000, I=0, v=1000, cap high: avg rate 50 bips of 1000 = 5.
        (uint256 n, uint256 d) = _ref(0, 100, 9_999, 1000, 0, 1000);
        assertEq(n * 1 / d, 5 * 1, "linear: 5");
        assertEq(n % d, 0);
        // Cap before level 1: base 0, slope 100, max 40, K=1000, I=0, v=1000. Knee at 0.4K.
        // Area in bips*units: 0.5*40*400 + 40*600 = 8000 + 24000 = 32000 -> /L = 3.2.
        (n, d) = _ref(0, 100, 40, 1000, 0, 1000);
        assertEq(n * 5, 16 * d, "cap crossing: 16/5");
        // Entirely above the cap boundary: rate flat at 40 bips: 40*500/L = 2.
        (n, d) = _ref(0, 100, 40, 1000, 500, 500);
        assertEq(n, 2 * d, "above the cap: 2");
        // Crossing level 1 with the cap above base+slope: base 10, slope 100, max 500, K=1000, I=500, v=1000.
        // 500..1000 rises 60->110 bips (avg 85, 500 units = 42500), 1000..1500 flat at 110 (55000) -> /L = 9.75.
        (n, d) = _ref(10, 100, 500, 1000, 500, 1000);
        assertEq(n * 4, 39 * d, "level-1 crossing: 39/4");
        // Zero slope, and max == base == 0.
        (n, d) = _ref(10, 0, 10, 1000, 123, 777);
        assertEq(n, 10 * 777);
        assertEq(d, L);
        (n, d) = _ref(0, 300, 0, 1000, 0, 5000);
        assertEq(n, 0);
    }

    /// The Solidity reference and the Python fraction oracle are different derivations; they must agree exactly.
    function test_referenceAgreesWithPythonFractions() public pure {
        CostFixtures.Case[] memory f = CostFixtures.all();
        for (uint256 i; i < f.length; ++i) {
            CostFixtures.Case memory c = f[i];
            (uint256 n, uint256 d) = _ref(c.base, c.slope, c.max, c.capital, c.inventory, c.value);
            // n/d == c.num/c.den  <=>  n*c.den == c.num*d
            require(n * c.den == c.num * d, string.concat("reference and Python disagree on case ", vm.toString(i)));
        }
    }

    // Production against the exact ceiling

    /// Every fixture: never below the exact ceiling, never more than one unit above it (capital <= 1e15),
    /// and never below it for any capital in the set. Larger capitals are reported by the wide scan.
    function test_productionAgainstFixtures() public pure {
        CostFixtures.Case[] memory f = CostFixtures.all();
        uint256 checked;
        for (uint256 i; i < f.length; ++i) {
            CostFixtures.Case memory c = f[i];
            (uint256 under,) = _gap(c.base, c.slope, c.max, c.capital, c.inventory, c.value);
            assertEq(under, 0, string.concat("undercharge on fixture ", vm.toString(i)));
            if (c.capital <= 1e15) {
                _assertWithin(c.base, c.slope, c.max, c.capital, c.inventory, c.value);
                ++checked;
            }
        }
        assertGt(checked, 1000, "enough fixtures in the bounded domain");
    }

    /// Boundaries: just below, at and just above the cap boundary and level 1, for trades that start
    /// there, end there, or cross them. Capital is a multiple of the slope so the knee is an integer.
    function test_boundarySweep() public pure {
        uint16[3][9] memory ps = [
            [uint16(0), 100, 40], // cap before level 1
            [uint16(0), 100, 100], // cap == base + slope
            [uint16(0), 100, 101], // cap just above base + slope
            [uint16(10), 500, 300],
            [uint16(10), 500, 510],
            [uint16(10), 500, 9_999],
            [uint16(5), 7, 8],
            [uint16(10), 0, 10], // zero slope
            [uint16(0), 0, 0] // zero spread
        ];
        uint256[4] memory caps = [uint256(7_000), 1_000_000, 3 * 10 ** 12, 10 ** 15];
        uint256 cases;
        for (uint256 pi; pi < ps.length; ++pi) {
            for (uint256 ci; ci < caps.length; ++ci) {
                cases += _sweep(
                    ps[pi][0], ps[pi][1], ps[pi][2], caps[ci] - (caps[ci] % (ps[pi][1] == 0 ? 1 : ps[pi][1]))
                );
            }
        }
        assertGe(cases, 4_400, "the sweep ran the expected number of cases");
    }

    function _sweep(uint256 a, uint256 b, uint256 c, uint256 K) internal pure returns (uint256 n) {
        uint256 yk = b == 0 ? 0 : K * _min(b, c - a) / b;
        uint256[3] memory bounds = [yk, K, 2 * K];
        for (uint256 bi; bi < 3; ++bi) {
            uint256 B = bounds[bi];
            if (B < 4) continue;
            for (uint256 s; s < 5; ++s) {
                uint256 I = B - 2 + s; // B-2 .. B+2
                // trades: tiny, ending at B-1 / B / B+1, one unit, long
                uint256[7] memory vs = [uint256(1), 2, 3, K / 3 + 1, K, 2 * K + 1, K / 1_000_000 + 1];
                for (uint256 vi; vi < 7; ++vi) {
                    _assertWithin(a, b, c, K, I, vs[vi]);
                    ++n;
                }
                for (uint256 e; e < 3; ++e) {
                    if (B + e > I + 1) {
                        _assertWithin(a, b, c, K, I, B + e - 1 - I);
                        ++n;
                    }
                }
            }
            // Starting from zero, ending at each of B-1, B, B+1.
            for (uint256 e; e < 3; ++e) {
                _assertWithin(a, b, c, K, 0, B + e - 1);
                ++n;
            }
        }
    }

    /// Recorded behaviour, not a desired property: when the exact cost is a whole number and a division by
    /// the capital is inexact, production rounds that division up and returns one unit more. It does not
    /// undercharge. Minimal case found by search: base 10, slope 0, max 10, capital 3, value 1000.
    function test_wholeNumberCostCanBeRoundedUpByOneUnit() public pure {
        (uint256 num, uint256 den) = _ref(10, 0, 10, 3, 0, 1000);
        assertEq(num, 10_000);
        assertEq(den, 10_000); // exact cost is 1
        assertEq(_cost(10, 0, 10, 3, 0, 1000), 2);
        // The same case with a capital that divides the level evenly is not rounded up.
        assertEq(_cost(10, 0, 10, 10, 0, 1000), 1);
        // A sampled case from the scan with a cap-region trade: exact whole number, one unit over.
        (num, den) = _ref(10, 240, 250, 2521266163510, 5042463384908, 567075920);
        assertEq(num % den, 0);
        assertEq(_cost(10, 240, 250, 2521266163510, 5042463384908, 567075920), num / den + 1);
    }

    /// Whole-number costs where every division is exact are not rounded up.
    function test_wholeNumberCostWithExactDivisionsIsNotRoundedUp() public pure {
        // Zero spread: exact cost 0 must be 0.
        assertEq(_cost(0, 0, 0, 1_000_003, 5, 999_999), 0);
        assertEq(_cost(0, 300, 0, 1_000_003, 5, 999_999), 0);
        // Base only, exact whole number: 10 bips of 1_000_000 = 1000, K a power of ten.
        assertEq(_cost(10, 0, 10, 10 ** 12, 0, 1_000_000), 1000);
        // Cap region, exact whole number: flat 40 bips of 500_000 = 2000, with K divisible by the slope.
        assertEq(_cost(0, 100, 40, 10 ** 12, 4 * 10 ** 11, 500_000), 2000);
    }

    // Fuzz

    /// Builds a valid parameter set and an (inventory, value) pair that is often placed on a boundary.
    function _gen(uint256 seed, uint256 maxExp)
        internal
        pure
        returns (uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v)
    {
        a = _h(seed, 1) % 11;
        b = _h(seed, 2) % 3 == 0 ? (_h(seed, 3) % 2 == 0 ? 0 : 500) : _h(seed, 4) % 501;
        uint256 mode = _h(seed, 5) % 6;
        if (mode == 0) c = a;
        else if (mode == 1) c = a + b / 2;
        else if (mode == 2) c = a + b;
        else if (mode == 3) c = _min(a + b + 1, 9_999);
        else if (mode == 4) c = 9_999;
        else c = a + _h(seed, 6) % (b + 1);
        uint256 exp = _h(seed, 7) % (maxExp + 1);
        K = 1 + _h(seed, 8) % (10 ** exp);
        uint256 yk = b == 0 ? K : K * _min(b, c - a) / b;
        uint256[4] memory anchors = [uint256(0), yk, K, 2 * K];
        uint256 anchor = anchors[_h(seed, 9) % 4];
        uint256 off = _h(seed, 10) % 5; // -2 .. +2
        uint256 pick = _h(seed, 11) % 3;
        if (pick == 0) I = anchor + off >= 2 ? anchor + off - 2 : 0;
        else if (pick == 1) I = _h(seed, 12) % (3 * K + 1);
        else I = 0;
        uint256 vm_ = _h(seed, 13) % 4;
        if (vm_ == 0) {
            v = 1 + _h(seed, 14) % 3;
        } else if (vm_ == 1) {
            v = 1 + _h(seed, 15) % (3 * K);
        } else if (vm_ == 2) {
            // end on, just below or just above the knee or level 1
            uint256 target = (_h(seed, 16) % 2 == 0 ? yk : K) + off;
            target = target >= 2 ? target - 2 : 0;
            v = target > I ? target - I : 1;
        } else {
            v = 1 + _h(seed, 17) % (K / 1_000 + 1);
        }
    }

    /// forge-config: default.fuzz.runs = 20000
    function testFuzz_costWithinOneUnitOfExactCeiling(uint256 seed) public pure {
        (uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) = _gen(seed, 15);
        _assertWithin(a, b, c, K, I, v);
    }

    /// Lower bound only, at capital up to 1e24. A rounding step that goes the wrong way moves the result by
    /// about capital / 1e18 units, which only shows once the capital is very large; the bounded-capital tests
    /// above cannot see it. The overcharge is not asserted here (see the scan below).
    /// forge-config: default.fuzz.runs = 200000
    function testFuzz_wideCapitalNeverUndercharges(uint256 seed) public pure {
        (uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) = _gen(seed, 24);
        (uint256 num, uint256 den) = _ref(a, b, c, K, I, v);
        uint256 exact = _ceil(num, den);
        uint256 cost = _cost(a, b, c, K, I, v);
        if (cost < exact) {
            revert(
                string.concat(
                    "undercharge: base ",
                    vm.toString(a),
                    " slope ",
                    vm.toString(b),
                    " max ",
                    vm.toString(c),
                    " capital ",
                    vm.toString(K),
                    " inventory ",
                    vm.toString(I),
                    " value ",
                    vm.toString(v),
                    " exactCeil ",
                    vm.toString(exact),
                    " cost ",
                    vm.toString(cost)
                )
            );
        }
    }

    /// Deterministic scan that records the largest gaps. Capital up to 1e15 must stay within [0, +1].
    function test_scanBoundedCapital() public {
        uint256 maxOver;
        uint256 maxUnder;
        uint256 overs;
        uint256 n = 30_000;
        uint256[6] memory worst;
        for (uint256 i; i < n; ++i) {
            (uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) = _gen(i, 15);
            (uint256 under, uint256 over) = _gap(a, b, c, K, I, v);
            if (under > maxUnder) maxUnder = under;
            if (over > maxOver) {
                maxOver = over;
                worst = [a, b, c, K, I, v];
            }
            if (over > 0) ++overs;
        }
        emit log_named_uint("samples", n);
        emit log_named_uint("max undercharge (units)", maxUnder);
        emit log_named_uint("max overcharge (units)", maxOver);
        emit log_named_uint("cases above the exact ceiling", overs);
        if (maxOver > 0) {
            emit log_named_array("params a,b,c,K,I,v of the largest overcharge", _arr(worst));
        }
        for (uint256 i; i < n; ++i) {
            (uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) = _gen(i, 15);
            (, uint256 over) = _gap(a, b, c, K, I, v);
            if (over > 0) {
                (uint256 num, uint256 den) = _ref(a, b, c, K, I, v);
                emit log_named_uint(
                    "overcharged sample, exact cost is a whole number (1 = yes)", num % den == 0 ? 1 : 0
                );
                emit log_named_array("  params a,b,c,K,I,v", _arr([a, b, c, K, I, v]));
            }
        }
        assertEq(maxUnder, 0, "never an undercharge");
        assertLe(maxOver, 1, "never more than one unit above the exact ceiling");
    }

    /// Larger capitals. Only the lower bound is asserted; the overcharge is reported because each
    /// WAD rounding step can add about capital/1e18 units.
    function test_scanWideCapitalReportsOvercharge() public {
        uint256[4] memory exps = [uint256(15), 18, 21, 24];
        for (uint256 ei; ei < exps.length; ++ei) {
            uint256 maxOver;
            uint256 maxUnder;
            uint256[6] memory worst;
            for (uint256 i; i < 6_000; ++i) {
                (uint256 a, uint256 b, uint256 c, uint256 K, uint256 I, uint256 v) = _gen(i + ei * 1_000_000, exps[ei]);
                (uint256 under, uint256 over) = _gap(a, b, c, K, I, v);
                if (under > maxUnder) maxUnder = under;
                if (over > maxOver) {
                    maxOver = over;
                    worst = [a, b, c, K, I, v];
                }
            }
            emit log_named_uint("capital exponent", exps[ei]);
            emit log_named_uint("  max undercharge", maxUnder);
            emit log_named_uint("  max overcharge", maxOver);
            emit log_named_array("  params a,b,c,K,I,v", _arr(worst));
            assertEq(maxUnder, 0, "never an undercharge at any scanned capital");
        }
    }

    /// keccak256(seed, tag) using scratch space, so long scans do not grow memory.
    function _h(uint256 seed, uint256 tag) private pure returns (uint256 r) {
        assembly {
            mstore(0x00, seed)
            mstore(0x20, tag)
            r := keccak256(0x00, 0x40)
        }
    }

    function _arr(uint256[6] memory x) private pure returns (uint256[] memory r) {
        r = new uint256[](6);
        for (uint256 i; i < 6; ++i) {
            r[i] = x[i];
        }
    }
}
