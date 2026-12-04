// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";

contract InventoryCurveTest is Test {
    function _params(uint16 base, uint16 slope, uint16 max) internal pure returns (InventoryCurve.Params memory p) {
        max = uint16(bound(max, 0, 9_999));
        base = uint16(bound(base, 0, max));
        p = InventoryCurve.Params(base, slope, max);
    }

    function testFuzz_spreadIsBounded(uint16 base, uint16 slope, uint16 max, uint256 share, bool buys) public pure {
        InventoryCurve.Params memory p = _params(base, slope, max);
        uint256 s = InventoryCurve.spreadBips(p, share, buys);
        assertGe(s, p.baseBips);
        assertLe(s, p.maxBips);
    }

    function testFuzz_spreadIsMonotonic(uint16 base, uint16 slope, uint16 max, uint256 a, uint256 b) public pure {
        InventoryCurve.Params memory p = _params(base, slope, max);
        (a, b) = (bound(a, 0, 10_000), bound(b, 0, 10_000));
        (uint256 lo, uint256 hi) = a <= b ? (a, b) : (b, a);
        // Buying StataToken costs more as the reserve holds more of it.
        assertLe(InventoryCurve.spreadBips(p, lo, true), InventoryCurve.spreadBips(p, hi, true));
        // Selling StataToken costs less as the reserve holds more of it.
        assertGe(InventoryCurve.spreadBips(p, lo, false), InventoryCurve.spreadBips(p, hi, false));
    }

    function testFuzz_payoutNeverExceedsMid(uint256 mid, uint256 spread) public pure {
        mid = bound(mid, 0, type(uint128).max);
        spread = bound(spread, 0, 9_999);
        assertLe(InventoryCurve.applySpread(mid, spread), mid);
    }

    function test_shareEdges() public pure {
        assertEq(InventoryCurve.stataShareBips(0, 0), 0);
        assertEq(InventoryCurve.stataShareBips(0, 1e6), 0);
        assertEq(InventoryCurve.stataShareBips(1e6, 0), 10_000);
        assertEq(InventoryCurve.stataShareBips(1e6, 1e6), 5_000);
    }

    function test_validateRejectsBadParams() public {
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(200, 0, 100));
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(0, 0, 10_000));
        // A cap that a trade could reach is rejected: base + slope must not exceed max.
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        this.validate(InventoryCurve.Params(10, 500, 100));
        this.validate(InventoryCurve.Params(10, 90, 100)); // exactly at the limit is allowed
    }

    function test_tradeShareIsBetweenBeforeAndAfter() public pure {
        // Reserve buys: share rises from 10% towards 30%, so the priced share is 20%.
        assertEq(InventoryCurve.tradeShareBips(100e6, 900e6, 200e6, true), 2_000);
        // Reserve sells: share falls from 50% towards 0%, so the priced share is 25%.
        assertEq(InventoryCurve.tradeShareBips(500e6, 500e6, 900e6, false), 2_500);
        assertEq(InventoryCurve.tradeShareBips(0, 0, 1e6, true), 0);
    }

    function testFuzz_tradeShareIsBounded(uint128 stataValue, uint128 usdc, uint128 value, bool buys) public pure {
        uint256 share = InventoryCurve.tradeShareBips(stataValue, usdc, value, buys);
        assertLe(share, 10_000);
    }

    /// Spread in bips times 10_000 for a share in bips, before integer rounding.
    function _scaled(InventoryCurve.Params memory p, uint256 share) internal pure returns (uint256) {
        uint256 v = uint256(p.baseBips) * 10_000 + uint256(p.slopeBips) * share;
        return v > uint256(p.maxBips) * 10_000 ? uint256(p.maxBips) * 10_000 : v;
    }

    /// Known limit, kept here so it is not a surprise later. `validate` forbids these parameters
    /// for the hook, but the library functions do not call it. Compares one trade priced at the
    /// average share with a numerical path estimate: the mean spread over 4000 tiny steps.
    /// The estimate has its own numerical error and is not checked against an analytical integral.
    function _capDiscrepancy(uint256 s0, uint256 s1) internal pure returns (uint256 single, uint256 path) {
        InventoryCurve.Params memory p = InventoryCurve.Params(10, 500, 100); // reaches the cap at an 18% share
        uint256 avg = (s0 + s1) / 2;
        single = _scaled(p, avg);
        assertEq(InventoryCurve.spreadBips(p, avg, true), single / 10_000, "library matches the scaled maths");
        uint256 n = 4_000;
        for (uint256 i; i < n; ++i) {
            path += _scaled(p, s0 + (s1 - s0) * (2 * i + 1) / (2 * n));
        }
        path /= n;
    }

    function test_documentsCapCrossingDiscrepancy() public {
        // Share 10% to 50%: the average share (30%) is past the cap, but the path starts below it.
        (uint256 single, uint256 path) = _capDiscrepancy(1_000, 5_000);
        emit log_named_uint("10%->50% single x1e4 bips", single);
        emit log_named_uint("10%->50% path estimate x1e4 bips", path);
        assertEq(single, 1_000_000, "one trade is charged the cap, 100 bips");
        assertGe(single, path, "the large order is not undercharged in this case");
        assertApproxEqAbs(single - path, 40_000, 100, "about 4.0 bips overcharged");

        // Share 0% to 100%: the widest possible trade.
        (single, path) = _capDiscrepancy(0, 10_000);
        emit log_named_uint("0%->100% single x1e4 bips", single);
        emit log_named_uint("0%->100% path estimate x1e4 bips", path);
        assertGe(single, path, "the large order is not undercharged in this case");
        assertApproxEqAbs(single - path, 81_045, 100, "about 8.10 bips overcharged");
    }

    function validate(InventoryCurve.Params memory p) external pure {
        InventoryCurve.validate(p);
    }
}
