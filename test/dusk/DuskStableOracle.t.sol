// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { StableMath } from "@balancer-labs/v3-solidity-utils/contracts/math/StableMath.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

/**
 * @notice Amplified-stable (Balancer Stable / Curve StableSwap) Dusk instantiation oracle (NOT part of the baseline
 *         suite; exclude with `--no-match-contract Oracle`). It emits real-library outputs from the REAL StableMath
 *         valuation and the REAL RoycoAccountant waterfall for
 *         analysis/convergence/phase3-pools/stable_check.py, which does all numeric checks in Python with pass/fail
 *         output. The Layer 2 confirmation that 03-stable-derivation.md deferred to Prompt B.
 *
 *         The fair point (the senior reserve whose marginal price equals the rate y, on the frozen invariant curve) is
 *         computed from real StableMath two independent ways and cross-checked:
 *           route 1 (algebraic spot): solve x on the frozen-L curve so the algebraic spot
 *                   (4*chi*x*z + L^3/x)/(4*chi*x*z + L^3/z) equals y, with chi = ampScaled*n/AMP_PRECISION derived from
 *                   the real amp scaling and z = computeBalance on the frozen curve.
 *           route 2 (swap-limit marginal price): solve x so the small-trade limit of the real computeOutGivenExactIn
 *                   equals y, with the quote reserve on the curve from real computeBalance.
 *         Neither route hardcodes a fair-point reserve: the demand is the real-code fair point. This family has no
 *         closed form, so the central deliverable is D(y) characterized numerically on a rate grid.
 *
 *         CSVs (output/):
 *           dusk_stable_val_<fx>.csv      y, D_alg, bq_alg, V_alg, Vhat, invCheck over a rate grid (N1,N2,N3,N5)
 *           dusk_stable_route2_<fx>.csv   y, D_alg, D_swap, mPriceAtDalg cross-check (N1)
 *           dusk_stable_growth_<fx>.csv   along the frozen curve toward the all-quote corner (N4: no finite V_max)
 *           dusk_stable_corner_<fx>.csv   the 10000:1 reachable corner: y_min, y_max, V (N4 security-informed)
 *           dusk_stable_kappaq_<fx>.csv   invariant L as a balance approaches zero (N6: kappa_q = 0, V(0) = 0)
 *           dusk_stable_phantom_<fx>.csv  V_rs (rate-scaled) vs V_fz (frozen-curve), anchored at y0 (N7)
 *           dusk_stable_fsweep.csv        real F(j) sweeps for the waterfall slope and the entitled cap (N4,N5,N8)
 *           dusk_stable_E_<sc>.csv        E(x) = F(P_A(x/N)) - x on uncovered/covered checkpoints (N5,N8)
 *           dusk_stable_bracket*.csv      bracket endpoints x_max, entitled cap hi, E at both ends (N4,N8)
 *
 *         Run: forge test --match-contract DuskStableOracle
 */
