// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Live-composition strategy. The design keeps the fair gates, sets `beta` to the worst-case senior-share
 *         weight the junior BPT can reach, REJECTS an instantaneous min(fair, live) cap, and treats any duration-gated
 *         composition-health status as an OPTIONAL product decision. So this reference adds read-only diagnostics (to
 *         MEASURE the realizable-stable gap) and `beta` tests, and no live-composition gate. These tests prove the
 *         diagnostics surface the gap and that `beta` (not a live cap) is the tool that reaches it.
 */
contract DuskLiveCompositionTest is DuskTestBase {
    uint256 internal constant COV = 0.9e18;

    // ============================================================ T8: live-composition diagnostics (no gating)

    /**
     * @notice A drained pool (almost all senior shares, almost no stables) overstates realizable stable capital. The
     *         diagnostic surfaces the gap; the coverage gate is unaffected (it still uses the post-waterfall jtEff).
     */
    function test_T8_diagnostics_surfaceRealizableStableGap_withoutGating() public {
        // Drained share-heavy pool: 100 quote vs 3000 senior. Junior owns all BPT. phi = 3000/4000 = 0.75.
        _deployAccountant(uint64(COV), 0, 0, 0, 0);
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 n = 4000e18;
        DuskKernel k = _deployKernel(address(accountant), makeConfig(100e18, WAD, 3000e18, 1e18, 1e18, n), p, d);
        _seedCheckpoint(n, k.previewJuniorRawNav(WAD));

        uint256 stRaw = (n * 90) / 100; // mild loss; coverage stays satisfied
        DuskKernel.LiveCompositionView memory lc = k.previewLiveComposition(stRaw);
        assertEq(uint8(lc.status), uint8(DuskKernel.SolveStatus.OK), "diagnostic solve ok");

        emit log_named_uint("jtRawFair (== JT_live_raw)", lc.comp.jtRawFair);
        emit log_named_uint("fairQuoteReserve (credited stable)", lc.comp.fairQuoteReserve);
        emit log_named_uint("liveQuoteFloor (realizable stable now)", lc.comp.liveQuoteFloor);
        emit log_named_uint("jtLiveExt (min-cap comparand)", lc.comp.jtLiveExt);

        // (1) The realizable-stable floor is far below the fair-credited stable: the realizability gap.
        assertGt(lc.comp.fairQuoteReserve, lc.comp.liveQuoteFloor, "fair credits more stable than is realizably present");
        assertGt(lc.comp.fairQuoteReserve, lc.comp.liveQuoteFloor * 2, "the gap is large in a drained pool");

        // (2) An instantaneous min(fair, live) cap is a near no-op: jtLiveExt is within a few percent of jtRawFair,
        // because a swap conserves the invariant. The cap cannot reach the realizable-stable gap above.
        assertApproxEqRel(lc.comp.jtLiveExt, lc.comp.jtRawFair, 0.1e18, "min-cap moves only a few percent (near no-op)");

        // (3) The coverage gate is UNAFFECTED by any of this: it uses the post-waterfall jtEff, not live composition.
        DuskKernel.CoverageView memory cv = k.previewCoverage(stRaw);
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(cv.jtRaw));
        assertEq(cv.utilizationWAD, s.utilizationWAD, "coverage gate uses jtEff; diagnostics gate nothing");
    }

    /**
     * @notice In a near-balanced pool the realizable-stable floor covers most of the fair-credited stable: a small
     *         gap, unlike the drained pool's ~13x overstatement. The normal operating state has little to react to.
     */
    function test_T8_balancedPool_smallGap() public {
        _deployAccountant(uint64(COV), 0, 0, 0, 0);
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 n = 2500e18;
        DuskKernel k = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 1000e18, 1e18, 1e18, n), p, d);
        _seedCheckpoint(n, k.previewJuniorRawNav(WAD));

        DuskKernel.LiveCompositionView memory lc = k.previewLiveComposition(n); // at par
        assertEq(uint8(lc.status), uint8(DuskKernel.SolveStatus.OK), "ok");
        emit log_named_uint("liveQuoteFloor", lc.comp.liveQuoteFloor);
        emit log_named_uint("fairQuoteReserve", lc.comp.fairQuoteReserve);
        // Near-balanced (b_q == b_s, rate ~1): the realizable floor is MORE than half the fair-credited stable. (It is
        // not exact because the ECLP's price-1 reserve split is not at b_q == b_s for these geometry params.) Contrast
        // the drained pool above, where the floor is below an eighth of the credited stable.
        assertGt(lc.comp.liveQuoteFloor * 2, lc.comp.fairQuoteReserve, "near-balanced: floor covers most of credited stable");
    }

    // ============================================================ T7: beta is the tool for live correlation

    /**
     * @notice A share-heavy junior BPT with `beta` set to the worst-case senior-share weight produces a higher
     *         coverage requirement (and tighter limits) than `beta = 0`. `beta`, not a live cap, accounts for the
     *         correlation.
     */
    function test_T7_beta_tightensCoverageForCorrelatedBuffer() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 n = 2500e18;
        uint256 stRaw = n; // at par: coverage is satisfied under both betas, so deposit headroom stays positive
        uint64 cov = 0.2e18; // a coverage that both beta = 0 and beta = 1 satisfy for this buffer

        // beta = 0: the junior buffer is treated as uncorrelated with the senior.
        IRoycoAccountant acc0 = _deployAccountant(cov, 0, 0, 0, 0);
        DuskKernel k0 = _deployKernel(address(acc0), makeConfig(1000e18, WAD, 1000e18, 1e18, 1e18, n), p, d);
        _seedCheckpoint(n, k0.previewJuniorRawNav(WAD));
        DuskKernel.CoverageView memory cv0 = k0.previewCoverage(stRaw);
        uint256 maxDep0 = k0.maxSeniorDeposit(stRaw);

        // beta = 1: worst-case correlation (the drained pool can become all-senior, fully correlated).
        IRoycoAccountant acc1 = _deployAccountant(cov, 1e18, 0, 0, 0);
        DuskKernel k1 = _deployKernel(address(acc1), makeConfig(1000e18, WAD, 1000e18, 1e18, 1e18, n), p, d);
        _seedCheckpoint(n, k1.previewJuniorRawNav(WAD));
        DuskKernel.CoverageView memory cv1 = k1.previewCoverage(stRaw);
        uint256 maxDep1 = k1.maxSeniorDeposit(stRaw);

        emit log_named_uint("utilization beta=0", cv0.utilizationWAD);
        emit log_named_uint("utilization beta=1", cv1.utilizationWAD);
        emit log_named_uint("maxSeniorDeposit beta=0", maxDep0);
        emit log_named_uint("maxSeniorDeposit beta=1", maxDep1);

        // beta = 1 raises the coverage requirement (req = (stRaw + jtRaw*beta) * COV), so utilization is higher and the
        // senior-deposit headroom is tighter. The correlated buffer is now accounted for.
        assertGt(cv1.utilizationWAD, cv0.utilizationWAD, "beta=1 raises utilization (correlated buffer counted)");
        assertLt(maxDep1, maxDep0, "beta=1 tightens maxSeniorDeposit");
        // Both still solve to the same rate (beta enters the coverage gate, not the rate solve / P_A).
        assertEq(cv0.seniorRateWAD, cv1.seniorRateWAD, "beta does not change the published rate");
    }
}
