// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { WeightedMath } from "@balancer-labs/v3-solidity-utils/contracts/math/WeightedMath.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

/**
 * @notice Power-law (Balancer Weighted) Dusk instantiation oracle (NOT part of the baseline suite; exclude with
 *         `--no-match-contract Oracle`). It emits real-library outputs from the REAL WeightedMath valuation and the
 *         REAL RoycoAccountant waterfall for analysis/convergence/phase3-pools/weighted_power_law_check.py, which does
 *         all numeric checks in Python with pass/fail output. The Layer 2 confirmation that 01-power-law-derivation.md
 *         deferred to Prompt B.
 *
 *         The fair point (the senior reserve whose weight-normalized marginal price equals the rate y, on the frozen
 *         invariant curve) is computed from real WeightedMath two independent ways and cross-checked:
 *           route 1 (algebraic spot): solve x on the curve x^w z^(1-w) = k with z set so the weight-normalized ratio
 *                   w*z/((1-w)*x) equals y; the curve is enforced by the real computeInvariantDown.
 *           route 2 (swap-limit marginal price): solve x on the curve so the small-trade limit of the real
 *                   computeOutGivenExactIn equals y; the quote reserve on the curve is the real-invariant inverse.
 *         Neither route reads the closed-form demand: the point is that the real-code fair point matches it.
 *
 *         CSVs (output/):
 *           dusk_weighted_val_<fx>.csv     y, D_alg, bq_alg, V_alg, Vhat over a rate grid (claims 1,2,3,4,5)
 *           dusk_weighted_route2_<fx>.csv  y, D_alg, D_swap, mPriceAtDalg cross-check (claims 1,3)
 *           dusk_weighted_growth.csv       V(y) at increasing y over decades (claim 4: no finite V_max)
 *           dusk_weighted_kappaq.csv       invariant L as the senior balance approaches zero (claim 6: kappa_q = 0)
 *           dusk_weighted_F_<sc>.csv       real F(j) sweeps for the waterfall slope and the entitled cap (claims 4,5,7)
 *           dusk_weighted_E_<sc>.csv       E(x) = F(P_A(x/N)) - x on uncovered/covered checkpoints (claims 5,6,7)
 *           dusk_weighted_bracket.csv      bracket endpoints x_max, entitled cap hi, E at both ends (claims 4,6,7)
 *
 *         Run: forge test --match-contract DuskWeightedOracle
 */
