// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { NAV_UNIT, toNAVUnits } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/**
 * @notice Fixed-point solver tests: the real Royco waterfall F composed with the real Gyro P_A, solved by integer
 *         bisection in DuskKernel.
 */
contract DuskFixedPointTest is DuskTestBase {
    DuskKernel internal kernel;

    // Pool: b_q_raw = b_s_raw = 1000, junior owns all BPT (f=1), 40% of senior supply sits in the pool (N = 2500).
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant JBPT = 1e18;
    uint256 internal constant BPT_SUPPLY = 1e18; // f = JBPT/BPT_SUPPLY = 1
    uint256 internal constant N = 2500e18; // total senior share supply (phi = B_S/N = 0.4)
    uint256 internal constant TOL = 1e4; // tight tolerance for precise assertions

    function setUp() public {
        _deployAccountantNoFee();
        kernel = _kernel(N, JBPT, BPT_SUPPLY);
    }

    function _kernel(uint256 n, uint256 jbpt, uint256 bptSupply) internal returns (DuskKernel) {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        return _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, jbpt, bptSupply, n), p, d);
    }

    function _seedPar() internal returns (uint256 stEq, uint256 jtEq) {
        stEq = N; // par rate 1.0 => stEff = N
        jtEq = kernel.previewJuniorRawNav(WAD); // P_A(1.0)
        _seedCheckpoint(stEq, jtEq);
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x >= 0 ? uint256(x) : uint256(-x);
    }

    function _solve(uint256 stRaw) internal view returns (DuskKernel.SolveResult memory) {
        (uint256 lo, uint256 hi) = kernel.defaultBracket();
        return kernel.previewSolve(stRaw, lo, hi, TOL, kernel.MAX_ITER());
    }

    // ---- normal equilibrium: junior buffer dwarfs the loss => senior fully protected, rate stays 1.0 ----

    function test_solve_par_noLoss() public {
        (uint256 stEq,) = _seedPar();
        DuskKernel.SolveResult memory r = _solve(stEq);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "converge");
        assertApproxEqAbs(r.solvedStEff, N, TOL, "x* ~ N");
        assertApproxEqAbs(r.seniorRateWAD, WAD, 1e3, "rate ~ 1.0");
    }

    function test_solve_moderateLoss_fullyCovered_rateStaysPar() public {
        (uint256 stEq,) = _seedPar();
        uint256 stRaw1 = (stEq * 75) / 100; // senior -25%, loss 625 << buffer ~1998 => full coverage
        DuskKernel.SolveResult memory r = _solve(stRaw1);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "converge");
        // Senior fully protected: effective NAV stays at par, rate stays 1.0.
        assertApproxEqAbs(r.solvedStEff, N, TOL, "senior fully covered => x* ~ N");
        assertApproxEqAbs(r.seniorRateWAD, WAD, 1e3, "rate stays 1.0");
        emit log_named_uint("rate (WAD)", r.seniorRateWAD);
    }

    // ---- senior impairment with PARTIAL coverage: buffer exhausted, rate drops, the circular fixed point bites ----

    function test_solve_deepLoss_partialCoverage_circular() public {
        (uint256 stEq, uint256 jtEq) = _seedPar();
        uint256 stRaw1 = (stEq * 15) / 100; // senior -85%, loss 2125 > buffer ~1998 => partial coverage
        DuskKernel.SolveResult memory r = _solve(stRaw1);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "converge");
        assertLe(_abs(r.residual), TOL, "residual within tol");

        // Junior buffer exhausted => stEff == stRaw1 + jtRaw (junior fully consumed into senior).
        assertApproxEqAbs(r.solvedStEff, stRaw1 + r.jtRaw, 2 * TOL, "stEff = stRaw + jtRaw (buffer drained)");
        // Rate strictly between the raw rate (0.15) and par (1.0): senior partially protected.
        assertGt(r.seniorRateWAD, 0.15e18, "rate above raw backing");
        assertLt(r.seniorRateWAD, WAD, "rate below par (uncovered loss)");
        assertLt(r.solvedStEff, stEq, "senior took some loss");
        assertGt(r.solvedStEff, stRaw1, "but junior absorbed some");

        emit log_named_uint("solved stEff (x*)", r.solvedStEff);
        emit log_named_uint("solved rate (WAD)", r.seniorRateWAD);
        emit log_named_uint("jtRaw = P_A(rate*)", r.jtRaw);
        emit log_named_uint("iterations", r.iterations);
        emit log_named_int("residual (wei)", r.residual);
    }

    // ---- senior recovery: from an impaired checkpoint, senior underlying recovers ----

    function test_solve_seniorRecovery() public {
        // Seed an already-impaired checkpoint: senior lost value, junior covered (jtEff reduced, stIL booked).
        uint256 stEq = N;
        uint256 jtEq = kernel.previewJuniorRawNav(WAD);
        _seedCheckpoint(stEq, jtEq);
        // Drive an impairment into the checkpoint via a preOp-style sync (as KERNEL) so IL is recorded.
        uint256 stLowRaw = (stEq * 40) / 100;
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stLowRaw), toNAVUnits(kernel.previewJuniorRawNav(0.6e18)));
        // Now senior recovers: solve at a higher senior raw NAV.
        uint256 stRecover = (stEq * 70) / 100;
        DuskKernel.SolveResult memory r = _solve(stRecover);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "converge on recovery");
        assertLe(_abs(r.residual), TOL, "residual within tol");
        emit log_named_uint("recovery rate (WAD)", r.seniorRateWAD);
    }

    // ---- deterministic convergence: identical inputs -> identical output ----

    function test_solve_deterministic() public {
        (uint256 stEq,) = _seedPar();
        uint256 stRaw1 = (stEq * 30) / 100;
        DuskKernel.SolveResult memory r1 = _solve(stRaw1);
        DuskKernel.SolveResult memory r2 = _solve(stRaw1);
        assertEq(r1.solvedStEff, r2.solvedStEff, "deterministic x*");
        assertEq(r1.seniorRateWAD, r2.seniorRateWAD, "deterministic rate");
        assertEq(r1.iterations, r2.iterations, "deterministic iterations");
    }

    // ---- fail-closed: bracket with no sign change is rejected ----

    function test_solve_badBracket_noSignChange_failsClosed() public {
        (uint256 stEq,) = _seedPar();
        uint256 stRaw1 = (stEq * 75) / 100;
        // Bracket entirely ABOVE the root (both endpoints give E < 0): no sign change.
        DuskKernel.SolveResult memory r = kernel.previewSolve(stRaw1, 3 * N, 4 * N, TOL, kernel.MAX_ITER());
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.NO_SIGN_CHANGE), "must fail closed");
    }

    // ---- max-iteration failure: too few iterations to converge ----

    function test_solve_maxIterFailure() public {
        (uint256 stEq,) = _seedPar();
        uint256 stRaw1 = (stEq * 15) / 100;
        (uint256 lo, uint256 hi) = kernel.defaultBracket();
        // 3 iterations cannot narrow a ~3000e18-wide bracket to 1-wei tol.
        DuskKernel.SolveResult memory r = kernel.previewSolve(stRaw1, lo, hi, 1, 3);
        assertTrue(uint8(r.status) != uint8(DuskKernel.SolveStatus.OK), "must not report OK");
    }

    // ---- residual-tolerance guard soundness ----
    // E is 1-Lipschitz, so once the interval narrows to `tol` the residual is <= tol; a "converged but residual > tol"
    // state is unreachable (it is subsumed by the max-iter guard). We therefore test the GUARD INVARIANT: whenever the
    // solver reports OK, |residual| <= tol. (tol=0 is satisfiable iff an exact integer root exists.)
    function test_solve_okImpliesResidualWithinTol() public {
        (uint256 stEq,) = _seedPar();
        (uint256 lo, uint256 hi) = kernel.defaultBracket();
        uint256 mi = kernel.MAX_ITER();
        uint256[5] memory tols = [uint256(0), 1, 1e3, 1e6, 1e9];
        uint256[3] memory losses = [uint256(15), 40, 75];
        for (uint256 i = 0; i < losses.length; i++) {
            uint256 stRaw1 = (stEq * losses[i]) / 100;
            for (uint256 j = 0; j < tols.length; j++) {
                DuskKernel.SolveResult memory r = kernel.previewSolve(stRaw1, lo, hi, tols[j], mi);
                if (uint8(r.status) == uint8(DuskKernel.SolveStatus.OK)) {
                    assertLe(_abs(r.residual), tols[j], "OK => residual within tol");
                }
            }
        }
    }

    // ---- no stale rate published on failure ----

    function test_sync_failClosed_noStaleRate() public {
        (uint256 stEq,) = _seedPar();
        uint256 stRaw1 = (stEq * 75) / 100;
        uint256 mi = kernel.MAX_ITER();
        uint256 badLo = 3 * N;
        uint256 badHi = 4 * N;
        // Bad bracket (both endpoints above the root) => sync reverts, rate stays uninitialized.
        vm.expectRevert();
        kernel.sync(stRaw1, badLo, badHi, TOL, mi);
        assertFalse(kernel.rateInitialized(), "no rate cached after failed sync");
        vm.expectRevert(DuskKernel.RateNotInitialized.selector);
        kernel.getRate();
    }

    function test_syncCachesRate() public {
        (uint256 stEq,) = _seedPar();
        uint256 stRaw1 = (stEq * 15) / 100;
        assertFalse(kernel.rateInitialized(), "no rate before sync");
        DuskKernel.SolveResult memory r = kernel.syncDefault(stRaw1);
        assertTrue(kernel.rateInitialized(), "rate cached after sync");
        assertEq(kernel.getRate(), r.seniorRateWAD, "getRate returns cached solved rate");
    }
}
