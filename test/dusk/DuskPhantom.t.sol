// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskCoverageLib } from "../../src/dusk/DuskCoverageLib.sol";
import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Self-coverage tests (corrected).
 *
 * The junior BPT contains senior shares. The FULL P_A marks them at the propped-up effective rate `y*`, so P_A
 * carries a self-supported amount `V_S`. But the gate buffer `JT_EFFECTIVE_NAV` is fixed by NAV conservation
 * (`stRaw + jtRaw == stEff + jtEff`, enforced by the accountant) and already EXCLUDES `V_S`: it marks the junior's
 * in-pool senior shares at the RAW backing rate `y_raw`. These tests assert that cancellation, show that subtracting
 * `V_S` again would double-count (fabricating a coverage failure), and check that the diagnostic `V_S` clamps to zero
 * when the senior is not propped. They replace the earlier suite, which asserted the (incorrect) phantom-stripped
 * "coverage flip" as desired behavior.
 */
contract DuskPhantomTest is DuskTestBase {
    uint64 internal constant COV = 0.9e18; // 90% coverage
    uint96 internal constant BETA = 0;

    function _deploy(uint256 bQ, uint256 bS, uint256 n) internal returns (DuskKernel k) {
        _deployAccountant(COV, BETA, 0, 0, 0);
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        k = _deployKernel(address(accountant), makeConfig(bQ, WAD, bS, 1e18, 1e18, n), p, d);
        _seedCheckpoint(n, k.previewJuniorRawNav(WAD)); // par checkpoint
    }

    // ---- the internal self-supported coverage cancels in JT_EFFECTIVE_NAV (the NAV-conservation argument) ----
    function test_internalCoverageCancelsInJtEffective() public {
        // Share-heavy pool (200 quote vs 2000 senior); junior owns all BPT (f = 1); senior down 20%, so it is propped.
        uint256 n = 2040e18;
        DuskKernel k = _deploy(200e18, 2000e18, n);
        uint256 stRaw = (n * 80) / 100;

        DuskKernel.SolveResult memory r = k.syncDefault(stRaw);
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(r.jtRaw));
        uint256 jtEff = toUint256(s.jtEffectiveNAV);
        uint256 stEff = toUint256(s.stEffectiveNAV);

        // The senior IS propped above its raw backing, so the phantom V_S is present in the FULL P_A.
        assertGt(stEff, stRaw, "senior propped: stEff > stRaw");
        // f = 1 here, so the whole-pool senior leg equals the junior's senior-share exposure.
        uint256 seniorFair = k.previewSeniorReserveNavFair(r.seniorRateWAD);
        uint256 vS = DuskCoverageLib.phantomVS(seniorFair, 1e18, 1e18, r.solvedStEff, stRaw);
        assertGt(vS, 0, "V_S > 0 (P_A marks the in-pool senior shares above raw)");

        // (1) jtEff is EXACTLY the NAV-conservation residual the accountant enforces.
        assertEq(jtEff, stRaw + r.jtRaw - stEff, "jtEff == stRaw + jtRaw - stEff (conservation)");

        // (2) Decompose jtEff from the fair reserves, each term computed INDEPENDENTLY (not as a residual):
        //       A_INTERNAL   = junior's in-pool senior shares marked at the RAW rate  = seniorFair * (y_raw / y*)
        //       STABLES      = junior's quote-leg share                               = jtRaw - seniorFair  (f = 1)
        //       COV_EXTERNAL = coverage owed to EXTERNAL senior holders               = (N - count) * (y* - y_raw)
        uint256 aInternal = Math.mulDiv(seniorFair, stRaw, stEff); // seniorFair * y_raw / y*
        uint256 stables = r.jtRaw - seniorFair;
        uint256 seniorCount = Math.mulDiv(seniorFair, n, stEff); // seniorFair / y*
        uint256 covExternal = Math.mulDiv(n - seniorCount, stEff - stRaw, n); // (N - count) * (y* - y_raw)
        // jtEff == A_INTERNAL + STABLES - COV_EXTERNAL, with NO +V_S term: the internal coverage cancelled.
        assertApproxEqAbs(jtEff, aInternal + stables - covExternal, 1e7, "jtEff == A_INTERNAL + STABLES - COV_EXTERNAL");

        // (3) The senior-leg contribution to jtEff is marked at y_raw (aInternal == seniorFair - V_S), not at y*.
        assertApproxEqAbs(aInternal, seniorFair - vS, 1e7, "in-pool senior shares enter jtEff at y_raw");
    }

    // ---- subtracting V_S from JT_EFFECTIVE_NAV would double-count and fabricate a coverage failure ----
    function test_subtractingVsWouldDoubleCount() public {
        uint256 n = 2040e18;
        DuskKernel k = _deploy(200e18, 2000e18, n);
        uint256 stRaw = (n * 80) / 100;

        DuskKernel.SolveResult memory r = k.syncDefault(stRaw);
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(r.jtRaw));
        uint256 jtEff = toUint256(s.jtEffectiveNAV);
        uint256 vS = DuskCoverageLib.phantomVS(k.previewSeniorReserveNavFair(r.seniorRateWAD), 1e18, 1e18, r.solvedStEff, stRaw);
        assertGt(vS, 0, "phantom present in P_A");

        // CORRECT: the accountant's coverage verdict uses jtEff directly and is satisfied.
        assertLe(s.utilizationWAD, WAD, "coverage satisfied using jtEff (correct)");

        // DOUBLE-COUNT: subtracting V_S from jtEff lowers the buffer below the requirement and flips coverage to a
        // (false) failure. jtEff already excludes V_S (see test_internalCoverageCancelsInJtEffective), so this removes
        // the same internal coverage twice.
        uint256 jtEffMinusVs = jtEff - vS;
        assertLt(jtEffMinusVs, jtEff, "jtEff - V_S is strictly lower");
        uint256 req = Math.mulDiv(COV, stRaw, WAD, Math.Rounding.Ceil); // beta = 0 => requirement = COV * stRaw
        uint256 utilDoubleCounted = Math.mulDiv(req, WAD, jtEffMinusVs, Math.Rounding.Ceil); // COV*stRaw / (jtEff - V_S)
        assertGt(utilDoubleCounted, WAD, "subtracting V_S fabricates a coverage failure (double-count)");

        // The kernel's previewCoverage uses jtEff (no strip), so it agrees with the accountant and still surfaces V_S.
        DuskKernel.CoverageView memory v = k.previewCoverage(stRaw);
        assertTrue(v.coverageSatisfied, "previewCoverage uses jtEff -> satisfied");
        assertEq(v.utilizationWAD, s.utilizationWAD, "previewCoverage utilization == accountant utilization");
        assertEq(v.jtEff, jtEff, "previewCoverage jtEff == accountant jtEff");
        assertGt(v.vS, 0, "V_S still surfaced as a diagnostic");
    }

    // ---- diagnostic V_S clamps to zero when the senior is not propped (y_raw >= y*) ----
    function test_vsClampZeroWhenRawRateExceedsSolvedRate() public {
        uint256 n = 2040e18;
        DuskKernel k = _deploy(200e18, 2000e18, n);
        uint256 seniorFair = k.previewSeniorReserveNavFair(WAD);
        assertGt(seniorFair, 0, "seniorFair > 0");

        // y* < y_raw: the normal regime where senior yield accrues to junior and no coverage event has occurred.
        // The unclamped (1 - y_raw/y*) is negative; phantomVS must clamp to zero.
        assertEq(DuskCoverageLib.phantomVS(seniorFair, 1e18, 1e18, 1000e18, 1100e18), 0, "y* < y_raw => V_S == 0");
        // y* == y_raw: at par, nothing is propped.
        assertEq(DuskCoverageLib.phantomVS(seniorFair, 1e18, 1e18, 1000e18, 1000e18), 0, "y* == y_raw => V_S == 0");
        // y* > y_raw: senior propped, V_S becomes positive (the boundary the clamp guards).
        assertGt(DuskCoverageLib.phantomVS(seniorFair, 1e18, 1e18, 1000e18, 800e18), 0, "y* > y_raw => V_S > 0");
    }

    // ---- a solved state with no impairment is not propped, so the diagnostic V_S is zero ----
    function test_vsZero_whenSolvedRateNotPropped() public {
        uint256 n = 2040e18;
        DuskKernel k = _deploy(200e18, 2000e18, n);
        DuskKernel.SolveResult memory r = k.syncDefault(n); // no impairment: solvedStEff ~ stRaw, rate ~ 1.0
        uint256 vS = DuskCoverageLib.phantomVS(k.previewSeniorReserveNavFair(r.seniorRateWAD), 1e18, 1e18, r.solvedStEff, n);
        assertEq(vS, 0, "no coverage provided => V_S == 0");
    }

    // ---- max-deposit / max-withdraw gates delegate to the accountant's jtEff-based limits (no phantom strip) ----
    function test_maxGatesUseAccountantBuffer() public {
        uint256 n = 2040e18;
        DuskKernel k = _deploy(200e18, 2000e18, n);
        uint256 stRaw = (n * 80) / 100;
        DuskKernel.SolveResult memory r = k.syncDefault(stRaw);

        uint256 kDep = k.maxSeniorDeposit(stRaw);
        uint256 aDep = toUint256(accountant.maxSTDepositGivenCoverage(toNAVUnits(stRaw), toNAVUnits(r.jtRaw)));
        assertEq(kDep, aDep, "maxSeniorDeposit == accountant.maxSTDepositGivenCoverage (jtEff buffer, no strip)");

        uint256 claimSt = 500e18;
        uint256 claimJt = 500e18;
        uint256 kWd = k.maxJuniorWithdraw(stRaw, claimSt, claimJt);
        (NAV_UNIT aWd,,) = accountant.maxJTWithdrawalGivenCoverage(toNAVUnits(stRaw), toNAVUnits(r.jtRaw), toNAVUnits(claimSt), toNAVUnits(claimJt));
        assertEq(kWd, toUint256(aWd), "maxJuniorWithdraw == accountant.maxJTWithdrawalGivenCoverage (jtEff buffer, no strip)");
    }

    // ---- quote-rich pool: coverage uses jtEff and passes; the verdict matches the accountant ----
    function test_quoteRich_coverageUsesJtEff() public {
        uint256 n = 204e18;
        DuskKernel k = _deploy(2000e18, 200e18, n); // quote-dominated pool
        uint256 stRaw = (n * 80) / 100;
        DuskKernel.CoverageView memory v = k.previewCoverage(stRaw);
        assertEq(uint8(v.status), uint8(DuskKernel.SolveStatus.OK), "solve ok");
        assertTrue(v.coverageSatisfied, "coverage satisfied (jtEff buffer)");
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(v.jtRaw));
        assertEq(v.utilizationWAD, s.utilizationWAD, "verdict matches the accountant");
    }
}
