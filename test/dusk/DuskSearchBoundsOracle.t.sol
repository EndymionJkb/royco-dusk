// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/**
 * @notice Phase 2 upper-bound oracle (NOT part of the 84-test baseline; exclude with `--no-match-contract
 *         SearchBoundsOracle`). It evaluates the REAL waterfall F(j) = previewSyncTrancheAccounting(stRaw, j).stEff over
 *         a WIDE j sweep for checkpoints that the exact-integer mirror is NOT faithful to (covered/propped and
 *         self-liquidation-bonus checkpoints, where the real code attributes part of the junior delta to senior), plus
 *         the mirror-faithful uncovered checkpoints for cross-validation. It writes
 *         output/dusk_search_bounds_oracle.csv for analysis/convergence/tools/check_upper_bound.py.
 *
 * @dev Each row is self-describing: it carries its own checkpoint (last_*), the fixed stRaw, the swept j, and F(j). The
 *      Python checker reconstructs the senior claim-on-junior attribution from the checkpoint columns and tests the
 *      entitled-value cap. The `covered` flag marks checkpoints with lastSTEff > lastSTRaw (the senior carries a
 *      proportional claim on the junior raw NAV, so F(j) grows with j and the rate-independent cap does NOT apply).
 *
 *      Run: forge test --match-contract SearchBoundsOracle
 */
