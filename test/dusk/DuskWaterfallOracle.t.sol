// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

/**
 * @notice Phase 1 A2 harness generator (NOT part of the 84-test baseline; exclude with `--no-match-contract
 *         WaterfallOracle`). It (1) asserts the A2 property -- F non-decreasing and 1-Lipschitz in jtRaw -- directly on
 *         the REAL RoycoAccountant, and (2) writes output/dusk_waterfall_oracle.csv for the Python mirror check
 *         (analysis/convergence/tools/check_a2_waterfall.py).
 *
 * @dev F(j) = accountant.previewSyncTrancheAccounting(stRaw, j).stEffectiveNAV, with stRaw and the checkpoint fixed and
 *      only j = jtRaw varying (the solve-time degree of freedom). No fees, dust = 1 wei (DuskTestBase defaults). No
 *      ECLP: F is pure accounting. Each CSV row is self-describing (carries its own checkpoint). `expect_exact = 1`
 *      marks CLEAN-checkpoint rows (stEff == lastSTRaw, jtEff == lastJTRaw, no IL) with senior loss/flat, where the
 *      exact-integer mirror dusk_exact_waterfall.waterfall is wei-faithful (raw deltas equal effective deltas, so the
 *      claim attribution is the identity and the yield branch is not reached). `expect_exact = 0` marks senior-gain or
 *      cross-claim rows, where the mirror is not bit-faithful; for those the harness checks only the A2 property on the
 *      real data, which this test also asserts.
 *
 *      Run: forge test --match-contract WaterfallOracle
 */
contract WaterfallOracleTest is DuskTestBase {
    string internal constant OUT = "output/dusk_waterfall_oracle.csv";

    uint256 internal constant ST_EQ = 2500e18;
    uint256 internal constant JT_EQ = 2000e18;
    uint256 internal constant J_HI = 4500e18;
    uint256 internal constant N_PTS = 300;

    function _u(NAV_UNIT v) internal pure returns (uint256) {
        return toUint256(v);
    }

    function _F(uint256 stRaw, uint256 jtRaw) internal view returns (uint256 stEff) {
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
        return _u(s.stEffectiveNAV);
    }

    function _sweep(uint256 scenario, uint256 expectExact, uint256 stRaw) internal {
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
            uint256 j = (J_HI * i) / N_PTS;
            uint256 stEff = _F(stRaw, j);
            if (have) {
                // A2 on the REAL waterfall: 0 <= F(j) - F(prevJ) <= j - prevJ.
                assertGe(stEff, prevStEff, "A2: F decreased in jtRaw (real accountant)");
                assertLe(stEff - prevStEff, j - prevJ, "A2: F slope > 1 in jtRaw (real accountant)");
            }
            prevJ = j;
            prevStEff = stEff;
            have = true;
            vm.writeLine(
                OUT,
                string.concat(
                    vm.toString(scenario), ",", vm.toString(expectExact), ",",
                    vm.toString(cp[0]), ",", vm.toString(cp[1]), ",", vm.toString(cp[2]), ",", vm.toString(cp[3]), ",",
                    vm.toString(cp[4]), ",", vm.toString(cp[5]), ",",
                    vm.toString(stRaw), ",", vm.toString(j), ",", vm.toString(stEff)
                )
            );
        }
    }

    /// @notice Generate the oracle CSV and assert A2 on the real waterfall across regimes.
    function test_emitWaterfallOracle() public {
        vm.writeFile(OUT, "scenario,expect_exact,last_stRaw,last_jtRaw,last_stEff,last_jtEff,last_stIL,last_jtIL,stRaw,jtRaw,stEff\n");

        // ---- CLEAN checkpoints: mirror is wei-faithful (expect_exact = 1) ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(1, 1, (ST_EQ * 60) / 100); // senior -40% (loss / partial coverage)

        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(2, 1, (ST_EQ * 15) / 100); // senior -85% (deep loss, buffer-exhausted region)

        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(3, 1, ST_EQ); // senior flat (deltaST == 0; JT-only sweep)

        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(4, 1, (ST_EQ * 90) / 100); // senior -10% (shallow loss, full-coverage region)

        // ---- senior GAIN: yield branch reached; mirror not bit-faithful (expect_exact = 0), property-only ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        _sweep(5, 0, (ST_EQ * 130) / 100); // senior +30% (ST gain -> IL recovery -> yield split)

        // ---- CROSS-CLAIM checkpoint (stIL booked via a preOp loss): mirror not bit-faithful (expect_exact = 0) ----
        _deployAccountantNoFee();
        _seedCheckpoint(ST_EQ, JT_EQ);
        // Impair so the checkpoint carries stIL and a senior claim on JT raw (stEff > lastSTRaw).
        accountant.preOpSyncTrancheAccounting(toNAVUnits((ST_EQ * 40) / 100), toNAVUnits((JT_EQ * 60) / 100));
        _sweep(6, 0, (ST_EQ * 50) / 100); // recovery solve on an impaired / propped checkpoint
        _sweep(7, 0, (ST_EQ * 70) / 100); // higher recovery on the same checkpoint
    }
}