contract DuskStableOracleTest is DuskTestBase {
    uint256 internal constant ONE = 1e18;
    uint256 internal constant AMP_PRECISION = 1e3; // StableMath.AMP_PRECISION
    uint256 internal constant N_TOKENS = 2;

    // Fair-point bisection brackets on the senior reserve x. The fair point sits far inside [1e6, 1e33] wei for every
    // grid rate of every fixture; 1e6 wei keeps the invariant strictly positive (computeInvariant does not revert).
    uint256 internal constant X_LO = 1e6;
    uint256 internal constant X_HI = 1e33;

    struct Fix {
        string tag;
        uint256 ampRaw; // human-readable amplification A in [MIN_AMP, MAX_AMP] = [1, 50000]
        uint256 bS; // senior balance at the fixture, WAD
        uint256 bQ; // quote balance at the fixture, WAD
        uint256 n; // senior share supply N, WAD
        uint256 yLo; // grid low rate, WAD
        uint256 yHi; // grid high rate, WAD
        uint256 pts;
    }

    /// @dev S1..S4 valuation fixtures spanning the deployable A range, each at a frozen A and quote rate q = 1.
    function _fixtures() internal pure returns (Fix[4] memory fx) {
        // S1: A = 1, the deployable minimum near the constant-product endpoint; balanced, phi = bS/N = 0.990.
        fx[0] = Fix("S1", 1, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        // S2: A = 50000, the deployable maximum, strongly concentrated near the peg; balanced, phi = 0.990.
        fx[1] = Fix("S2", 50000, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        // S3: A = 200, a realistic operating amplification; balanced near par, cap inactive at par.
        fx[2] = Fix("S3", 200, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        // S4: A = 100, deep depeg, senior-heavy (spot well below 1), imbalance 5:1 (within 10000:1); cap binds low.
        fx[3] = Fix("S4", 100, 5000e18, 1000e18, 5050e18, 0.1e18, 2.0e18, 44);
    }

    // ------------------------------------------------------------------ real StableMath helpers

    function _ampScaled(uint256 ampRaw) internal pure returns (uint256) {
        return ampRaw * AMP_PRECISION; // the scaled amplificationParameter a deployed StablePool.getAmplificationParameter returns
    }

    /// @dev The continuous-invariant coefficient chi = ampTimesTotal/AMP_PRECISION = ampScaled*n/AMP_PRECISION.
    ///      For ampScaled = ampRaw*AMP_PRECISION and n = 2 this is exactly 2*ampRaw (an exact integer).
    function _chi(uint256 ampRaw) internal pure returns (uint256) {
        return (_ampScaled(ampRaw) * N_TOKENS) / AMP_PRECISION;
    }

    /// @dev Two-token amplified invariant L from the REAL StableMath.computeInvariant. The scratch arrays are freed by
    ///      restoring the free-memory pointer: the bisections call this millions of times and the arrays never escape,
    ///      so without the reset memory grows monotonically and the EVM hits MemoryOOG.
    function _inv(uint256 ampScaled, uint256 x, uint256 z) internal pure returns (uint256 r) {
        uint256 fmp;
        assembly ("memory-safe") {
            fmp := mload(0x40)
        }
        uint256[] memory balances = new uint256[](2);
        balances[0] = x;
        balances[1] = z;
        r = StableMath.computeInvariant(ampScaled, balances);
        assembly ("memory-safe") {
            mstore(0x40, fmp)
        }
    }

    /// @dev The quote reserve on the frozen-L curve at senior reserve x, from the REAL StableMath.computeBalance
    ///      (the balance-given-invariant inverse, rounds up). The placeholder quote balance cancels analytically in
    ///      computeBalance's c term; passing a large bQ-scale placeholder keeps the residual floor error sub-wei.
    function _balQuote(uint256 ampScaled, uint256 L, uint256 x, uint256 placeholder) internal pure returns (uint256 r) {
        uint256 fmp;
        assembly ("memory-safe") {
            fmp := mload(0x40)
        }
        uint256[] memory balances = new uint256[](2);
        balances[0] = x;
        balances[1] = placeholder;
        r = StableMath.computeBalance(ampScaled, balances, L, 1);
        assembly ("memory-safe") {
            mstore(0x40, fmp)
        }
    }

    /// @dev The algebraic spot price of senior in quote units on the frozen-L curve, WAD:
    ///      y = (4*chi*x*z + L^3/x) / (4*chi*x*z + L^3/z). Overflow-safe: L^3/x is formed as mulDiv(L^2, L, x) with
    ///      L^2 = mulDiv(L, L, 1), so L^3 never materializes; the final ratio uses Math.mulDiv (512-bit numerator).
    function _spotAlg(uint256 chi, uint256 L, uint256 x, uint256 z) internal pure returns (uint256) {
        uint256 l2 = Math.mulDiv(L, L, 1);
        uint256 l3x = Math.mulDiv(l2, L, x);
        uint256 l3z = Math.mulDiv(l2, L, z);
        uint256 cxz4 = 4 * chi * x * z;
        return Math.mulDiv(cxz4 + l3x, ONE, cxz4 + l3z);
    }

    /// @dev The small-trade limit of the REAL computeOutGivenExactIn: quote out per unit senior in, scaled to WAD.
    ///      eps = x/1e8 retains many significant wei (the quote out keeps ~10+ significant digits) while shrinking the
    ///      finite-trade second-order error, which is largest where the curve is sharpest (the high-A near-peg corner).
    ///      The invariant passed is the frozen L, valid because (x, z) is on the frozen curve.
    function _mPrice(uint256 ampScaled, uint256 L, uint256 x, uint256 z) internal pure returns (uint256) {
        uint256 eps = x / 1e8;
        if (eps == 0) eps = 1;
        uint256 fmp;
        assembly ("memory-safe") {
            fmp := mload(0x40)
        }
        uint256[] memory balances = new uint256[](2);
        balances[0] = x;
        balances[1] = z;
        uint256 outQ = StableMath.computeOutGivenExactIn(ampScaled, balances, 0, 1, eps, L);
        assembly ("memory-safe") {
            mstore(0x40, fmp)
        }
        return Math.mulDiv(outQ, ONE, eps);
    }

    /// @dev External wrapper so the swap-limit price can be called inside a try/catch. computeOutGivenExactIn reverts
    ///      (underflows the quote-out) when the bisection probes an x so large the quote reserve has collapsed; the
    ///      safe wrapper returns 0 there, which the price-falls-as-x-rises bisection reads as "below target, go lower".
    function mPriceExt(uint256 ampScaled, uint256 L, uint256 x, uint256 z) external pure returns (uint256) {
        return _mPrice(ampScaled, L, x, z);
    }

    function _mPriceSafe(uint256 ampScaled, uint256 L, uint256 x, uint256 z) internal view returns (uint256) {
        try this.mPriceExt(ampScaled, L, x, z) returns (uint256 p) {
            return p;
        } catch {
            return 0;
        }
    }

    /// @dev Route 1 fair point: the largest senior reserve x whose algebraic spot price >= y (price falls as x rises),
    ///      with the quote reserve on the frozen curve from real computeBalance. Returns (x, z).
    function _dAlg(uint256 ampScaled, uint256 chi, uint256 L, uint256 bQ, uint256 y) internal pure returns (uint256 x, uint256 z) {
        uint256 lo = X_LO;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 zmid = _balQuote(ampScaled, L, mid, bQ);
            if (_spotAlg(chi, L, mid, zmid) >= y) lo = mid;
            else hi = mid;
        }
        x = lo;
        z = _balQuote(ampScaled, L, lo, bQ);
    }

    /// @dev Route 2 fair point: the largest senior reserve x whose swap-limit marginal price >= y, quote on curve.
    ///      Uses the revert-safe price (the swap is infeasible at the large-x end where the quote reserve collapses).
    function _dSwap(uint256 ampScaled, uint256 L, uint256 bQ, uint256 y) internal view returns (uint256 x) {
        uint256 lo = X_LO;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 zmid = _balQuote(ampScaled, L, mid, bQ);
            if (_mPriceSafe(ampScaled, L, mid, zmid) >= y) lo = mid;
            else hi = mid;
        }
        x = lo;
    }

    // ------------------------------------------------------------------ (N1,N2,N3,N5) valuation sweeps + clamp integral

    /// @notice For each fixture, sweep the rate grid and emit the real-code fair point D(y), b_q(y), V(y), the clamp
    ///         integral Vhat(y) = trapezoid of min(D, N) from 0, and the on-curve invariant check at the fair point.
    function test_emitStableValuation() public {
        vm.pauseGasMetering();
        Fix[4] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 ampS = _ampScaled(fx.ampRaw);
            uint256 chi = _chi(fx.ampRaw);
            uint256 L = _inv(ampS, fx.bS, fx.bQ);
            string memory out = string.concat("output/dusk_stable_val_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# A=", vm.toString(fx.ampRaw), ",ampScaled=", vm.toString(ampS), ",chi=", vm.toString(chi),
                    ",L=", vm.toString(L), ",bS=", vm.toString(fx.bS), ",bQ=", vm.toString(fx.bQ), ",N=", vm.toString(fx.n), "\n"
                )
            );
            vm.writeLine(out, "y,D_alg,bq_alg,V_alg,Vhat,invAtFair");

            uint256 prevY;
            uint256 prevMinDN;
            uint256 vhat;
            for (uint256 i = 0; i <= fx.pts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / fx.pts;
                (uint256 d, uint256 z) = _dAlg(ampS, chi, L, fx.bQ, y);
                uint256 v = Math.mulDiv(y, d, ONE) + z; // V = y*D + b_q
                uint256 invAtFair = _inv(ampS, d, z); // should equal L within the 1-wei lattice
                uint256 minDN = d < fx.n ? d : fx.n;
                if (i == 0) {
                    // Head segment [0, yLo]: min(D,N) = N throughout when D(yLo) >= N, so the integral is N*yLo.
                    // (The checker re-confirms D(yLo) >= N from the D_alg column.)
                    vhat = Math.mulDiv(fx.n, y, ONE);
                } else {
                    uint256 avg = (prevMinDN + minDN) / 2;
                    vhat += Math.mulDiv(avg, y - prevY, ONE);
                }
                prevY = y;
                prevMinDN = minDN;
                vm.writeLine(
                    out,
                    string.concat(
                        vm.toString(y), ",", vm.toString(d), ",", vm.toString(z), ",", vm.toString(v), ",",
                        vm.toString(vhat), ",", vm.toString(invAtFair)
                    )
                );
            }
        }
    }

    // ------------------------------------------------------------------ (N1) route-2 cross-check (swap-limit price)

    /// @notice On a coarse sub-grid, emit the route-1 demand, the route-2 (swap-limit) demand, and the swap-limit
    ///         marginal price evaluated at the route-1 fair point. The checker confirms the two routes agree and that
    ///         the real swap marginal price equals y there.
    function test_emitStableRoute2() public {
        vm.pauseGasMetering();
        Fix[4] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 ampS = _ampScaled(fx.ampRaw);
            uint256 chi = _chi(fx.ampRaw);
            uint256 L = _inv(ampS, fx.bS, fx.bQ);
            string memory out = string.concat("output/dusk_stable_route2_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# A=", vm.toString(fx.ampRaw), ",L=", vm.toString(L), ",N=", vm.toString(fx.n), "\n"));
            vm.writeLine(out, "y,D_alg,D_swap,mPriceAtDalg");

            uint256 cpts = 9;
            for (uint256 i = 0; i <= cpts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / cpts;
                (uint256 dAlg, uint256 zAlg) = _dAlg(ampS, chi, L, fx.bQ, y);
                uint256 dSwap = _dSwap(ampS, L, fx.bQ, y);
                uint256 mp = _mPrice(ampS, L, dAlg, zAlg);
                vm.writeLine(out, string.concat(vm.toString(y), ",", vm.toString(dAlg), ",", vm.toString(dSwap), ",", vm.toString(mp)));
            }
        }
    }

    // ------------------------------------------------------------------ (N4) growth: V keeps rising toward the corner

    /// @notice Walk the frozen curve toward the all-quote corner by shrinking the senior reserve x geometrically; at
    ///         each point read the on-curve quote z, the algebraic spot y, the value V = z + y*x, and the imbalance
    ///         z/x. V keeps climbing with no saturation as x -> 0 (y -> infinity), the power-law side, unlike the
    ///         E-CLP's finite corner. Also emit the 10000:1 reachable corner (the pool's MAX_IMBALANCE_RATIO).
    function test_emitStableGrowth() public {
        vm.pauseGasMetering();
        Fix[4] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 ampS = _ampScaled(fx.ampRaw);
            uint256 chi = _chi(fx.ampRaw);
            uint256 L = _inv(ampS, fx.bS, fx.bQ);
            string memory out = string.concat("output/dusk_stable_growth_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# A=", vm.toString(fx.ampRaw), ",L=", vm.toString(L), ",N=", vm.toString(fx.n), "\n"));
            vm.writeLine(out, "x,z,spot_y,V");

            // x from bS down by decades toward the all-quote corner: the senior reserve shrinks, the quote reserve and
            // the value diverge. Stop at X_LO: below it computeBalance loses precision (its initial-guess square
            // overflows at extreme imbalance, an n=2 corner well past the 10000:1 reachable bound the corner test
            // measures separately). The 15+ decades above X_LO already show V climbing with no saturation.
            uint256 x = fx.bS;
            while (x >= X_LO) {
                uint256 z = _balQuote(ampS, L, x, fx.bQ);
                uint256 spot = _spotAlg(chi, L, x, z);
                uint256 v = Math.mulDiv(spot, x, ONE) + z;
                vm.writeLine(out, string.concat(vm.toString(x), ",", vm.toString(z), ",", vm.toString(spot), ",", vm.toString(v)));
                x = x / 10;
            }
        }
    }

    /// @notice The 10000:1 reachable corner per fixture (the pool's MAX_IMBALANCE_RATIO of 10000). Find the on-curve
    ///         senior reserve where z/x = 10000 (quote-heavy: the highest reachable rate y_max and the corner value),
    ///         and where x/z = 10000 (senior-heavy: the lowest reachable rate y_min). Report whether y_clamp would sit
    ///         inside [y_min, y_max] (i.e. whether the imbalance cap is ever operationally active at the cap threshold).
    function test_emitStableCorner() public {
        vm.pauseGasMetering();
        Fix[4] memory fxs = _fixtures();
        string memory out = "output/dusk_stable_corner.csv";
        vm.writeFile(out, "fx,N,x_hi,z_hi,y_max,V_max_reach,x_lo,z_lo,y_min,V_min_reach\n");
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 ampS = _ampScaled(fx.ampRaw);
            uint256 chi = _chi(fx.ampRaw);
            uint256 L = _inv(ampS, fx.bS, fx.bQ);

            // Quote-heavy corner: largest x with z(x)/x >= 10000 is the boundary (small x, high senior price).
            (uint256 xHi, uint256 zHi) = _imbalanceCorner(ampS, L, true);
            uint256 yMax = _spotAlg(chi, L, xHi, zHi);
            uint256 vMax = Math.mulDiv(yMax, xHi, ONE) + zHi;
            // Senior-heavy corner: x/z >= 10000 (large x, low senior price).
            (uint256 xLo, uint256 zLo) = _imbalanceCorner(ampS, L, false);
            uint256 yMin = _spotAlg(chi, L, xLo, zLo);
            uint256 vMin = Math.mulDiv(yMin, xLo, ONE) + zLo;

            vm.writeLine(
                out,
                string.concat(
                    string.concat(fx.tag, ",", vm.toString(fx.n), ",", vm.toString(xHi), ",", vm.toString(zHi), ","),
                    string.concat(vm.toString(yMax), ",", vm.toString(vMax), ",", vm.toString(xLo), ",", vm.toString(zLo), ","),
                    string.concat(vm.toString(yMin), ",", vm.toString(vMin))
                )
            );
        }
    }

    /// @dev The quote reserve on the frozen-L curve at senior reserve x via computeInvariant-bisection (the largest z
    ///      with computeInvariant([x, z]) <= L). Robust at the 10000:1 imbalance corners, where computeBalance breaks
    ///      down (its initial-guess square overflows at small x; it collapses to 0 at the x >> L senior-heavy corner).
    function _zOnCurveInv(uint256 ampScaled, uint256 L, uint256 x) internal view returns (uint256) {
        uint256 lo = 1;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 inv;
            // computeInvariant's Newton can fail to converge at the extreme imbalance the wide bracket probes (far past
            // the 10000:1 corner); treat that as "invariant too large", pushing z down toward the corner where it
            // converges within 1 wei (the security review's documented behavior far beyond 10000:1).
            try this.invExternal(ampScaled, x, mid) returns (uint256 v) {
                inv = v;
            } catch {
                inv = type(uint256).max;
            }
            if (inv <= L) lo = mid;
            else hi = mid;
        }
        return lo;
    }

    /// @dev Find the on-curve reserve at the 10000:1 imbalance boundary. quoteHeavy=true returns the point with
    ///      z/x just at/above 10000 (small x, high senior price); false returns x/z just at/above 10000 (large x, low
    ///      senior price). Bisection on x with the robust computeInvariant-based on-curve quote.
    function _imbalanceCorner(uint256 ampScaled, uint256 L, bool quoteHeavy) internal view returns (uint256 x, uint256 z) {
        uint256 lo = X_LO;
        uint256 hi = X_HI;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 zmid = _zOnCurveInv(ampScaled, L, mid);
            if (quoteHeavy) {
                // want z/x >= 10000, which decreases as x rises; keep the largest x meeting it.
                if (zmid >= 10000 * mid) lo = mid;
                else hi = mid;
            } else {
                // want x/z >= 10000, which increases as x rises; keep the smallest x meeting it.
                if (mid >= 10000 * zmid) hi = mid;
                else lo = mid;
            }
        }
        x = quoteHeavy ? lo : hi;
        z = _zOnCurveInv(ampScaled, L, x);
    }

    // ------------------------------------------------------------------ (N6) kappa_q = 0: invariant -> 0 as b_s -> 0

    /// @notice The amplified invariant vanishes as the senior balance approaches zero, L(c, eps) ~ (4 chi c^2)^(1/3)
    ///         eps^(1/3) -> 0, so the all-quote conservative factor kappa_q = g(1) L(1, 0) = 0 and the quote-leg floor
    ///         degenerates to F(0). The real computeInvariant divides by a balance, so it reverts at exactly zero; the
    ///         limit L -> 0 is confirmed approaching zero. The cube-root rate is checked by the checker from the column.
    function test_emitStableKappaQ() public {
        vm.pauseGasMetering();
        Fix[4] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 ampS = _ampScaled(fx.ampRaw);
            uint256 chi = _chi(fx.ampRaw);
            string memory out = string.concat("output/dusk_stable_kappaq_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# A=", vm.toString(fx.ampRaw), ",chi=", vm.toString(chi), ",c=", vm.toString(fx.bQ), "\n"));
            vm.writeLine(out, "bS,L");
            // Senior balance from bS down to 1 wei, decade by decade, quote fixed at bQ: L -> 0 at the cube-root rate.
            uint256 bS = fx.bS;
            for (uint256 i = 0; i < 24; i++) {
                uint256 l = _inv(ampS, bS, fx.bQ);
                vm.writeLine(out, string.concat(vm.toString(bS), ",", vm.toString(l)));
                if (bS == 1) break;
                bS = bS / 10;
                if (bS == 0) bS = 1;
            }
            // At exactly zero the senior leg makes computeInvariant divide by zero, so it reverts.
            bool reverted;
            try this.invExternal(ampS, 0, fx.bQ) returns (uint256) {
                reverted = false;
            } catch {
                reverted = true;
            }
            vm.writeLine(out, string.concat("0,", reverted ? "REVERT" : "NO_REVERT"));
        }
    }

    function invExternal(uint256 ampScaled, uint256 x, uint256 z) external pure returns (uint256) {
        return _inv(ampScaled, x, z);
    }

    // ------------------------------------------------------------------ (N7) the phantom: V_rs vs V_fz across A

    /// @notice For each phantom fixture, emit the rate-scaling value V_rs(y) = K * L(q*bQ, y*bS) (the senior leg scaled
    ///         into a recomputed real invariant) and the frozen-curve value V_fz(y) (the fair value at price y on the L
    ///         frozen at the anchor), both from real StableMath, anchored to agree at y0 = 1 (the balanced fixture's
    ///         spot). The checker tabulates the gap (V_rs - V_fz)/V_rs and the peak per A. q = 1 (frozen quote rate).
    function test_emitStablePhantom() public {
        vm.pauseGasMetering();
        // S1 (low A), S3 (mid A), S2 (high A): increasing amplification, each balanced so the anchor y0 = 1.
        Fix[4] memory fxs = _fixtures();
        uint256[3] memory order = [uint256(0), 2, 1]; // S1, S3, S2
        for (uint256 oi = 0; oi < order.length; oi++) {
            Fix memory fx = fxs[order[oi]];
            uint256 ampS = _ampScaled(fx.ampRaw);
            uint256 chi = _chi(fx.ampRaw);
            uint256 L0 = _inv(ampS, fx.bS, fx.bQ); // frozen invariant at the anchor (y0 = 1)

            // Calibrate K so V_rs(1) = V_fz(1). V_fz(1) is the value at the pool's own spot, the support value at the
            // balanced reserves: V_fz(1) = bQ + 1*bS. V_rs(1) = K * L0. So K = (bQ + bS)/L0, in WAD.
            uint256 vAnchor = fx.bQ + fx.bS;
            uint256 kWad = Math.mulDiv(vAnchor, ONE, L0);

            string memory out = string.concat("output/dusk_stable_phantom_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# A=", vm.toString(fx.ampRaw), ",L0=", vm.toString(L0), ",K=", vm.toString(kWad), ",y0=1\n"));
            vm.writeLine(out, "y,V_rs,V_fz");

            uint256 pts = 40;
            uint256 yLo = 0.5e18;
            uint256 yHi = 1.5e18;
            for (uint256 i = 0; i <= pts; i++) {
                uint256 y = yLo + ((yHi - yLo) * i) / pts;
                // Rate-scaling: senior leg scaled to y*bS, quote leg q*bQ = bQ, recompute the real invariant.
                uint256 lrs = _inv(ampS, Math.mulDiv(y, fx.bS, ONE), fx.bQ);
                uint256 vrs = Math.mulDiv(kWad, lrs, ONE);
                // Frozen-curve: fair value at price y on the frozen L0 curve.
                (uint256 d, uint256 z) = _dAlg(ampS, chi, L0, fx.bQ, y);
                uint256 vfz = Math.mulDiv(y, d, ONE) + z;
                vm.writeLine(out, string.concat(vm.toString(y), ",", vm.toString(vrs), ",", vm.toString(vfz)));
            }
        }
    }

    // ================================================================== real RoycoAccountant: F, P_A, E

    uint256 internal constant C_ROUND = 1e4; // entitled-cap rounding margin (02 Section 1.4.4), a handful of wei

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

    // ------------------------------------------------------------------ (N4,N5,N8) F(j) sweeps: entitled cap and slope

    /// @dev Sweep the trial junior raw NAV j at the current accountant checkpoint and emit self-describing rows. The
    ///      waterfall is pure NAV arithmetic (pool-agnostic), so these are the same scenarios Phase 2 and the power-law
    ///      used; the checker reconstructs the entitled cap and the slope F' from these columns.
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
    ///         uncovered rows; F grows without bound on the covered rows. Pool-agnostic, mirrors Phase 2 and power-law.
    function test_emitStableFsweeps() public {
        string memory out = "output/dusk_stable_fsweep.csv";
        vm.writeFile(out, "scenario,covered,last_stRaw,last_jtRaw,last_stEff,last_jtEff,last_stIL,last_jtIL,stRaw,jtRaw,stEff\n");
        uint256 stEq = 2500e18;
        uint256 jtEq = 2000e18;
        uint256 jWide = jtEq * 80;
        uint256 pts = 200;

        // (1) UNCOVERED clean deep loss: cap = lastSTEff = 2500.
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        _emitFSweep(out, 1, 0, (stEq * 30) / 100, jWide, pts);

        // (2) UNCOVERED clean senior gain: cap = lastSTEff + deltaSTRaw = 3250.
        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        _emitFSweep(out, 2, 0, (stEq * 130) / 100, jWide, pts);

        // (3) UNCOVERED with booked senior IL: drain the junior buffer, then impose an uncovered senior loss so stIL is
        //     booked with lastSTEff == lastSTRaw. Junior gains repay the IL, so the cap MUST add lastSTImpermanentLoss.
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

    // ------------------------------------------------------------------ (N5,N8) E(x) sweeps: stable clamp vs real F

    /// @dev Sweep the trial senior NAV x over [0, xMax]; at each x form the rate y = x/N, the real-code stable demand
    ///      D(y), the running clamp integral Vhat(y) = trapezoid of min(D,N) from 0, the clamp junior NAV
    ///      P_A = floor(f Vhat), the real waterfall F(stRaw, P_A), and the fixed-point error E(x) = F - x.
    function _emitESweep(string memory out, Fix memory fx, uint256 ampS, uint256 chi, uint256 L, uint256 fWad, uint256 stRaw, uint256 xMax, uint256 pts) internal {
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
                (d,) = _dAlg(ampS, chi, L, fx.bQ, y);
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

    /// @dev Vhat(y) for a single rate via the trapezoid integral from 0 (used for seed/endpoint NAVs).
    function _vhatAt(Fix memory fx, uint256 ampS, uint256 chi, uint256 L, uint256 yTarget) internal pure returns (uint256) {
        uint256 sub = 200;
        uint256 prevY;
        uint256 prevMinDN = fx.n;
        uint256 vhat;
        for (uint256 i = 1; i <= sub; i++) {
            uint256 y = Math.mulDiv(yTarget, i, sub);
            (uint256 d,) = _dAlg(ampS, chi, L, fx.bQ, y);
            uint256 minDN = d < fx.n ? d : fx.n;
            vhat += Math.mulDiv((prevMinDN + minDN) / 2, y - prevY, ONE);
            prevY = y;
            prevMinDN = minDN;
        }
        return vhat;
    }

    /// @dev F(P_A(targetX/N)) at the clamp integral evaluated from 0 to targetX/N, for an off-grid endpoint.
    function _eAt(Fix memory fx, uint256 ampS, uint256 chi, uint256 L, uint256 fWad, uint256 stRaw, uint256 targetX) internal view returns (uint256) {
        uint256 sub = 200;
        uint256 prevY;
        uint256 prevMinDN = fx.n;
        uint256 vhat;
        for (uint256 i = 1; i <= sub; i++) {
            uint256 y = Math.mulDiv(Math.mulDiv(targetX, i, sub), ONE, fx.n);
            (uint256 d,) = _dAlg(ampS, chi, L, fx.bQ, y);
            uint256 minDN = d < fx.n ? d : fx.n;
            vhat += Math.mulDiv((prevMinDN + minDN) / 2, y - prevY, ONE);
            prevY = y;
            prevMinDN = minDN;
        }
        return _F(stRaw, _pA(fWad, vhat));
    }

    /// @dev Compute the entitled-value cap hi = lastSTEff + lastSTImpermanentLoss + max(0, deltaSTRaw) + C_round and
    ///      the clamp valuation endpoint xMax = stRaw/(1-f) + 1 (f < 1); write a bracket row with E at both ends.
    function _emitBracketRow(string memory out, string memory label, uint256 fWad, uint256 stRaw, Fix memory fx, uint256 ampS, uint256 chi, uint256 L) internal {
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        uint256 lastSTEff = _u(st.lastSTEffectiveNAV);
        uint256 lastSTRaw = _u(st.lastSTRawNAV);
        uint256 lastSTIL = _u(st.lastSTImpermanentLoss);
        uint256 dPos = stRaw > lastSTRaw ? stRaw - lastSTRaw : 0;
        uint256 hi = lastSTEff + lastSTIL + dPos + C_ROUND;
        uint256 eHi = _eAt(fx, ampS, chi, L, fWad, stRaw, hi);
        uint256 xMax;
        int256 eXmax;
        uint256 covered = lastSTEff > lastSTRaw ? 1 : 0;
        if (fWad < ONE) {
            xMax = Math.mulDiv(stRaw, ONE, ONE - fWad) + 1;
            eXmax = int256(_eAt(fx, ampS, chi, L, fWad, stRaw, xMax)) - int256(xMax);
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

    /// @notice Uncovered deep-loss checkpoint on S3: a clean par checkpoint with the senior raw NAV dropped 50%. The
    ///         stable clamp junior NAV P_A composes with the real waterfall; E(x) is non-increasing and straddles a
    ///         root, the clamp endpoint xMax brackets for f = 0.6, and the entitled cap carries the bracket at f = 1.
    function test_emitStableEuncovered() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[2]; // S3 (realistic A, balanced)
        uint256 ampS = _ampScaled(fx.ampRaw);
        uint256 chi = _chi(fx.ampRaw);
        uint256 L = _inv(ampS, fx.bS, fx.bQ);
        uint256 stEqPar = fx.n; // senior NAV at par y = 1 is x = N

        string memory be = "output/dusk_stable_bracket.csv";
        vm.writeFile(be, "label,covered,f,stRaw,lastSTEff,hi,Ehi,xMax,ExMax,E0\n");

        // f = 0.6: clamp endpoint xMax = stRaw/(0.4) + 1 is finite.
        _deployAccountantNoFee();
        uint256 f06 = 0.6e18;
        _seedCheckpoint(stEqPar, Math.mulDiv(f06, _vhatAt(fx, ampS, chi, L, ONE), ONE));
        uint256 stRaw06 = stEqPar / 2;
        string memory e06 = "output/dusk_stable_E_unc_f06.csv";
        vm.writeFile(e06, string.concat("# A=", vm.toString(fx.ampRaw), ",L=", vm.toString(L), ",N=", vm.toString(fx.n), ",f=", vm.toString(f06), ",stRaw=", vm.toString(stRaw06), ",covered=0\n"));
        vm.writeLine(e06, "x,y,D,Vhat,pA,F,E");
        _emitESweep(e06, fx, ampS, chi, L, f06, stRaw06, Math.mulDiv(stRaw06, ONE, ONE - f06) + 1, 200);
        _emitBracketRow(be, "unc_f06", f06, stRaw06, fx, ampS, chi, L);

        // f = 1: clamp endpoint lapses; the entitled cap (= lastSTEff) carries the uncovered bracket.
        _deployAccountantNoFee();
        _seedCheckpoint(stEqPar, _vhatAt(fx, ampS, chi, L, ONE));
        uint256 stRaw1 = stEqPar / 2;
        string memory e1 = "output/dusk_stable_E_unc_f1.csv";
        vm.writeFile(e1, string.concat("# A=", vm.toString(fx.ampRaw), ",L=", vm.toString(L), ",N=", vm.toString(fx.n), ",f=1000000000000000000,stRaw=", vm.toString(stRaw1), ",covered=0\n"));
        vm.writeLine(e1, "x,y,D,Vhat,pA,F,E");
        _emitESweep(e1, fx, ampS, chi, L, ONE, stRaw1, (stEqPar * 12) / 10, 200);
        _emitBracketRow(be, "unc_f1", ONE, stRaw1, fx, ampS, chi, L);
    }

    /// @notice Covered checkpoint S5 (built on S3): a clean par checkpoint, then the junior covers a 20% senior loss
    ///         via preOp, so lastSTEff > lastSTRaw. With f = 0.6 the clamp endpoint xMax brackets the covered root,
    ///         which sits near par (near-peg concentration pins a covered senior tightly at par).
    function test_emitStableEcovered() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[2]; // S3
        uint256 ampS = _ampScaled(fx.ampRaw);
        uint256 chi = _chi(fx.ampRaw);
        uint256 L = _inv(ampS, fx.bS, fx.bQ);
        uint256 stEqPar = fx.n;
        uint256 f06 = 0.6e18;

        _deployAccountantNoFee();
        uint256 jtPar = Math.mulDiv(f06, _vhatAt(fx, ampS, chi, L, ONE), ONE);
        _seedCheckpoint(stEqPar, jtPar);
        uint256 stRawLow = (stEqPar * 80) / 100; // senior -20%, covered by the junior buffer -> propped checkpoint
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stRawLow), toNAVUnits(jtPar));
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        assertGt(_u(st.lastSTEffectiveNAV), _u(st.lastSTRawNAV), "S5 checkpoint should be covered (propped)");

        string memory ec = "output/dusk_stable_E_cov_f06.csv";
        vm.writeFile(ec, string.concat("# A=", vm.toString(fx.ampRaw), ",L=", vm.toString(L), ",N=", vm.toString(fx.n), ",f=", vm.toString(f06), ",stRaw=", vm.toString(stRawLow), ",covered=1\n"));
        vm.writeLine(ec, "x,y,D,Vhat,pA,F,E");
        _emitESweep(ec, fx, ampS, chi, L, f06, stRawLow, Math.mulDiv(stRawLow, ONE, ONE - f06) + 1, 200);

        string memory be = "output/dusk_stable_bracket_cov.csv";
        vm.writeFile(be, "label,covered,f,stRaw,lastSTEff,hi,Ehi,xMax,ExMax,E0\n");
        _emitBracketRow(be, "cov_f06", f06, stRawLow, fx, ampS, chi, L);
    }
}