contract DuskSearchBoundsOracleTest is DuskTestBase {
    string internal constant OUT = "output/dusk_search_bounds_oracle.csv";

    uint256 internal constant ST_EQ = 2500e18;
    uint256 internal constant JT_EQ = 2000e18;
    uint256 internal constant N_PTS = 240;

    function _u(NAV_UNIT v) internal pure returns (uint256) {
        return toUint256(v);
    }

    function _F(uint256 stRaw, uint256 jtRaw) internal view returns (uint256 stEff) {
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
        return _u(s.stEffectiveNAV);
    }

    /// @dev Sweep j in [0, jHi] at the current accountant checkpoint and emit rows; assert A2 (mono + 1-Lipschitz).
    function _sweep(uint256 scenario, uint256 covered, uint256 stRaw, uint256 jHi) internal {
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        uint256[6] memory cp = [
            _u(st.lastSTRawNAV),
            _u(st.lastJTRawNAV),
            _u(st.lastSTEffectiveNAV),
            _u(st.lastJTEffectiveNAV),
            _u(st.lastSTImpermanentLoss),
            _u(st.lastJTImpermanentLoss)
        ];

        uint256 prevJ;
        uint256 prevStEff;
        bool have;
        for (uint256 i = 0; i <= N_PTS; i++) {
            uint256 j = (jHi * i) / N_PTS;
            uint256 stEff = _F(stRaw, j);
            if (have) {
                assertGe(stEff, prevStEff, "A2: F decreased in jtRaw (real accountant)");
                assertLe(stEff - prevStEff, j - prevJ, "A2: F slope > 1 in jtRaw (real accountant)");
            }
            prevJ = j;
            prevStEff = stEff;
            have = true;
            vm.writeLine(
                OUT,
                string.concat(
                    vm.toString(scenario), ",", vm.toString(covered), ",",
                    vm.toString(cp[0]), ",", vm.toString(cp[1]), ",", vm.toString(cp[2]), ",", vm.toString(cp[3]), ",",
                    vm.toString(cp[4]), ",", vm.toString(cp[5]), ",",
                    vm.toString(stRaw), ",", vm.toString(j), ",", vm.toString(stEff)
                )
            );
        }
    }

    /// @notice Emit the Phase 2 upper-bound oracle CSV across uncovered, covered, and bonus checkpoints.
    function test_emitSearchBoundsOracle() public {
        vm.writeFile(OUT, "scenario,covered,last_stRaw,last_jtRaw,last_stEff,last_jtEff,last_stIL,last_jtIL,stRaw,jtRaw,stEff\n");

        // The sweep upper end is many multiples of the equilibrium junior NAV, to expose F's growth in j on the
        // covered checkpoints (where it does not saturate). The accountant's F is pure NAV arithmetic with no balance
        // cap, so a large j is well-defined; the E-CLP P_A(y) is what actually bounds j in a real solve.
        uint256 jWide = JT_EQ * 80;

        // ---- (1) UNCOVERED, clean checkpoint, deep senior loss: cap is lastSTEff (deltaSTraw < 0, no IL). ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(1, 0, (ST_EQ * 30) / 100, jWide); // senior -70%

        // ---- (2) UNCOVERED, clean checkpoint, senior gain: cap is lastSTEff + deltaSTraw. ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(2, 0, (ST_EQ * 130) / 100, jWide); // senior +30%

        // ---- (3) UNCOVERED with senior IL: a prior uncovered loss books stIL with stEff == lastSTRaw (no claim on
        //          junior raw). Junior gains recover the IL, so the cap MUST add lastSTImpermanentLoss. ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        // Step 1: drain the junior buffer to zero (junior raw -> 0, junior absorbs its own loss; no senior IL yet).
        accountant.preOpSyncTrancheAccounting(toNAVUnits(ST_EQ), toNAVUnits(uint256(0)));
        // Step 2: impose a senior loss the empty buffer cannot cover -> stIL booked, stEff tracks stRaw down
        // (uncovered: lastSTEff == lastSTRaw, no senior claim on junior raw).
        accountant.preOpSyncTrancheAccounting(toNAVUnits((ST_EQ * 80) / 100), toNAVUnits(uint256(0)));
        IRoycoAccountant.RoycoAccountantState memory s3 = accountant.getState();
        assertGt(_u(s3.lastSTImpermanentLoss), 0, "scenario 3 did not book senior IL");
        assertEq(_u(s3.lastSTEffectiveNAV), _u(s3.lastSTRawNAV), "scenario 3 checkpoint should be uncovered");
        _sweep(3, 0, (ST_EQ * 80) / 100, jWide); // senior flat on the IL checkpoint

        // ---- (4) COVERED / propped checkpoint via junior coverage of a senior loss: stEff > lastSTRaw, so the senior
        //          carries a proportional claim (kappa>0) on the junior raw NAV and F(j) GROWS with j. ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        // Senior raw -500 fully covered by the junior buffer: stEff stays 2500 > stRaw 2000, jtIL booked.
        accountant.preOpSyncTrancheAccounting(toNAVUnits((ST_EQ * 80) / 100), toNAVUnits(JT_EQ));
        _sweep(4, 1, (ST_EQ * 80) / 100, jWide); // solve on the propped checkpoint

        // ---- (5) BONUS-produced propped checkpoint: a self-liquidation bonus on an ST_REDEEM books junior-funded NAV
        //          into the senior effective NAV, lifting lastSTEff above lastSTRaw (Part B). ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        // ST_REDEEM: senior raw -500, junior raw flat, with a 400 self-liquidation bonus funded by the junior buffer.
        // postOp: jtEff -= 400 (2000->1600); stEff -= (500 - 400) (2500->2400). Conservation: 2000+2000 == 2400+1600.
        accountant.postOpSyncTrancheAccounting(
            Operation.ST_REDEEM, toNAVUnits((ST_EQ * 80) / 100), toNAVUnits(JT_EQ), toNAVUnits(uint256(400e18))
        );
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        // Assert the bonus produced a propped checkpoint (lastSTEff > lastSTRaw) and conservation holds.
        assertGt(_u(st.lastSTEffectiveNAV), _u(st.lastSTRawNAV), "bonus did not prop the senior effective NAV");
        assertEq(
            _u(st.lastSTRawNAV) + _u(st.lastJTRawNAV),
            _u(st.lastSTEffectiveNAV) + _u(st.lastJTEffectiveNAV),
            "post-bonus checkpoint violates NAV conservation"
        );
        _sweep(5, 1, (ST_EQ * 80) / 100, jWide);
    }

    // Pool for the real-kernel covered-checkpoint solve: b_q = b_s = 1000, junior owns all BPT (f=1), N = 2500
    // (phi = 0.4). The wide E-CLP fixture has band y in [1/beta, 1/alpha] = [0.667, 2.0].
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;

    /// @notice On a COVERED (propped) checkpoint, the real kernel (real F composed with real Gyro P) solves to a rate
    ///         inside the band, so the default band endpoint straddles the covered root. This is the real-code check
    ///         behind Section 1.4.2's covered-root-in-band claim; the exact-integer mirror is NOT faithful on a propped
    ///         checkpoint (Phase 1 Section 2.2), so the assertion runs against the real RoycoAccountant + GyroECLPMath.
    function test_coveredCheckpointRootInBand() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);

        // Seed a clean par checkpoint (stEff = N, jtEff = P(1.0)), then cover a senior loss via preOp so the checkpoint
        // is propped: lastSTEff (held at N) > lastSTRaw (dropped), with the junior buffer absorbing the loss.
        uint256 jtPar = kernel.previewJuniorRawNav(WAD);
        _seedCheckpoint(N, jtPar);
        uint256 stRawLow = (N * 80) / 100; // senior raw -20%, covered by the junior buffer
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stRawLow), toNAVUnits(jtPar));

        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        assertGt(_u(st.lastSTEffectiveNAV), _u(st.lastSTRawNAV), "checkpoint should be covered (propped)");

        // Solve at the propped raw NAV over the default band; assert it converges and the rate lands inside the band.
        (uint256 loX, uint256 hiX) = kernel.defaultBracket();
        DuskKernel.SolveResult memory r = kernel.previewSolve(stRawLow, loX, hiX, 1e4, kernel.MAX_ITER());
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "covered solve converged over the band");
        uint256 yLoWad = Math_mulDiv(WAD, WAD, uint256(p.beta)); // 1/beta in WAD
        uint256 yHiWad = Math_mulDiv(WAD, WAD, uint256(p.alpha)); // 1/alpha in WAD
        assertGe(r.seniorRateWAD, yLoWad, "rate >= 1/beta (in band)");
        assertLe(r.seniorRateWAD, yHiWad, "rate <= 1/alpha (in band)");
    }

    function Math_mulDiv(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return (a * b) / c;
    }
}