contract DuskWeightedOracleTest is DuskTestBase {
    uint256 internal constant ONE = 1e18;

    // Fair-point bisection brackets. The senior reserve at the fair point sits far inside [1e12, 1e30] wei for every
    // grid rate of every fixture; 1e12 wei keeps the invariant strictly positive (no ZeroInvariant revert).
    uint256 internal constant X_LO = 1e12;
    uint256 internal constant X_HI = 1e30;

    struct Fix {
        string tag;
        uint256 w; // senior normalized weight, WAD
        uint256 bS; // senior balance at the fixture, WAD
        uint256 bQ; // quote balance at the fixture, WAD
        uint256 n; // senior share supply N, WAD
        uint256 yLo; // grid low rate, WAD (chosen below y_clamp: cap binding)
        uint256 yHi; // grid high rate, WAD
        uint256 pts;
    }

    function _fixtures() internal pure returns (Fix[3] memory fx) {
        // F1: constant product (w = 0.5), near par (spot 1.0), phi = bS/N = 0.990 so y_clamp ~ 0.98 < 1.
        fx[0] = Fix("F1", 0.5e18, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        // F2: asymmetric senior-heavy weight (w = 0.8); at par z/x = (1-w)/w = 0.25, phi = 0.990, y_clamp ~ 0.95.
        fx[1] = Fix("F2", 0.8e18, 1000e18, 250e18, 1010e18, 0.3e18, 2.5e18, 44);
        // F2m: the mirror (w = 0.2); at par z/x = 4, phi = 0.980, y_clamp ~ 0.98.
        fx[2] = Fix("F2m", 0.2e18, 250e18, 1000e18, 255e18, 0.3e18, 2.5e18, 44);
    }

    // ------------------------------------------------------------------ real WeightedMath helpers

    /// @dev Two-token weighted invariant L = x^w z^(1-w) from the REAL WeightedMath.computeInvariantDown. The two
    ///      scratch arrays are freed by restoring the free-memory pointer: the bisections call this millions of times
    ///      and the arrays never escape, so without the reset memory grows monotonically and the EVM hits MemoryOOG.
    function _inv(uint256 w, uint256 x, uint256 z) internal pure returns (uint256 r) {
        uint256 fmp;
        assembly ("memory-safe") {
            fmp := mload(0x40)
        }
        uint256[] memory weights = new uint256[](2);
        uint256[] memory balances = new uint256[](2);
        weights[0] = w;
        weights[1] = ONE - w;
        balances[0] = x;
        balances[1] = z;
        r = WeightedMath.computeInvariantDown(weights, balances);
        assembly ("memory-safe") {
            mstore(0x40, fmp)
        }
    }

    /// @dev The quote balance that puts the weight-normalized spot price w*z/((1-w)*x) at exactly y: z = ((1-w)/w) y x.
    function _spotZ(uint256 w, uint256 y, uint256 x) internal pure returns (uint256) {
        uint256 ratio = Math.mulDiv(ONE - w, ONE, w); // (1-w)/w, WAD
        return Math.mulDiv(ratio, Math.mulDiv(y, x, ONE), ONE);
    }

    /// @dev Route 1 fair point: largest senior reserve x with invariant(x, z=((1-w)/w) y x) <= k. Monotone in x.
    function _dAlg(uint256 w, uint256 k, uint256 y) internal pure returns (uint256 x, uint256 z) {
        uint256 lo = X_LO;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_inv(w, mid, _spotZ(w, y, mid)) <= k) lo = mid;
            else hi = mid;
        }
        x = lo;
        z = _spotZ(w, y, lo);
    }

    /// @dev The quote reserve on the frozen curve at senior reserve x: largest z with invariant(x, z) <= k.
    function _zOnCurve(uint256 w, uint256 k, uint256 x) internal pure returns (uint256) {
        uint256 lo = X_LO;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_inv(w, x, mid) <= k) lo = mid;
            else hi = mid;
        }
        return lo;
    }

    /// @dev The small-trade limit of the REAL computeOutGivenExactIn: quote out per unit senior in, scaled to WAD.
    ///      eps = x/1e6 is far under the 30% MaxInRatio and large enough to retain many significant wei.
    function _mPrice(uint256 w, uint256 x, uint256 z) internal pure returns (uint256) {
        uint256 eps = x / 1e6;
        if (eps == 0) eps = 1;
        uint256 outQ = WeightedMath.computeOutGivenExactIn(x, w, z, ONE - w, eps);
        return Math.mulDiv(outQ, ONE, eps);
    }

    /// @dev Route 2 fair point: largest senior reserve x whose swap-limit marginal price >= y (price falls as x rises).
    function _dSwap(uint256 w, uint256 k, uint256 y) internal pure returns (uint256) {
        uint256 lo = X_LO;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_mPrice(w, mid, _zOnCurve(w, k, mid)) >= y) lo = mid;
            else hi = mid;
        }
        return lo;
    }

    // ------------------------------------------------------------------ (1) valuation sweeps + clamp integral

    /// @notice For each fixture, sweep the rate grid and emit the real-code fair point D(y), b_q(y), V(y), and the
    ///         clamp integral Vhat(y) = trapezoid of min(D, N) from 0. Vhat starts at N*yLo (exact, since min(D,N)=N
    ///         on [0, yLo] when D(yLo) >= N, which the checker re-confirms from D_alg).
    function test_emitWeightedValuation() public {
        vm.pauseGasMetering();
        Fix[3] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 k = _inv(fx.w, fx.bS, fx.bQ);
            string memory out = string.concat("output/dusk_weighted_val_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# w=", vm.toString(fx.w), ",k=", vm.toString(k), ",bS=", vm.toString(fx.bS), ",bQ=",
                    vm.toString(fx.bQ), ",N=", vm.toString(fx.n), "\n"
                )
            );
            vm.writeLine(out, "y,D_alg,bq_alg,V_alg,Vhat");

            uint256 prevY;
            uint256 prevMinDN;
            uint256 vhat;
            for (uint256 i = 0; i <= fx.pts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / fx.pts;
                (uint256 d, uint256 z) = _dAlg(fx.w, k, y);
                uint256 v = Math.mulDiv(y, d, ONE) + z; // V = y*D + b_q
                uint256 minDN = d < fx.n ? d : fx.n;
                if (i == 0) {
                    // Exact head segment [0, yLo]: min(D,N) = N throughout (D(yLo) >= N), so the integral is N*yLo.
                    vhat = Math.mulDiv(fx.n, y, ONE);
                } else {
                    // Trapezoid of min(D,N) over [prevY, y].
                    uint256 avg = (prevMinDN + minDN) / 2;
                    vhat += Math.mulDiv(avg, y - prevY, ONE);
                }
                prevY = y;
                prevMinDN = minDN;
                vm.writeLine(
                    out,
                    string.concat(
                        vm.toString(y), ",", vm.toString(d), ",", vm.toString(z), ",", vm.toString(v), ",",
                        vm.toString(vhat)
                    )
                );
            }
        }
    }

    // ------------------------------------------------------------------ (2) route-2 cross-check (swap-limit price)

    /// @notice On a coarse sub-grid, emit the route-1 demand, the route-2 (swap-limit) demand, and the swap-limit
    ///         marginal price evaluated at the route-1 fair point. The checker confirms the two routes agree and that
    ///         the real swap marginal price equals y there.
    function test_emitWeightedRoute2() public {
        vm.pauseGasMetering();
        Fix[3] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 k = _inv(fx.w, fx.bS, fx.bQ);
            string memory out = string.concat("output/dusk_weighted_route2_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# w=", vm.toString(fx.w), ",k=", vm.toString(k), ",N=", vm.toString(fx.n), "\n"));
            vm.writeLine(out, "y,D_alg,D_swap,mPriceAtDalg");

            uint256 cpts = 9;
            for (uint256 i = 0; i <= cpts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / cpts;
                (uint256 dAlg, uint256 zAlg) = _dAlg(fx.w, k, y);
                uint256 dSwap = _dSwap(fx.w, k, y);
                uint256 mp = _mPrice(fx.w, dAlg, zAlg);
                vm.writeLine(
                    out,
                    string.concat(vm.toString(y), ",", vm.toString(dAlg), ",", vm.toString(dSwap), ",", vm.toString(mp))
                );
            }
        }
    }

    // ------------------------------------------------------------------ (3) growth: V keeps rising, no finite corner

    /// @notice V(y) at geometrically increasing y for F1 and F2: the all-quote corner sits at y -> infinity with V
    ///         unbounded, in contrast to the E-CLP's finite V_max. b_q grows without bound while D shrinks to zero.
    function test_emitWeightedGrowth() public {
        vm.pauseGasMetering();
        string memory out = "output/dusk_weighted_growth.csv";
        vm.writeFile(out, "fx,y,D_alg,bq_alg,V_alg\n");
        Fix[3] memory fxs = _fixtures();
        // Decade-spaced rates from par up to 1e6: V = (k/kappa) y^w must keep climbing.
        uint256[7] memory ys = [uint256(1e18), 10e18, 100e18, 1000e18, 10_000e18, 100_000e18, 1_000_000e18];
        for (uint256 fi = 0; fi < 2; fi++) {
            Fix memory fx = fxs[fi];
            uint256 k = _inv(fx.w, fx.bS, fx.bQ);
            for (uint256 i = 0; i < ys.length; i++) {
                (uint256 d, uint256 z) = _dAlg(fx.w, k, ys[i]);
                uint256 v = Math.mulDiv(ys[i], d, ONE) + z;
                vm.writeLine(
                    out,
                    string.concat(fx.tag, ",", vm.toString(ys[i]), ",", vm.toString(d), ",", vm.toString(z), ",", vm.toString(v))
                );
            }
        }
    }

    // ------------------------------------------------------------------ (4) kappa_q = 0: invariant -> 0 as b_s -> 0

    /// @notice The geometric-mean invariant vanishes as the senior balance approaches zero (L(b_q, 0+) -> 0), so the
    ///         all-quote conservative factor kappa_q = 0 and the quote-leg floor degenerates to F(0). The real
    ///         computeInvariantDown reverts ZeroInvariant at exactly zero, so the limit is confirmed approaching zero.
    function test_emitWeightedKappaQ() public {
        vm.pauseGasMetering();
        string memory out = "output/dusk_weighted_kappaq.csv";
        vm.writeFile(out, "# w=800000000000000000,bQ=1000000000000000000000\n");
        vm.writeLine(out, "bS,L");
        uint256 w = 0.8e18;
        uint256 bQ = 1000e18;
        // Senior balance from 1e18 down to 1 wei, decade by decade: L = bS^w bQ^(1-w) -> 0.
        uint256 bS = 1e18;
        for (uint256 i = 0; i < 18; i++) {
            uint256 l = _inv(w, bS, bQ);
            vm.writeLine(out, string.concat(vm.toString(bS), ",", vm.toString(l)));
            bS = bS / 10;
        }
        // At exactly zero the invariant is zero and computeInvariantDown reverts ZeroInvariant.
        bool reverted;
        try this.invExternal(w, 0, bQ) returns (uint256) {
            reverted = false;
        } catch {
            reverted = true;
        }
        vm.writeLine(out, string.concat("0,", reverted ? "REVERT_ZeroInvariant" : "NO_REVERT"));
    }

    function invExternal(uint256 w, uint256 x, uint256 z) external pure returns (uint256) {
        return _inv(w, x, z);
    }

    // ================================================================== real RoycoAccountant: F, P_A, E

    uint256 internal constant C_ROUND = 1e4; // entitled-cap rounding margin (Section 1.4.4), a handful of wei

    function _u(NAV_UNIT v) internal pure returns (uint256) {
        return toUint256(v);
    }

    /// @dev The real waterfall F(j) = previewSyncTrancheAccounting(stRaw, j).stEffectiveNAV with the checkpoint fixed.
    function _F(uint256 stRaw, uint256 jtRaw) internal view returns (uint256) {
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
        return _u(s.stEffectiveNAV);
    }

    /// @dev The clamp junior NAV P_A(y) = floor(f * Vhat(y)) at the running clamp integral vhat.
    function _pA(uint256 fWad, uint256 vhat) internal pure returns (uint256) {
        return Math.mulDiv(fWad, vhat, ONE);
    }

    // ------------------------------------------------------------------ (5) F(j) sweeps: entitled cap and F' slope

    /// @dev Sweep the trial junior raw NAV j at the current accountant checkpoint and emit self-describing rows
    ///      (checkpoint + stRaw + j + F). Pool-agnostic: F is pure NAV arithmetic, so it is the same real-code
    ///      waterfall Phase 2 used; the checker reconstructs the entitled cap and the slope F' from these columns.
    function _emitFSweep(string memory out, uint256 scenario, uint256 covered, uint256 stRaw, uint256 jHi, uint256 pts) internal {
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        uint256[6] memory cp = [
            _u(st.lastSTRawNAV), _u(st.lastJTRawNAV), _u(st.lastSTEffectiveNAV),
            _u(st.lastJTEffectiveNAV), _u(st.lastSTImpermanentLoss), _u(st.lastJTImpermanentLoss)
        ];
        for (uint256 i = 0; i <= pts; i++) {
            uint256 j = (jHi * i) / pts;
            uint256 fval = _F(stRaw, j);
            vm.writeLine(
                out,
                string.concat(
                    string.concat(vm.toString(scenario), ",", vm.toString(covered), ",", vm.toString(cp[0]), ",", vm.toString(cp[1]), ","),
                    string.concat(vm.toString(cp[2]), ",", vm.toString(cp[3]), ",", vm.toString(cp[4]), ",", vm.toString(cp[5]), ","),
                    string.concat(vm.toString(stRaw), ",", vm.toString(j), ",", vm.toString(fval))
                )
            );
        }
    }

    /// @notice Real F(j) over a wide j sweep on uncovered (clean loss, clean gain, booked senior IL) and covered
    ///         (coverage-produced, bonus-produced) checkpoints. The entitled cap is rate-independent and tight on the
    ///         uncovered rows; F grows without bound on the covered rows. Mirrors the Phase 2 oracle scenarios.
    function test_emitWeightedFsweeps() public {
        string memory out = "output/dusk_weighted_fsweep.csv";
        vm.writeFile(out, "scenario,covered,last_stRaw,last_jtRaw,last_stEff,last_jtEff,last_stIL,last_jtIL,stRaw,jtRaw,stEff\n");
        uint256 stEq = 2500e18;
        uint256 jtEq = 2000e18;
        uint256 jWide = jtEq * 80;
        uint256 pts = 200;

        // (1) UNCOVERED clean deep loss: cap = lastSTEff = 2500 (deltaSTRaw < 0, no IL).
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        _emitFSweep(out, 1, 0, (stEq * 30) / 100, jWide, pts);

        // (2) UNCOVERED clean senior gain: cap = lastSTEff + deltaSTRaw = 3250.
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        _emitFSweep(out, 2, 0, (stEq * 130) / 100, jWide, pts);

        // (3) UNCOVERED with booked senior IL: drain the junior buffer, then impose an uncovered senior loss so stIL
        //     is booked with lastSTEff == lastSTRaw. Junior gains repay the IL, so the cap MUST add lastSTImpermanentLoss.
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stEq), toNAVUnits(uint256(0)));
        accountant.preOpSyncTrancheAccounting(toNAVUnits((stEq * 80) / 100), toNAVUnits(uint256(0)));
        IRoycoAccountant.RoycoAccountantState memory s3 = accountant.getState();
        assertGt(_u(s3.lastSTImpermanentLoss), 0, "scenario 3 did not book senior IL");
        assertEq(_u(s3.lastSTEffectiveNAV), _u(s3.lastSTRawNAV), "scenario 3 checkpoint should be uncovered");
        _emitFSweep(out, 3, 0, (stEq * 80) / 100, jWide, pts);

        // (4) COVERED via junior coverage: lastSTEff > lastSTRaw, so F(j) grows with j (kappa pass-through).
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        accountant.preOpSyncTrancheAccounting(toNAVUnits((stEq * 80) / 100), toNAVUnits(jtEq));
        _emitFSweep(out, 4, 1, (stEq * 80) / 100, jWide, pts);

        // (5) COVERED via self-liquidation bonus on an ST_REDEEM (Part B): the bonus lifts lastSTEff above lastSTRaw.
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        accountant.postOpSyncTrancheAccounting(
            Operation.ST_REDEEM, toNAVUnits((stEq * 80) / 100), toNAVUnits(jtEq), toNAVUnits(uint256(400e18))
        );
        IRoycoAccountant.RoycoAccountantState memory s5 = accountant.getState();
        assertGt(_u(s5.lastSTEffectiveNAV), _u(s5.lastSTRawNAV), "bonus did not prop the senior effective NAV");
        assertEq(
            _u(s5.lastSTRawNAV) + _u(s5.lastJTRawNAV), _u(s5.lastSTEffectiveNAV) + _u(s5.lastJTEffectiveNAV),
            "post-bonus checkpoint violates NAV conservation"
        );
        _emitFSweep(out, 5, 1, (stEq * 80) / 100, jWide, pts);
    }

    // ------------------------------------------------------------------ (6) E(x) sweeps: weighted clamp vs real F

    /// @dev Sweep the trial senior NAV x over [0, xMax]; at each x form the rate y = x/N, the real-code demand D(y),
    ///      the running clamp integral Vhat(y) = trapezoid of min(D,N) from 0, the clamp junior NAV P_A = floor(f Vhat),
    ///      the real waterfall F(stRaw, P_A), and the fixed-point error E(x) = F - x. Emits the raw columns; the checker
    ///      derives the gain g = (f/N) min(D,N) F', the straddle, and the root.
    function _emitESweep(string memory out, Fix memory fx, uint256 k, uint256 fWad, uint256 stRaw, uint256 xMax, uint256 pts) internal {
        uint256 prevY;
        uint256 prevMinDN = fx.n; // min(D,N) at y -> 0+ is N (D(0+) = +infinity)
        uint256 vhat;
        for (uint256 i = 0; i <= pts; i++) {
            uint256 x = (xMax * i) / pts;
            uint256 y = Math.mulDiv(x, ONE, fx.n);
            uint256 d;
            uint256 minDN;
            if (i == 0) {
                minDN = fx.n; // x = 0: Vhat = 0; D not evaluated (the head segment carries min(D,N) = N)
                d = 0;
            } else {
                (d,) = _dAlg(fx.w, k, y);
                minDN = d < fx.n ? d : fx.n;
                vhat += Math.mulDiv((prevMinDN + minDN) / 2, y - prevY, ONE);
            }
            prevY = y;
            prevMinDN = minDN;
            uint256 pA = _pA(fWad, vhat);
            uint256 fval = _F(stRaw, pA);
            int256 e = int256(fval) - int256(x);
            vm.writeLine(
                out,
                string.concat(
                    string.concat(vm.toString(x), ",", vm.toString(y), ",", vm.toString(d), ",", vm.toString(vhat), ","),
                    string.concat(vm.toString(pA), ",", vm.toString(fval), ",", vm.toString(e))
                )
            );
        }
    }

    /// @dev Compute the entitled-value cap hi = lastSTEff + lastSTImpermanentLoss + max(0, deltaSTRaw) + C_round and
    ///      the clamp valuation endpoint xMax = stRaw/(1-f) + 1 (f < 1); write a bracket row with E at both ends.
    function _emitBracketRow(string memory out, string memory label, uint256 fWad, uint256 stRaw, Fix memory fx, uint256 k) internal {
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        uint256 lastSTEff = _u(st.lastSTEffectiveNAV);
        uint256 lastSTRaw = _u(st.lastSTRawNAV);
        uint256 lastSTIL = _u(st.lastSTImpermanentLoss);
        uint256 dPos = stRaw > lastSTRaw ? stRaw - lastSTRaw : 0;
        uint256 hi = lastSTEff + lastSTIL + dPos + C_ROUND;
        // E(hi): F(P_A(hi/N)) - hi, with P_A from the clamp integral evaluated to hi/N.
        uint256 eHi = _eAt(fx, k, fWad, stRaw, hi);
        // xMax = stRaw/(1-f) + 1, finite only for f < 1.
        uint256 xMax;
        int256 eXmax;
        uint256 covered = lastSTEff > lastSTRaw ? 1 : 0;
        if (fWad < ONE) {
            xMax = Math.mulDiv(stRaw, ONE, ONE - fWad) + 1;
            eXmax = int256(_eAt(fx, k, fWad, stRaw, xMax)) - int256(xMax);
        }
        int256 e0 = int256(_F(stRaw, 0));
        vm.writeLine(
            out,
            string.concat(
                string.concat(label, ",", vm.toString(covered), ",", vm.toString(fWad), ",", vm.toString(stRaw), ","),
                string.concat(vm.toString(lastSTEff), ",", vm.toString(hi), ",", vm.toString(int256(eHi) - int256(hi)), ","),
                string.concat(vm.toString(xMax), ",", vm.toString(eXmax), ",", vm.toString(e0))
            )
        );
    }

    /// @dev F(P_A(targetX/N)) at the clamp integral evaluated from 0 to targetX/N, for an off-grid endpoint.
    function _eAt(Fix memory fx, uint256 k, uint256 fWad, uint256 stRaw, uint256 targetX) internal view returns (uint256) {
        uint256 sub = 400;
        uint256 prevY;
        uint256 prevMinDN = fx.n;
        uint256 vhat;
        for (uint256 i = 1; i <= sub; i++) {
            uint256 y = Math.mulDiv(Math.mulDiv(targetX, i, sub), ONE, fx.n);
            (uint256 d,) = _dAlg(fx.w, k, y);
            uint256 minDN = d < fx.n ? d : fx.n;
            vhat += Math.mulDiv((prevMinDN + minDN) / 2, y - prevY, ONE);
            prevY = y;
            prevMinDN = minDN;
        }
        return _F(stRaw, _pA(fWad, vhat));
    }

    /// @notice Uncovered deep-loss checkpoint on F1: a clean par checkpoint with the senior raw NAV dropped 50%. The
    ///         clamp junior NAV P_A composes with the real waterfall; E(x) is non-increasing and straddles a root, the
    ///         clamp endpoint xMax brackets for f = 0.6, and the entitled cap carries the bracket at f = 1.
    function test_emitWeightedEuncovered() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[0]; // F1
        uint256 k = _inv(fx.w, fx.bS, fx.bQ);
        uint256 stEqPar = fx.n; // senior NAV at par y = 1 is x = N

        string memory be = "output/dusk_weighted_bracket.csv";
        vm.writeFile(be, "label,covered,f,stRaw,lastSTEff,hi,Ehi,xMax,ExMax,E0\n");

        // f = 0.6: clamp endpoint xMax = stRaw/(0.4) + 1 is finite.
        _deployAccountantNoFee();
        uint256 f06 = 0.6e18;
        _seedCheckpoint(stEqPar, Math.mulDiv(f06, _vhatAt(fx, k, ONE), ONE));
        uint256 stRaw06 = stEqPar / 2;
        string memory e06 = "output/dusk_weighted_E_unc_f06.csv";
        vm.writeFile(e06, string.concat("# w=", vm.toString(fx.w), ",k=", vm.toString(k), ",N=", vm.toString(fx.n), ",f=", vm.toString(f06), ",stRaw=", vm.toString(stRaw06), ",covered=0\n"));
        vm.writeLine(e06, "x,y,D,Vhat,pA,F,E");
        _emitESweep(e06, fx, k, f06, stRaw06, Math.mulDiv(stRaw06, ONE, ONE - f06) + 1, 200);
        _emitBracketRow(be, "unc_f06", f06, stRaw06, fx, k);

        // f = 1: clamp endpoint lapses; the entitled cap (= lastSTEff) carries the uncovered bracket.
        _deployAccountantNoFee();
        _seedCheckpoint(stEqPar, _vhatAt(fx, k, ONE));
        uint256 stRaw1 = stEqPar / 2;
        string memory e1 = "output/dusk_weighted_E_unc_f1.csv";
        vm.writeFile(e1, string.concat("# w=", vm.toString(fx.w), ",k=", vm.toString(k), ",N=", vm.toString(fx.n), ",f=1000000000000000000,stRaw=", vm.toString(stRaw1), ",covered=0\n"));
        vm.writeLine(e1, "x,y,D,Vhat,pA,F,E");
        _emitESweep(e1, fx, k, ONE, stRaw1, (stEqPar * 12) / 10, 200);
        _emitBracketRow(be, "unc_f1", ONE, stRaw1, fx, k);
    }

    /// @notice Covered checkpoint (F3): a clean par checkpoint, then the junior covers a 20% senior loss via preOp, so
    ///         lastSTEff > lastSTRaw. With f = 0.6 the clamp endpoint xMax brackets the covered root, which sits at a
    ///         moderate rate (a covered senior is near par). The f = 1 covered corner has no finite a-priori endpoint.
    function test_emitWeightedEcovered() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[0]; // F1
        uint256 k = _inv(fx.w, fx.bS, fx.bQ);
        uint256 stEqPar = fx.n;
        uint256 f06 = 0.6e18;

        _deployAccountantNoFee();
        uint256 jtPar = Math.mulDiv(f06, _vhatAt(fx, k, ONE), ONE);
        _seedCheckpoint(stEqPar, jtPar);
        uint256 stRawLow = (stEqPar * 80) / 100; // senior -20%, covered by the junior buffer -> propped checkpoint
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stRawLow), toNAVUnits(jtPar));
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        assertGt(_u(st.lastSTEffectiveNAV), _u(st.lastSTRawNAV), "F3 checkpoint should be covered (propped)");

        string memory ec = "output/dusk_weighted_E_cov_f06.csv";
        vm.writeFile(ec, string.concat("# w=", vm.toString(fx.w), ",k=", vm.toString(k), ",N=", vm.toString(fx.n), ",f=", vm.toString(f06), ",stRaw=", vm.toString(stRawLow), ",covered=1\n"));
        vm.writeLine(ec, "x,y,D,Vhat,pA,F,E");
        _emitESweep(ec, fx, k, f06, stRawLow, Math.mulDiv(stRawLow, ONE, ONE - f06) + 1, 200);

        // Own bracket file: the uncovered and covered E-tests run in either order, so each owns its bracket CSV
        // rather than sharing one file a later writeFile would truncate.
        string memory be = "output/dusk_weighted_bracket_cov.csv";
        vm.writeFile(be, "label,covered,f,stRaw,lastSTEff,hi,Ehi,xMax,ExMax,E0\n");
        _emitBracketRow(be, "cov_f06", f06, stRawLow, fx, k);
    }

    /// @dev Vhat(y) for a single rate via the trapezoid integral from 0 (used for seed/endpoint NAVs).
    function _vhatAt(Fix memory fx, uint256 k, uint256 yTarget) internal pure returns (uint256) {
        uint256 sub = 400;
        uint256 prevY;
        uint256 prevMinDN = fx.n;
        uint256 vhat;
        for (uint256 i = 1; i <= sub; i++) {
            uint256 y = Math.mulDiv(yTarget, i, sub);
            (uint256 d,) = _dAlg(fx.w, k, y);
            uint256 minDN = d < fx.n ? d : fx.n;
            vhat += Math.mulDiv((prevMinDN + minDN) / 2, y - prevY, ONE);
            prevY = y;
            prevMinDN = minDN;
        }
        return vhat;
    }
}
