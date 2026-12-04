// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {InventoryCurve} from "../src/InventoryCurve.sol";
import {ReserveMarketScript} from "../script/ReserveMarket.s.sol";

/// Parsing of the deployment script's pricing values. Pure, so it needs no fork.
contract ReserveMarketScriptParamsTest is Test {
    ReserveMarketScript script = new ReserveMarketScript();
    uint256 accepted;

    function test_defaultsAndBoundariesAreAccepted() public view {
        InventoryCurve.Params memory p = script.parseParams(10, 90, 200);
        assertEq(p.baseBips, 10);
        assertEq(p.slopeBips, 90);
        assertEq(p.maxBips, 200);
        p = script.parseParams(0, 0, 0);
        assertEq(p.maxBips, 0);
        p = script.parseParams(10, 500, 9999);
        assertEq(p.slopeBips, 500);
        assertEq(p.maxBips, 9999);
    }

    function test_wrappedValuesAreRejectedNotTruncated() public {
        uint256 w = uint256(type(uint16).max) + 1; // 65536 wraps to 0 as a uint16
        vm.expectRevert(abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "BASE_BIPS", w));
        script.parseParams(w, 90, 200);
        vm.expectRevert(abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "BASE_BIPS", w + 10));
        script.parseParams(w + 10, 90, 200);
        vm.expectRevert(abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "SLOPE_BIPS", w));
        script.parseParams(10, w, 200);
        vm.expectRevert(abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "SLOPE_BIPS", w + 90));
        script.parseParams(10, w + 90, 200);
        vm.expectRevert(abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "MAX_BIPS", w));
        script.parseParams(10, 90, w);
        vm.expectRevert(abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "MAX_BIPS", w + 200));
        script.parseParams(10, 90, w + 200);
        vm.expectRevert(
            abi.encodeWithSelector(ReserveMarketScript.ValueTooLarge.selector, "MAX_BIPS", type(uint256).max)
        );
        script.parseParams(10, 90, type(uint256).max);
    }

    function test_curveLimitsStillApplyAfterNarrowing() public {
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        script.parseParams(11, 90, 200); // base above 10
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        script.parseParams(10, 501, 600); // slope above 500
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        script.parseParams(10, 90, 10_000); // max at 100%
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        script.parseParams(10, 90, 5); // base above max
        // The largest in-range uint16 that the curve rejects: not wrapped, rejected by validate.
        vm.expectRevert(InventoryCurve.InvalidParams.selector);
        script.parseParams(10, 90, type(uint16).max);
    }

    /// Anything that fits in a uint16 and passes the curve limits comes back unchanged.
    function testFuzz_acceptedValuesAreNeverAltered(uint256 b, uint256 s, uint256 m) public {
        b = bound(b, 0, 12);
        s = bound(s, 0, 520);
        m = bound(m, 0, 10_000);
        try script.parseParams(b, s, m) returns (InventoryCurve.Params memory p) {
            assertEq(p.baseBips, b);
            assertEq(p.slopeBips, s);
            assertEq(p.maxBips, m);
            ++accepted;
        } catch {}
    }
}
