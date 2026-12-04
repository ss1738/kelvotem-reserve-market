// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {ReserveMarketScript} from "../script/ReserveMarket.s.sol";

/// Runs the deployment script's `simulate()` as a test, so a change that breaks mining, deployment
/// or the bootstrap, swap, redeem and withdraw cycle fails the suite. Needs `--fork-url`.
contract ReserveMarketScriptForkTest is Test {
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    uint160 constant FLAGS = Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;

    function test_simulateRunsTheFullCycle() public {
        require(USDC.code.length > 0, "run with --fork-url pointing at Ethereum mainnet");
        ReserveMarketScript script = new ReserveMarketScript();
        ReserveMarketScript.CycleResult memory r = script.simulate();

        // The mined address carries exactly the required flags and the vault points at it.
        assertEq(uint160(address(r.deployment.hook)) & Hooks.ALL_HOOK_MASK, FLAGS);
        assertEq(r.deployment.vault.hook(), address(r.deployment.hook));
        assertGt(address(r.deployment.hook).code.length, 0);

        // Swap: the supplier is paid less than the StataToken's USDC value (the spread), but not nothing.
        assertGt(r.usdcReceived, 0);
        assertLt(r.usdcReceived, 100_000e6, "paid less than the 100,000 USDC the StataToken was worth");
        assertGt(r.usdcReceived, 99_000e6, "the spread is small");

        // Redeem and withdraw: the vault is emptied and the funder gets back at least the deposit.
        assertEq(r.stataRedeemed, r.stataSold, "the vault took the whole StataToken input");
        assertGt(r.usdcFromRedeem, 0);
        assertEq(r.deployment.vault.totalShares(), 0);
        assertEq(r.stataWithdrawn, 0, "nothing but USDC is left to withdraw");
        assertGe(r.usdcWithdrawn + 1, r.bootstrapDeposit);
    }
}
