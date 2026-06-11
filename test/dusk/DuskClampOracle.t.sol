// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";
import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Demand-cap (clamp) property oracle (NOT part of the baseline suite; exclude with `--no-match-contract
 *         Oracle`). It emits real-library outputs for analysis/convergence/scratch/clamp_check.py, which does all
 *         numeric checks in Python with pass/fail output:
 *
 *           (1) sweep CSVs (wide eq / wide q2 / tight): y, V(y), Vhat(y), D(y) over [0.02, ~3.5], for the gain bound
 *               (f/N)*min(D,N) <= f, Vhat non-decreasing, Vhat <= V, cap active on the wide low-rate corner and
 *               inactive on the tight pool, and the pointwise form `V - y*(D-N)^+` exceeding the N-Lipschitz bound;
 *           (2) an E(x) CSV on the wide par checkpoint: the integral-form residual vs the pointwise-form residual
 *               against the REAL waterfall, for the monotonicity comparison (paper Section 5.5);
 *           (3) a bracket CSV: Vmax (all-quote corner of the curve at the cached rate), the paper's
 *               xmax = stRaw + floor(f*Vmax) + 1, E(0), E(xmax), and Vhat/V at xmax/N;
 *           (4) a plateau CSV at N = 1 share (rate = x exactly, no quantization): the contiguous E == 0 block at
 *               f = 1 with jtEff at every block integer (paper's uniqueness Remark);
 *           (5) a covered-checkpoint CSV: F(j) growth in j on a propped checkpoint (the Phase 2 caveat 1b mechanism)
 *               plus the composed E(x) on that checkpoint under the capped valuation.
 *
 *         Run: forge test --match-contract DuskClampOracle -vv
 */
contract DuskClampOracleTest is DuskTestBase {
    struct Fix {
        string out;
        uint256 bQ;
        uint256 bS;
        uint256 n;
        uint256 yLo;
        uint256 yHi;
        uint256 pts;
    }

    function _u(NAV_UNIT v) internal pure returns (uint256) {
        return toUint256(v);
    }

    // ------------------------------------------------------------------ (1) valuation sweeps: y, V, Vhat, D

    function _sweep(Fix memory fx, IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) internal {
        // Diagnostic only: the per-call y_clamp bisection makes a dense sweep exceed the default test gas limit.
        vm.pauseGasMetering();
        vm.writeFile(
            fx.out,
            string.concat(
                "# b_q=", vm.toString(fx.bQ), ",b_s=", vm.toString(fx.bS), ",N=", vm.toString(fx.n),
                ",alpha=", vm.toString(uint256(int256(p.alpha))), ",beta=", vm.toString(uint256(int256(p.beta))), "\n"
            )
        );
        vm.writeLine(fx.out, "y,V,Vhat,D");
        for (uint256 i = 0; i <= fx.pts; i++) {
            uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / fx.pts;
            (uint256 v,) = DuskEclpValuation.poolTvlAtRate(fx.bQ, WAD, fx.bS, y, p, d);
            (uint256 vhat,) = DuskEclpValuation.clampedPoolTvlAtRate(fx.bQ, WAD, fx.bS, y, fx.n, p, d);
            uint256 dem = DuskEclpValuation.seniorDemandAtRate(fx.bQ, WAD, fx.bS, y, p, d);
            vm.writeLine(fx.out, string.concat(vm.toString(y), ",", vm.toString(v), ",", vm.toString(vhat), ",", vm.toString(dem)));
        }
    }

    /// @notice WIDE pool, balanced-value legs (the characterization's eq composition): the known low-rate corner.
    function test_emitClampSweep_wide() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        _sweep(Fix("output/dusk_clamp_sweep_wide.csv", 1000e18, 990e18, 1000e18, 2e16, 35e17, 348), p, d);
    }

    /// @notice WIDE pool, quote-heavy (q2): the composition with the largest rate-scaling demand excess (~1.12 N).
    function test_emitClampSweep_wideq2() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        _sweep(Fix("output/dusk_clamp_sweep_wideq2.csv", 1980e18, 990e18, 1000e18, 2e16, 35e17, 348), p, d);
    }

    /// @notice TIGHT near-par pool: D < N at every rate, so the cap must be inactive (Vhat == V) everywhere.
    function test_emitClampSweep_tight() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams();
        _sweep(Fix("output/dusk_clamp_sweep_tight.csv", 1000e18, 1000e18, 1010e18, 2e16, 3e18, 298), p, d);
    }

    // ------------------------------------------------------------------ (2) E(x) under integral vs pointwise form

    uint256 internal constant B_Q_E = 1000e18;
    uint256 internal constant B_S_E = 990e18;
    uint256 internal constant N_E = 1000e18;

    /// @dev The pointwise-capped junior NAV `floor(f * (V - y*(D-N)^+))`: the Section 5.5 trap, built here ONLY to
    ///      demonstrate its failure. f = 1 (junior owns all BPT).
    function _jtRawPointwise(uint256 y, IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) internal pure returns (uint256) {
        (uint256 v,) = DuskEclpValuation.poolTvlAtRate(B_Q_E, WAD, B_S_E, y, p, d);
        uint256 dem = DuskEclpValuation.seniorDemandAtRate(B_Q_E, WAD, B_S_E, y, p, d);
        uint256 excess = dem > N_E ? dem - N_E : 0;
        uint256 phantomPoint = Math.mulDiv(y, excess, WAD, Math.Rounding.Floor);
        return v > phantomPoint ? v - phantomPoint : 0;
    }

    /// @notice Integral-form vs pointwise-form residuals against the REAL waterfall, on a deep-loss checkpoint:
    ///         stRaw is half the seeded stEq, so the junior is exhausted (F slope 1) wherever jtRaw < stEq - stRaw,
    ///         which covers the cap-binding region. There the integral form has gain exactly f = 1 (E flat) while the
    ///         pointwise form's gain exceeds 1 (E rises): the Section 5.5 trap at the residual level. On a no-loss
    ///         checkpoint F has slope 0 and the two forms are indistinguishable through F.
    function test_emitClampE_wide() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q_E, WAD, B_S_E, 1e18, 1e18, N_E), p, d);

        uint256 stEq = 3 * N_E;
        uint256 jtSeed = kernel.previewJuniorRawNav(3e18);
        _seedCheckpoint(stEq, jtSeed);
        uint256 stRaw = stEq / 2; // -50% senior loss: junior exhausted while jtRaw < 1500 NAV units (y < ~0.5)

        string memory out = "output/dusk_clamp_e_wide.csv";
        vm.writeFile(out, string.concat("# stRaw=", vm.toString(stRaw), ",N=", vm.toString(N_E), ",f=1\n"));
        vm.writeLine(out, "x,jtInt,jtPw,eInt,ePw");

        // Coarse grid (step 10e18) over [0, 3.3 N]: covers the exhausted cap-binding region and the root.
        for (uint256 i = 0; i <= 330; i++) {
            uint256 x = i * 10e18;
            uint256 rate = Math.mulDiv(x, WAD, N_E, Math.Rounding.Floor);
            uint256 jtInt = kernel.previewJuniorRawNav(rate);
            uint256 jtPw = _jtRawPointwise(rate, p, d);
            int256 eInt = int256(kernel.waterfallStEff(stRaw, jtInt)) - int256(x);
            int256 ePw = int256(kernel.waterfallStEff(stRaw, jtPw)) - int256(x);
            vm.writeLine(
                out,
                string.concat(
                    vm.toString(x), ",", vm.toString(jtInt), ",", vm.toString(jtPw), ",", vm.toString(eInt), ",", vm.toString(ePw)
                )
            );
        }
    }

    // ------------------------------------------------------------------ (3) the paper bracket: Vmax, xmax, E at ends

    /// @dev Vmax: the all-quote corner value of the rate-scaling curve at the cached rate (senior shares all sold).
    ///      Read through the production corner branch of computeEclpTvl: an external senior price above the band top
    ///      (price ratio below alpha) puts the fair point at the all-token0 (all-quote) corner.
    function _vmaxAllQuoteCorner(
        uint256 bQ,
        uint256 bS,
        uint256 y0,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
        pure
        returns (uint256)
    {
        uint256[] memory live = DuskEclpValuation.liveBalances(bQ, WAD, bS, y0);
        uint256 inv = DuskEclpValuation.invariantRoundDown(live, p, d);
        int256[] memory prices = new int256[](2);
        prices[0] = int256(WAD);
        prices[1] = int256(Math.mulDiv(WAD, WAD, uint256(p.alpha), Math.Rounding.Ceil) * 2); // px/py < alpha
        return DuskEclpValuation.computeEclpTvl(p, d, inv, prices);
    }

    function _emitBracketRow(
        string memory out,
        string memory label,
        DuskKernel kernel,
        uint256 stRaw,
        uint256 bQ,
        uint256 bS,
        uint256 n,
        uint256 jBpt,
        uint256 bptSupply,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
    {
        uint256 vmax = _vmaxAllQuoteCorner(bQ, bS, WAD, p, d);
        uint256 xmax = stRaw + Math.mulDiv(vmax, jBpt, bptSupply, Math.Rounding.Floor) + 1;
        uint256 yAtXmax = Math.mulDiv(xmax, WAD, n, Math.Rounding.Floor);
        (uint256 vAtXmax,) = DuskEclpValuation.poolTvlAtRate(bQ, WAD, bS, yAtXmax, p, d);
        (uint256 vhatAtXmax,) = DuskEclpValuation.clampedPoolTvlAtRate(bQ, WAD, bS, yAtXmax, n, p, d);
        int256 e0 = kernel.residualAt(stRaw, 0);
        int256 eXmax = kernel.residualAt(stRaw, xmax);
        vm.writeLine(
            out,
            string.concat(
                string.concat(label, ",", vm.toString(stRaw), ",", vm.toString(vmax), ",", vm.toString(xmax), ","),
                string.concat(vm.toString(e0), ",", vm.toString(eXmax), ",", vm.toString(vAtXmax), ",", vm.toString(vhatAtXmax))
            )
        );
    }

    /// @notice The conservation-bracket endpoints under the capped valuation, on both fixtures, f = 1 and f = 0.6.
    function test_emitClampBracket() public {
        string memory out = "output/dusk_clamp_bracket.csv";
        vm.writeFile(out, "fixture,stRaw,Vmax,xmax,E0,Exmax,VatXmax,VhatAtXmax\n");

        (IGyroECLPPool.EclpParams memory pw, IGyroECLPPool.DerivedEclpParams memory dw) = wideParams();
        (IGyroECLPPool.EclpParams memory pt, IGyroECLPPool.DerivedEclpParams memory dt) = tightParams();

        _deployAccountantNoFee();
        DuskKernel kw1 = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 990e18, 1e18, 1e18, 1000e18), pw, dw);
        _seedCheckpoint(1000e18, kw1.previewJuniorRawNav(WAD));
        _emitBracketRow(out, "wide_f1", kw1, 1000e18, 1000e18, 990e18, 1000e18, 1e18, 1e18, pw, dw);

        _deployAccountantNoFee();
        DuskKernel kw2 = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 990e18, 6e17, 1e18, 1000e18), pw, dw);
        _seedCheckpoint(1000e18, kw2.previewJuniorRawNav(WAD));
        _emitBracketRow(out, "wide_f06", kw2, 1000e18, 1000e18, 990e18, 1000e18, 6e17, 1e18, pw, dw);

        _deployAccountantNoFee();
        DuskKernel kt1 = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 1000e18, 1e18, 1e18, 1010e18), pt, dt);
        _seedCheckpoint(1010e18, kt1.previewJuniorRawNav(WAD));
        _emitBracketRow(out, "tight_f1", kt1, 1010e18, 1000e18, 1000e18, 1010e18, 1e18, 1e18, pt, dt);

        _deployAccountantNoFee();
        DuskKernel kt2 = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 1000e18, 6e17, 1e18, 1010e18), pt, dt);
        _seedCheckpoint(1010e18, kt2.previewJuniorRawNav(WAD));
        _emitBracketRow(out, "tight_f06", kt2, 1010e18, 1000e18, 1000e18, 1010e18, 6e17, 1e18, pt, dt);
    }

    // ------------------------------------------------------------------ (4) the f = 1 plateau at N = 1 share

    /// @notice The f = 1 plateau, at the granularity the system publishes (DEFAULT_TOL = 1e9 residual wei). The
    ///         gain-exactly-1 stretch (cap active, junior exhausted) has E = stRaw + floor(f * (V(0) + N*y)) - x =
    ///         stRaw + V(0) > 0, never zero, because the rate-scaling V(0) is the quote leg's value: the paper's
    ///         exact plateau needs V(0) = 0, a frozen-curve property. The reachable near-1-gain block sits on the
    ///         junior-exhausted branch above y_clamp: a TIGHT pool with phi = 0.995 has gain 0.995 * m ~ 0.995
    ///         there, so |E| <= tol over a span about 400x the tolerance, with jtEff exactly 0 (invariant) across
    ///         it. The E-CLP library's invariant error correction moves V by ~1e8 wei between adjacent rates at
    ///         lambda = 4000, so wei-exact unit steps are not observable on real code; tol-granularity is.
    function test_emitClampPlateau() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams();
        // b_q = 1000, b_s = 995, N = 1000 (phi = 0.995), junior owns all BPT (f = 1).
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 995e18, 1e18, 1e18, 1000e18), p, d);

        // The exhausted-branch crossing solves (1 - 0.995 m) x = stRaw + V(0), so x* ~ (stRaw + V(0)) / 0.005:
        // around 200 N. The checkpoint stEq must exceed x* for the junior to be exhausted at the root.
        uint256 stEq = 300_000e18;
        uint256 jtSeed = kernel.previewJuniorRawNav(WAD);
        _seedCheckpoint(stEq, jtSeed);
        uint256 stRaw = 1e18;

        // Bisect the E >= 0 boundary over [0, 400000e18].
        uint256 lo = 0;
        uint256 hi = 400_000e18;
        require(kernel.residualAt(stRaw, lo) >= 0 && kernel.residualAt(stRaw, hi) < 0, "edge bracket");
        while (hi - lo > 1e9) {
            uint256 mid = lo + (hi - lo) / 2;
            if (kernel.residualAt(stRaw, mid) >= 0) lo = mid;
            else hi = mid;
        }
        uint256 x0 = lo;

        string memory out = "output/dusk_clamp_plateau.csv";
        vm.writeFile(
            out,
            string.concat(
                "# stRaw=", vm.toString(stRaw), ",N=1000000000000000000000,f=1,tol=1000000000,crossing=", vm.toString(x0), "\n"
            )
        );
        vm.writeLine(out, "x,E,jtRaw,stEff,jtEff");

        // 41 points across [x0 - 8e11, x0 + 8e11]: the |E| <= tol block spans ~4e11 around the crossing.
        for (uint256 k = 0; k <= 40; k++) {
            uint256 x = x0 - 8e11 + k * 4e10;
            uint256 rate = Math.mulDiv(x, WAD, 1000e18, Math.Rounding.Floor);
            uint256 jtRaw = kernel.previewJuniorRawNav(rate);
            SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
            int256 e = int256(_u(s.stEffectiveNAV)) - int256(x);
            vm.writeLine(
                out,
                string.concat(
                    vm.toString(x), ",", vm.toString(e), ",", vm.toString(jtRaw), ",", vm.toString(_u(s.stEffectiveNAV)), ",",
                    vm.toString(_u(s.jtEffectiveNAV))
                )
            );
        }
    }

    // ------------------------------------------------------------------ (5) covered checkpoint: F(j) growth + E(x)

    /// @notice Phase 2 caveat 1b under the cap: on a propped checkpoint (lastSTEff > lastSTRaw) the waterfall passes a
    ///         kappa-share of the junior raw delta to the senior, so F(j) grows with j without bound. The cap changes
    ///         the valuation, not F, so the F(j) sweep shows whether the caveat survives; the composed E(x) sweep
    ///         shows what the capped valuation does to the covered bracket.
    function test_emitClampCovered() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 990e18, 1e18, 1e18, 1000e18), p, d);

        uint256 stEq = 1000e18;
        uint256 jtPar = kernel.previewJuniorRawNav(WAD);
        _seedCheckpoint(stEq, jtPar);
        uint256 stRawLow = (stEq * 80) / 100; // senior -20%, covered by the junior buffer -> propped checkpoint
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stRawLow), toNAVUnits(jtPar));

        string memory out = "output/dusk_clamp_covered.csv";
        vm.writeFile(out, string.concat("# stRawLow=", vm.toString(stRawLow), ",jtPar=", vm.toString(jtPar), ",N=1000000000000000000000,f=1\n"));
        vm.writeLine(out, "kind,arg,F,E");

        // (a) Raw F(j) sweep to 12x the par junior NAV: the kappa pass-through, independent of any valuation.
        for (uint256 i = 0; i <= 120; i++) {
            uint256 j = (jtPar * i) / 10;
            uint256 stEff = kernel.waterfallStEff(stRawLow, j);
            vm.writeLine(out, string.concat("F,", vm.toString(j), ",", vm.toString(stEff), ",0"));
        }

        // (b) Composed E(x) on the covered checkpoint with the capped valuation, across [0, 2.2 N].
        for (uint256 i = 0; i <= 110; i++) {
            uint256 x = i * 20e18;
            int256 e = kernel.residualAt(stRawLow, x);
            vm.writeLine(out, string.concat("E,", vm.toString(x), ",0,", vm.toString(e)));
        }

        // (c) The paper-bracket endpoints on the covered checkpoint (f = 1).
        uint256 vmax = _vmaxAllQuoteCorner(1000e18, 990e18, WAD, p, d);
        uint256 xmax = stRawLow + vmax + 1;
        vm.writeLine(out, string.concat("E0,0,0,", vm.toString(kernel.residualAt(stRawLow, 0))));
        vm.writeLine(out, string.concat("Exmax,", vm.toString(xmax), ",0,", vm.toString(kernel.residualAt(stRawLow, xmax))));

        // (d) kappa = 1 probe: the senior claim consumes the ENTIRE junior raw NAV (the worst covered corner the
        //     entitled-value cap cannot handle). f = 0.45 so the junior mark fits inside the senior loss; at f = 1
        //     the junior is worth ~2N > stEq and can never be fully consumed on this geometry.
        _emitKappaOne(out, p, d, vmax);
    }

    function _emitKappaOne(
        string memory out,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d,
        uint256 vmax
    )
        internal
    {
        _deployAccountantNoFee();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(1000e18, WAD, 990e18, 45e16, 1e18, 1000e18), p, d);
        uint256 stEq = 1000e18;
        uint256 jtPar = kernel.previewJuniorRawNav(WAD);
        _seedCheckpoint(stEq, jtPar);
        uint256 stRawK = stEq - jtPar; // loss exactly the junior raw NAV: claim == lastJTRaw, kappa = 1
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stRawK), toNAVUnits(jtPar));

        for (uint256 i = 0; i <= 60; i++) {
            uint256 j = (jtPar * i) / 5;
            vm.writeLine(out, string.concat("FK,", vm.toString(j), ",", vm.toString(kernel.waterfallStEff(stRawK, j)), ",0"));
        }
        uint256 xmaxK = stRawK + Math.mulDiv(vmax, 45e16, 1e18, Math.Rounding.Floor) + 1;
        vm.writeLine(out, string.concat("E0K,0,0,", vm.toString(kernel.residualAt(stRawK, 0))));
        vm.writeLine(out, string.concat("ExmaxK,", vm.toString(xmaxK), ",0,", vm.toString(kernel.residualAt(stRawK, xmaxK))));
    }
}
