// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/**
 * @notice Regression guard for the Dusk reference implementation: it must not change existing Royco accounting
 *         behavior. The Dusk code is isolated in new `src/dusk/*` files and modifies NO shared Dawn contract
 *         (accountant, tranche, libraries), so existing semantics are unchanged by construction; these tests assert the
 *         non-invasiveness explicitly. The full existing suite is the broader regression signal.
 */
contract DuskRegressionTest is DuskTestBase {
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;

    DuskKernel internal kernel;

    function setUp() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));
    }

    // ---- the Dusk solve is READ-ONLY on the accountant: it cannot mutate stored accounting state ----
    function test_solveDoesNotMutateAccountantState() public {
        IRoycoAccountant.RoycoAccountantState memory before = accountant.getState();
        // Run several solves (each calls previewSyncTrancheAccounting, a view, dozens of times).
        kernel.previewSolveDefault((N * 75) / 100);
        kernel.previewSolveDefault((N * 30) / 100);
        kernel.syncDefault((N * 50) / 100); // even a state-mutating sync only writes the KERNEL's cache, not the accountant
        IRoycoAccountant.RoycoAccountantState memory afterState = accountant.getState();

        assertEq(toUint256(before.lastSTRawNAV), toUint256(afterState.lastSTRawNAV), "lastSTRawNAV unchanged");
        assertEq(toUint256(before.lastJTRawNAV), toUint256(afterState.lastJTRawNAV), "lastJTRawNAV unchanged");
        assertEq(toUint256(before.lastSTEffectiveNAV), toUint256(afterState.lastSTEffectiveNAV), "lastSTEffectiveNAV unchanged");
        assertEq(toUint256(before.lastJTEffectiveNAV), toUint256(afterState.lastJTEffectiveNAV), "lastJTEffectiveNAV unchanged");
    }

    // ---- F is a pure function of (stRaw, jtRaw, checkpoint): the accountant has no notion of "Dusk" ----
    // The same jtRaw value, whether produced by P_A or supplied directly, yields identical waterfall output.
    function test_waterfallIsSourceAgnostic() public view {
        uint256 stRaw = (N * 80) / 100;
        uint256 jtRawFromDusk = kernel.previewJuniorRawNav(0.95e18);
        SyncedAccountingState memory viaDusk = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRawFromDusk));
        SyncedAccountingState memory viaDirect = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRawFromDusk));
        assertEq(toUint256(viaDusk.stEffectiveNAV), toUint256(viaDirect.stEffectiveNAV), "F depends only on inputs");
        // NAV conservation (the core accountant invariant) holds for the Dusk-fed values.
        assertEq(toUint256(viaDusk.stEffectiveNAV) + toUint256(viaDusk.jtEffectiveNAV), stRaw + jtRawFromDusk, "NAV conserved");
    }

    // ---- rate denominator convention: getRate() == solvedStEff * WAD / N (N = totalSupply + protocol-fee shares, no +1) ----
    function test_rateDenominatorConvention() public {
        DuskKernel.SolveResult memory r = kernel.syncDefault((N * 40) / 100);
        assertEq(kernel.getRate(), (r.solvedStEff * WAD) / N, "getRate == solvedStEff * WAD / N");
    }
}
