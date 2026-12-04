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

    function validate(InventoryCurve.Params memory p) external pure {
        InventoryCurve.validate(p);
    }
}
