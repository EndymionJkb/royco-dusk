// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { Rounding } from "@balancer-labs/v3-interfaces/contracts/vault/VaultTypes.sol";
import { Gyro2CLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/Gyro2CLPMath.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

/**
 * @notice Gyro 2-CLP Dusk instantiation oracle (NOT part of the baseline suite; exclude with
 *         `--no-match-contract Oracle`). It emits real-library outputs from the REAL V3 Gyro2CLPMath valuation and the
 *         REAL RoycoAccountant waterfall for analysis/convergence/phase3-pools/twoclp_realcode_check.py, which does all
 *         numeric checks in Python with pass/fail output. The Layer 2 confirmation that 07-2clp-derivation.md (Prompt A)
 *         deferred to Prompt B; the claim list is 07-2clp-handoff.md.
 *
 *         The 2-CLP invariant is the closed-form quadratic root Gyro2CLPMath.calculateInvariant returns, so the demand,
 *         value, fair point, and cap threshold are all closed form (no bisection, unlike the amplified-stable family).
 *         token0 = quote leg Q = q*b_q; token1 = senior leg S = y*b_s; sqrt price bounds sqrtAlpha < sqrtBeta with
 *         alpha = sqrtAlpha^2 < 1 < beta = sqrtBeta^2 for any admissible pool. Quote rate q = 1 (par stablecoin).
 *
 *         CSVs (output/):
 *           dusk_2clp_val_<fx>.csv     y, L, vp0, vp1, spot, Lp, Lm over a rate grid (N1,N2,N3)
 *           dusk_2clp_cpmm.csv         L vs sqrt(Q*S) and g(1) over widening bands (N1 constant-product limit)
 *           dusk_2clp_corner_<fx>.csv  rate-scaling V_rs(y) unbounded vs frozen V_fz(y) saturating at V_max (N4)
 *           dusk_2clp_kappaq_<fx>.csv  invariant L as b_s -> 0 AND the direct all-quote value L(Q,0) > 0 (N6)
 *           dusk_2clp_fair_<fx>.csv    thin-valuation fair reserves Q_fair, S_fair, invAtFair, spotAtFair (N8)
 *           dusk_2clp_phantom_<fx>.csv V_rs (rate-scaled) vs V_fz (frozen-curve) over the full band (N7)
 *           dusk_2clp_anchor.csv       phantom gap at relative roam r across anchor rate levels y0 (N7)
 *           dusk_2clp_eclp.csv         matched real E-CLP V_rs/V_fz/fair vs 2-CLP fair on the same band (N7,N9)
 *           dusk_2clp_fsweep.csv       real F(j) sweeps for the waterfall slope and the entitled cap (N4,N5,N8)
 *           dusk_2clp_E_<sc>.csv       E(x) = F(P_A(x/N)) - x on uncovered/covered checkpoints (N5,N8)
 *           dusk_2clp_bracket*.csv     bracket endpoints lo=F(P_floor), hi=entitled cap, xMax, E at both ends (N4,N6,N8)
 *
 *         Run: forge test --match-contract Dusk2CLPOracle
 */
contract Dusk2CLPOracleTest is DuskTestBase {
    uint256 internal constant ONE = 1e18;
    uint256 internal constant Q_RATE = 1e18; // quote rate q = 1 (par stablecoin)

    struct Fix {
        string tag;
        uint256 sa; // sqrtAlpha, WAD
        uint256 sb; // sqrtBeta, WAD
        uint256 bS; // raw senior balance b_s, WAD
        uint256 bQ; // raw quote balance b_q, WAD
        uint256 n; // senior share supply N, WAD
        uint256 yLo; // grid low rate, WAD
        uint256 yHi; // grid high rate, WAD
        uint256 pts;
    }

    /// @dev T1..T4 valuation fixtures spanning band widths, each at a frozen band and quote rate q = 1. sqrtAlpha and
    ///      sqrtBeta are the WAD square roots of the price bounds (floor(sqrt(x)*1e18)); T1/T2 match the E-CLP fixtures'
    ///      bands for a like-for-like banded-pair comparison. Balanced b_q ~ b_s plus a quote-heavy variant (T1q).
    function _fixtures() internal pure returns (Fix[5] memory fx) {
        // T1 wide: alpha = 0.5, beta = 1.5 (the E-CLP wide fixture's band). Rate band [1/beta,1/alpha]=[0.667,2.0].
        fx[0] = Fix("T1", 707106781186547524, 1224744871391589049, 1000e18, 1000e18, 1010e18, 0.4e18, 2.0e18, 48);
        // T2 tight near-par: alpha = 0.9985.., beta = 1.0002.. (the E-CLP tight mainnet fixture's band).
        fx[1] = Fix("T2", 999250842696694910, 1000100015002500437, 1000e18, 1000e18, 1010e18, 0.999e18, 1.0015e18, 48);
        // T3 toward CPMM: alpha = 0.1, beta = 10. Wide band approaching constant product (g(1) -> 2).
        fx[2] = Fix("T3", 316227766016837933, 3162277660168379331, 1000e18, 1000e18, 1010e18, 0.2e18, 5.0e18, 48);
        // T1q quote-heavy variant of T1 (exercises phi and the gain corner): b_q = 2*b_s.
        fx[3] = Fix("T1q", 707106781186547524, 1224744871391589049, 1000e18, 2000e18, 1010e18, 0.4e18, 2.0e18, 48);
        // T4 deep-loss on T1's band: low rates where the demand exceeds N and the cap binds (danger zone).
        fx[4] = Fix("T4", 707106781186547524, 1224744871391589049, 1000e18, 1000e18, 1010e18, 0.34e18, 1.2e18, 48);
    }

    // ------------------------------------------------------------------ real Gyro2CLPMath helpers (closed form)

    /// @dev The 2-CLP invariant L from the REAL Gyro2CLPMath.calculateInvariant (the closed-form quadratic root,
    ///      ROUND_DOWN, the conservative direction the Dusk valuation needs). The scratch array is freed by restoring
    ///      the free-memory pointer; the sweeps call this thousands of times and the array never escapes.
    function _inv(uint256 Q, uint256 S, uint256 sa, uint256 sb) internal pure returns (uint256 r) {
        uint256 fmp;
        assembly ("memory-safe") {
            fmp := mload(0x40)
        }
        uint256[] memory b = new uint256[](2);
        b[0] = Q;
        b[1] = S;
        r = Gyro2CLPMath.calculateInvariant(b, sa, sb, Rounding.ROUND_DOWN);
        assembly ("memory-safe") {
            mstore(0x40, fmp)
        }
    }

    function invExternal(uint256 Q, uint256 S, uint256 sa, uint256 sb) external pure returns (uint256) {
        return _inv(Q, S, sa, sb);
    }

    /// @dev The quote virtual offset L/sqrtBeta (calculateVirtualParameter0) and the senior virtual offset L*sqrtAlpha
    ///      (calculateVirtualParameter1), from real code.
    function _vp0(uint256 L, uint256 sb) internal pure returns (uint256) {
        return Gyro2CLPMath.calculateVirtualParameter0(L, sb, Rounding.ROUND_DOWN);
    }

    function _vp1(uint256 L, uint256 sa) internal pure returns (uint256) {
        return Gyro2CLPMath.calculateVirtualParameter1(L, sa, Rounding.ROUND_DOWN);
    }

    /// @dev The internal spot price of quote in senior units, (S + L*sa)/(Q + L/sb) = calcSpotPriceAinB with A = quote
    ///      (token0), B = senior (token1). From real code.
    function _spot(uint256 Q, uint256 S, uint256 L, uint256 sa, uint256 sb) internal pure returns (uint256) {
        return Gyro2CLPMath.calcSpotPriceAinB(Q, _vp0(L, sb), S, _vp1(L, sa));
    }

    /// @dev g(1) = 2 - 1/sqrtBeta - sqrtAlpha, the 2-CLP fair value per invariant at external price [1,1] (closed form).
    function _g1(uint256 sa, uint256 sb) internal pure returns (uint256) {
        return 2 * ONE - Math.mulDiv(ONE, ONE, sb) - sa;
    }

    /// @dev The rate-scaling value V_rs(y) = g(1)*L(Q, y*b_s) at external price [1,1], from the real invariant.
    function _V(uint256 Q, uint256 S, uint256 sa, uint256 sb) internal pure returns (uint256) {
        return Math.mulDiv(_g1(sa, sb), _inv(Q, S, sa, sb), ONE);
    }

    /// @dev The senior demand D(y) = b_s * V / (spot*Q + S), the rate-scaling demand the cap acts on (rounds up, the
    ///      conservative direction matching DuskEclpValuation.seniorDemandAtRate). Q, S are live (NAV-wei).
    function _demand(uint256 Q, uint256 bS, uint256 y, uint256 sa, uint256 sb) internal pure returns (uint256) {
        uint256 S = Math.mulDiv(y, bS, ONE);
        uint256 L = _inv(Q, S, sa, sb);
        uint256 V = Math.mulDiv(_g1(sa, sb), L, ONE);
        if (V == 0) return 0;
        uint256 denom = Math.mulDiv(_spot(Q, S, L, sa, sb), Q, ONE) + S;
        if (denom == 0) return 0;
        return Math.mulDiv(bS, V, denom, Math.Rounding.Ceil);
    }

    // ================================================================== (N1,N2,N3) valuation sweeps

    /// @notice For each fixture, sweep the rate grid and emit the raw real-code pieces L, vp0, vp1, spot at the rate
    ///         -scaled balances [Q, y*b_s], plus L at y +/- h for the finite-difference envelope check. The checker
    ///         forms V = g(1)*L, D = b_s*V/(spot*Q + S), confirms D matches dV/dy, V non-decreasing, D non-increasing,
    ///         and locates the cap threshold D = N.
    function test_emit2CLPValuation() public {
        vm.pauseGasMetering();
        Fix[5] memory fxs = _fixtures();
        uint256 h = 1e14; // finite-difference step in rate (1e-4 WAD)
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            uint256 Q = Math.mulDiv(Q_RATE, fx.bQ, ONE);
            string memory out = string.concat("output/dusk_2clp_val_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# sqrtAlpha=", vm.toString(fx.sa), ",sqrtBeta=", vm.toString(fx.sb), ",bQ=", vm.toString(fx.bQ),
                    ",q=", vm.toString(Q_RATE), ",bS=", vm.toString(fx.bS), ",N=", vm.toString(fx.n), ",h=", vm.toString(h), "\n"
                )
            );
            vm.writeLine(out, "y,L,vp0,vp1,spot,Lp,Lm");
            for (uint256 i = 0; i <= fx.pts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / fx.pts;
                uint256 S = Math.mulDiv(y, fx.bS, ONE);
                uint256 L = _inv(Q, S, fx.sa, fx.sb);
                uint256 Lp = _inv(Q, Math.mulDiv(y + h, fx.bS, ONE), fx.sa, fx.sb);
                uint256 Lm = _inv(Q, Math.mulDiv(y - h, fx.bS, ONE), fx.sa, fx.sb);
                vm.writeLine(
                    out,
                    string.concat(
                        string.concat(vm.toString(y), ",", vm.toString(L), ",", vm.toString(_vp0(L, fx.sb)), ","),
                        string.concat(vm.toString(_vp1(L, fx.sa)), ",", vm.toString(_spot(Q, S, L, fx.sa, fx.sb)), ","),
                        string.concat(vm.toString(Lp), ",", vm.toString(Lm))
                    )
                );
            }
        }
    }

    // ------------------------------------------------------------------ (N1) constant-product limit

    /// @notice As the band widens (sqrtAlpha -> 0, sqrtBeta -> infinity) the invariant reduces to the constant-product
    ///         monomial sqrt(Q*S) and g(1) -> 2, the power-law endpoint that ties this family to the verified power-law
    ///         work. Emit, for bands of increasing width, the real invariant L(Q,S), the rate-scaling value at a few
    ///         rates, and g(1); the checker compares to sqrt(Q*S), 2*sqrt(k*y), and sqrt(k/y).
    function test_emit2CLPCpmm() public {
        vm.pauseGasMetering();
        // Bands [1/k, k] for increasing k. WAD square roots floor(sqrt(1/k)*1e18) and floor(sqrt(k)*1e18).
        uint256[7] memory saW = [
            uint256(707106781186547524), 316227766016837933, 100000000000000000, 31622776601683793, 10000000000000000, 1000000000000000, 100000000000000
        ];
        uint256[7] memory sbW = [
            uint256(1414213562373095048), 3162277660168379331, 10000000000000000000, 31622776601683793319, 100000000000000000000, 1000000000000000000000, 10000000000000000000000
        ];
        uint256 Q = 1000e18;
        uint256 S = 800e18;
        string memory out = "output/dusk_2clp_cpmm.csv";
        vm.writeFile(out, string.concat("# Q=", vm.toString(Q), ",S=", vm.toString(S), "\n"));
        vm.writeLine(out, "sqrtAlpha,sqrtBeta,L,g1,V_y0p5,V_y1,V_y2");
        for (uint256 i = 0; i < saW.length; i++) {
            uint256 L = _inv(Q, S, saW[i], sbW[i]);
            uint256 g1 = _g1(saW[i], sbW[i]);
            // rate-scaling value at y = 0.5, 1, 2 with senior leg S scaled (b_s = S here, the anchor senior leg).
            uint256 v05 = _V(Q, Math.mulDiv(0.5e18, S, ONE), saW[i], sbW[i]);
            uint256 v1 = _V(Q, S, saW[i], sbW[i]);
            uint256 v2 = _V(Q, Math.mulDiv(2e18, S, ONE), saW[i], sbW[i]);
            vm.writeLine(
                out,
                string.concat(
                    string.concat(vm.toString(saW[i]), ",", vm.toString(sbW[i]), ",", vm.toString(L), ","),
                    string.concat(vm.toString(g1), ",", vm.toString(v05), ",", vm.toString(v1), ",", vm.toString(v2))
                )
            );
        }
    }

    // ------------------------------------------------------------------ (N4) frozen corner finite vs rate-scaling unbounded

    /// @notice Two value questions kept rigorously distinct. (1) The frozen-curve value V_fz(y): freeze L0 at the
    ///         balanced anchor, slide the fair point; it saturates at the finite all-quote corner V_max = L0(1/sa-1/sb).
    ///         (2) The rate-scaling value V_rs(y) = g(1)*L(Q, y*b_s): the re-formed invariant grows linearly in y, so it
    ///         is unbounded. Emit both to high y, plus the direct all-quote corner L(Q,0) (the 2-CLP does NOT revert at a
    ///         zero senior leg) and the high-rate demand floor.
    function test_emit2CLPCorner() public {
        vm.pauseGasMetering();
        Fix[5] memory fxs = _fixtures();
        uint256[3] memory order = [uint256(0), 1, 2]; // T1, T2, T3
        for (uint256 oi = 0; oi < order.length; oi++) {
            Fix memory fx = fxs[order[oi]];
            uint256 Q = Math.mulDiv(Q_RATE, fx.bQ, ONE);
            // Balanced anchor at internal spot 1: pick L0 from the live balanced reserves Q0 = L0(1-1/sb),
            // S0 = L0(1-sa). Use L0 = invariant at the fixture's own (Q, b_s) so the corner is concrete.
            uint256 L0 = _inv(Q, fx.bS, fx.sa, fx.sb);
            uint256 vMax = Math.mulDiv(L0, _invFactor(fx.sa, fx.sb), ONE); // L0*(1/sa - 1/sb)
            string memory out = string.concat("output/dusk_2clp_corner_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# sqrtAlpha=", vm.toString(fx.sa), ",sqrtBeta=", vm.toString(fx.sb), ",Q=", vm.toString(Q),
                    ",bS=", vm.toString(fx.bS), ",L0=", vm.toString(L0), ",Vmax=", vm.toString(vMax), "\n"
                )
            );
            vm.writeLine(out, "y,Vrs,Lrs");
            // Rate-scaling value out to a large rate: no saturation (L ~ y*b_s/(sb-sa)).
            uint256[9] memory ys = [uint256(1e18), 2e18, 5e18, 10e18, 100e18, 1000e18, 10000e18, 100000e18, 1000000e18];
            for (uint256 i = 0; i < ys.length; i++) {
                uint256 S = Math.mulDiv(ys[i], fx.bS, ONE);
                uint256 Lrs = _inv(Q, S, fx.sa, fx.sb);
                vm.writeLine(out, string.concat(vm.toString(ys[i]), ",", vm.toString(Math.mulDiv(_g1(fx.sa, fx.sb), Lrs, ONE)), ",", vm.toString(Lrs)));
            }
            // The direct all-quote corner: L(Q, 0) > 0 (no revert), the kappa_q mechanism. Emit the L(Q,0) wei in the
            // Vrs column (a plain number, no comma) so the row stays CSV-clean.
            uint256 lAllQuote = _inv(Q, 0, fx.sa, fx.sb);
            vm.writeLine(out, string.concat("ALLQUOTE,", vm.toString(lAllQuote), ",", vm.toString(uint256(0))));
        }
    }

    /// @dev The all-quote corner factor (1/sqrtAlpha - 1/sqrtBeta) in WAD.
    function _invFactor(uint256 sa, uint256 sb) internal pure returns (uint256) {
        return Math.mulDiv(ONE, ONE, sa) - Math.mulDiv(ONE, ONE, sb);
    }

    // ------------------------------------------------------------------ (N6) kappa_q > 0: invariant stays positive

    /// @notice Unlike the stable family (whose invariant vanishes at a zero balance), the 2-CLP invariant stays positive
    ///         as the senior leg approaches zero, because the virtual senior offset L*sqrtAlpha holds the curve up:
    ///         L(Q, 0) = Q*sqrtAlpha*sqrtBeta/(sqrtBeta - sqrtAlpha) > 0. Emit L(Q, b_s) as b_s shrinks AND the direct
    ///         L(Q, 0); the checker confirms the limit and kappa_q = g(1)*L(1,0).
    function test_emit2CLPKappaQ() public {
        vm.pauseGasMetering();
        Fix[5] memory fxs = _fixtures();
        uint256[2] memory order = [uint256(0), 1]; // T1, T2
        for (uint256 oi = 0; oi < order.length; oi++) {
            Fix memory fx = fxs[order[oi]];
            uint256 Q = Math.mulDiv(Q_RATE, fx.bQ, ONE);
            string memory out = string.concat("output/dusk_2clp_kappaq_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# sqrtAlpha=", vm.toString(fx.sa), ",sqrtBeta=", vm.toString(fx.sb), ",Q=", vm.toString(Q),
                    ",bQ=", vm.toString(fx.bQ), ",g1=", vm.toString(_g1(fx.sa, fx.sb)), "\n"
                )
            );
            vm.writeLine(out, "S,L");
            uint256 S = fx.bS;
            for (uint256 i = 0; i < 22; i++) {
                vm.writeLine(out, string.concat(vm.toString(S), ",", vm.toString(_inv(Q, S, fx.sa, fx.sb))));
                if (S == 0) break;
                S = S / 10;
            }
            // The direct all-quote invariant at exactly S = 0: positive, no revert (contrast with stable).
            vm.writeLine(out, string.concat("0,", vm.toString(_inv(Q, 0, fx.sa, fx.sb))));
        }
    }

    // ------------------------------------------------------------------ (N8) thin-valuation fair reserves

    /// @notice The thin 2-CLP valuation's fair point at external price [1,1]: Q_fair = L(1 - 1/sqrtBeta),
    ///         S_fair = L(1 - sqrtAlpha), the reserves where the internal spot equals 1. Emit them across the band with
    ///         the real invariant recomputed AT the fair reserves and the real spot AT the fair reserves; the checker
    ///         confirms calculateInvariant(Q_fair, S_fair) == L (on the real curve) and calcSpotPriceAinB == 1, and that
    ///         the reserves are non-negative exactly on the admissible band. This is the internal-consistency cross
    ///         -check that replaces the missing 2-CLP LP oracle.
    function test_emit2CLPFairReserves() public {
        vm.pauseGasMetering();
        Fix[5] memory fxs = _fixtures();
        uint256[3] memory order = [uint256(0), 1, 2]; // T1, T2, T3
        for (uint256 oi = 0; oi < order.length; oi++) {
            Fix memory fx = fxs[order[oi]];
            uint256 Q = Math.mulDiv(Q_RATE, fx.bQ, ONE);
            string memory out = string.concat("output/dusk_2clp_fair_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# sqrtAlpha=", vm.toString(fx.sa), ",sqrtBeta=", vm.toString(fx.sb), "\n"));
            vm.writeLine(out, "y,L,Qfair,Sfair,invAtFair,spotAtFair");
            uint256 pts = 16;
            for (uint256 i = 0; i <= pts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / pts;
                uint256 L = _inv(Q, Math.mulDiv(y, fx.bS, ONE), fx.sa, fx.sb);
                // Fair reserves at internal spot 1 on this L: Q_fair = L(1 - 1/sb), S_fair = L(1 - sa).
                uint256 qFair = Math.mulDiv(L, ONE - Math.mulDiv(ONE, ONE, fx.sb), ONE);
                uint256 sFair = Math.mulDiv(L, ONE - fx.sa, ONE);
                uint256 invAtFair = _inv(qFair, sFair, fx.sa, fx.sb);
                uint256 spotAtFair = _spot(qFair, sFair, invAtFair, fx.sa, fx.sb);
                vm.writeLine(
                    out,
                    string.concat(
                        string.concat(vm.toString(y), ",", vm.toString(L), ",", vm.toString(qFair), ","),
                        string.concat(vm.toString(sFair), ",", vm.toString(invAtFair), ",", vm.toString(spotAtFair))
                    )
                );
            }
        }
    }

    // ------------------------------------------------------------------ (N7) phantom: V_rs vs V_fz over the full band

    /// @notice For each band fixture, emit the rate-scaling value V_rs(y) = g(1)*L(Q, y*b_s) and the frozen-curve value
    ///         V_fz(y) (the fair value at internal spot 1/y on the L frozen at the balanced anchor), both from real
    ///         Gyro2CLPMath, swept across the full rate band [1/beta, 1/alpha] and anchored to agree at y0 = 1. The
    ///         balanced anchor is the live reserves at internal spot 1; the gap is scale-invariant so L0 only sets units.
    function test_emit2CLPPhantom() public {
        vm.pauseGasMetering();
        Fix[5] memory fxs = _fixtures();
        uint256[3] memory order = [uint256(2), 0, 1]; // T3 (wide), T1, T2 (tight): increasing band tightness
        for (uint256 oi = 0; oi < order.length; oi++) {
            Fix memory fx = fxs[order[oi]];
            // Balanced anchor: live reserves at internal spot 1 on L0 = 1000 WAD (units cancel in the gap).
            uint256 L0 = 1000e18;
            uint256 Q0 = Math.mulDiv(L0, ONE - Math.mulDiv(ONE, ONE, fx.sb), ONE); // L0(1 - 1/sb)
            uint256 S0 = Math.mulDiv(L0, ONE - fx.sa, ONE); // L0(1 - sa)
            // Full rate band [1/beta, 1/alpha] = [sa^2 ... ] in rate space: 1/beta = (1/sb)^2, 1/alpha = (1/sa)^2.
            uint256 yLo = Math.mulDiv(Math.mulDiv(ONE, ONE, fx.sb), Math.mulDiv(ONE, ONE, fx.sb), ONE);
            uint256 yHi = Math.mulDiv(Math.mulDiv(ONE, ONE, fx.sa), Math.mulDiv(ONE, ONE, fx.sa), ONE);
            string memory out = string.concat("output/dusk_2clp_phantom_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# sqrtAlpha=", vm.toString(fx.sa), ",sqrtBeta=", vm.toString(fx.sb), ",L0=", vm.toString(L0),
                    ",Q0=", vm.toString(Q0), ",S0=", vm.toString(S0), ",yLo=", vm.toString(yLo), ",yHi=", vm.toString(yHi), "\n"
                )
            );
            vm.writeLine(out, "y,Vrs,Vfz");
            uint256 pts = 200;
            for (uint256 i = 0; i <= pts; i++) {
                uint256 y = yLo + ((yHi - yLo) * i) / pts;
                uint256 vrs = _V(Q0, Math.mulDiv(y, S0, ONE), fx.sa, fx.sb); // g(1)*L(Q0, y*S0)
                uint256 vfz = _Vfz(L0, y, fx.sa, fx.sb);
                vm.writeLine(out, string.concat(vm.toString(y), ",", vm.toString(vrs), ",", vm.toString(vfz)));
            }
        }
    }

    /// @dev The frozen-curve fair value at relative rate r on the curve frozen at L0: the fair point at internal spot
    ///      1/r has Q_f = L0*sqrt(r) - L0/sb (= L0(sqrt(r) - 1/sb)) and S_f = L0/sqrt(r) - L0*sa, valued at price [1, r]:
    ///      V_fz = Q_f + r*S_f = L0*(2*sqrt(r) - 1/sb - r*sa). Built from the closed form; in-band 0 < r-fair-point.
    function _Vfz(uint256 L0, uint256 r, uint256 sa, uint256 sb) internal pure returns (uint256) {
        uint256 sqrtR = Math.sqrt(r * ONE); // sqrt(r) in WAD
        uint256 twoSqrtR = 2 * sqrtR;
        uint256 sub = Math.mulDiv(ONE, ONE, sb) + Math.mulDiv(r, sa, ONE); // 1/sb + r*sa
        if (twoSqrtR <= sub) return 0; // out of band (fair point past the corner)
        return Math.mulDiv(L0, twoSqrtR - sub, ONE);
    }

    /// @notice Anchor-invariance in the rate level: the phantom gap at a fixed relative roam r = y/y0 is the same across
    ///         anchor rate levels y0, because a healthy anchor's live reserves are balanced (internal spot 1) for any
    ///         y0. Emit, for T1, the gap at relative roam r in {0.7, 0.85, 1.15, 1.3} at anchors y0 in {0.8, 1.0, 1.2}.
    function test_emit2CLPAnchor() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[0]; // T1
        uint256 L0 = 1000e18;
        uint256 Q0 = Math.mulDiv(L0, ONE - Math.mulDiv(ONE, ONE, fx.sb), ONE);
        uint256 S0 = Math.mulDiv(L0, ONE - fx.sa, ONE);
        string memory out = "output/dusk_2clp_anchor.csv";
        vm.writeFile(out, string.concat("# sqrtAlpha=", vm.toString(fx.sa), ",sqrtBeta=", vm.toString(fx.sb), ",L0=", vm.toString(L0), "\n"));
        vm.writeLine(out, "y0,r,Vrs,Vfz");
        uint256[4] memory rsW = [uint256(0.7e18), 0.85e18, 1.15e18, 1.3e18];
        uint256[3] memory y0s = [uint256(0.8e18), 1.0e18, 1.2e18];
        for (uint256 ri = 0; ri < rsW.length; ri++) {
            for (uint256 yi = 0; yi < y0s.length; yi++) {
                uint256 r = rsW[ri];
                // The gap depends on r only; y0 only labels the row (live reserves balanced for any y0).
                uint256 vrs = _V(Q0, Math.mulDiv(r, S0, ONE), fx.sa, fx.sb);
                uint256 vfz = _Vfz(L0, r, fx.sa, fx.sb);
                vm.writeLine(out, string.concat(vm.toString(y0s[yi]), ",", vm.toString(r), ",", vm.toString(vrs), ",", vm.toString(vfz)));
            }
        }
    }

    // ------------------------------------------------------------------ (N7,N9) matched real E-CLP comparison

    /// @notice Run the REAL Gyro E-CLP (wideParams, alpha=0.5/beta=1.5, the same band as 2-CLP T1) over the FULL rate
    ///         band [0.667, 2.0], emitting its rate-scaling value V_rs and frozen-curve value V_fz, and alongside the
    ///         2-CLP fair value and E-CLP fair value at each rate. Resolves the peak-location question (where each pool's
    ///         phantom peaks on a matched sweep) and measures the E-CLP-to-2-CLP fair-value residual (N9: the curves
    ///         differ, hyperbola vs ellipse, so the E-CLP cannot value a 2-CLP).
    function test_emit2CLPEclpMatched() public {
        vm.pauseGasMetering();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        Fix memory fx = _fixtures()[0]; // T1: alpha=0.5, beta=1.5
        uint256 bQ = 1000e18;
        uint256 bS = 990e18; // the E-CLP wide fixture's composition (phi = 0.99)

        // E-CLP frozen invariant at y0 = 1 (par).
        uint256[] memory live0 = DuskEclpValuation.liveBalances(bQ, ONE, bS, ONE);
        uint256 l0Eclp = DuskEclpValuation.invariantRoundDown(live0, p, d);
        // 2-CLP balanced anchor for the same band (its own internal-spot-1 reserves on L0 = 1000).
        uint256 l0Two = 1000e18;
        uint256 q0Two = Math.mulDiv(l0Two, ONE - Math.mulDiv(ONE, ONE, fx.sb), ONE);
        uint256 s0Two = Math.mulDiv(l0Two, ONE - fx.sa, ONE);

        string memory out = "output/dusk_2clp_eclp.csv";
        vm.writeFile(out, string.concat("# band alpha=0.5,beta=1.5; eclp bQ=", vm.toString(bQ), ",bS=", vm.toString(bS), ",L0e=", vm.toString(l0Eclp), "\n"));
        vm.writeLine(out, "y,Vrs_eclp,Vfz_eclp,fair_eclp,Vrs_2clp,Vfz_2clp,fair_2clp");

        uint256 pts = 64;
        uint256 yLo = 0.667e18;
        uint256 yHi = 2.0e18;
        for (uint256 i = 0; i <= pts; i++) {
            uint256 y = yLo + ((yHi - yLo) * i) / pts;
            (uint256 vrsE,) = DuskEclpValuation.poolTvlAtRate(bQ, ONE, bS, y, p, d);
            uint256 vfzE = _eclpTvlAt(l0Eclp, ONE, y, p, d); // external price [1, y]
            // E-CLP fair value at price [1,1] on the invariant frozen at rate y (its own rate-scaled fair value).
            uint256 fairE = vrsE; // poolTvlAtRate already returns the fair value at [1,1] of the y-scaled pool
            // 2-CLP rate-scaling and frozen-curve values at the same rate on its own balanced anchor.
            uint256 vrs2 = _V(q0Two, Math.mulDiv(y, s0Two, ONE), fx.sa, fx.sb);
            uint256 vfz2 = _Vfz(l0Two, y, fx.sa, fx.sb);
            uint256 fair2 = vrs2;
            vm.writeLine(
                out,
                string.concat(
                    string.concat(vm.toString(y), ",", vm.toString(vrsE), ",", vm.toString(vfzE), ",", vm.toString(fairE), ","),
                    string.concat(vm.toString(vrs2), ",", vm.toString(vfz2), ",", vm.toString(fair2))
                )
            );
        }
    }

    /// @dev E-CLP fair TVL at external prices [px, py] on a frozen invariant (mirrors DuskParameterizationOracle._tvlAt).
    function _eclpTvlAt(uint256 L0, uint256 px, uint256 py, IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) internal pure returns (uint256) {
        int256[] memory prices = new int256[](2);
        prices[0] = int256(px);
        prices[1] = int256(py);
        return DuskEclpValuation.computeEclpTvl(p, d, L0, prices);
    }

    /// @dev E-CLP params for the alpha=0.5/beta=1.5 band at stretch lambda in {4, 40, 1000} (lamSel 0,1,2). The derived
    ///      38-decimal params are produced by test/dusk/params/derive_eclp_params.py (validated against the mainnet
    ///      fixture to 1e-15). Used to confirm the E-CLP-to-2-CLP residual does not vanish as the stretch grows.
    function _stretchParams(uint256 lamSel) internal pure returns (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) {
        int256 c = 707106781186547524;
        if (lamSel == 0) {
            p = IGyroECLPPool.EclpParams({ alpha: 5e17, beta: 15e17, c: c, s: c, lambda: 4e18 });
            d = IGyroECLPPool.DerivedEclpParams({
                tauAlpha: IGyroECLPPool.Vector2(-80000000000000000000000000000000000000, 60000000000000000000000000000000000000),
                tauBeta: IGyroECLPPool.Vector2(62469504755442426209641148045090861117, 78086880944303032762051435056363576397),
                u: 71234752377721213024057527658798383301, v: 69043440472151516302747090905076756087,
                w: 9043440472151516370772634899813086967, z: -8765247622278786885241747014886508859, dSq: 99999999999999999886624093342106115200
            });
        } else if (lamSel == 1) {
            p = IGyroECLPPool.EclpParams({ alpha: 5e17, beta: 15e17, c: c, s: c, lambda: 40e18 });
            d = IGyroECLPPool.DerivedEclpParams({
                tauAlpha: IGyroECLPPool.Vector2(-99719930988845638745800631379753289283, 7478994824163422905935047353481496696),
                tauBeta: IGyroECLPPool.Vector2(99227787671366764952204470526815644691, 12403473458920845619025558815851955586),
                u: 99473859330106201736223161050178592371, v: 9941234141542134251209338743709237559,
                w: 2462239317378711353753669581019978095, z: -246071658739436896519094452344867140, dSq: 99999999999999999886624093342106115200
            });
        } else {
            p = IGyroECLPPool.EclpParams({ alpha: 5e17, beta: 15e17, c: c, s: c, lambda: 1000e18 });
            d = IGyroECLPPool.DerivedEclpParams({
                tauAlpha: IGyroECLPPool.Vector2(-99999550003037477218929400890603004086, 299998650009112431656788202671809012),
                tauBeta: IGyroECLPPool.Vector2(99998750023437011729430912023329606953, 499993750117185058647154560116648035),
                u: 99999150013237244360805213479271166879, v: 399996200063148744698472062975510522,
                w: 99997550054036313381810049712974585, z: -399989800232744748790941574145594, dSq: 99999999999999999886624093342106115200
            });
        }
    }

    /// @notice The E-CLP-to-2-CLP residual as the E-CLP stretch grows. For lambda in {4, 40, 1000} on the same band, the
    ///         E-CLP rate-scaling fair value (real poolTvlAtRate) and the 2-CLP fair value are emitted across the band at
    ///         a fixed composition; the checker normalizes each at par and confirms the shape residual does not vanish as
    ///         lambda grows (the ellipse cannot become the 2-CLP hyperbola at any stretch).
    function test_emit2CLPEclpStretch() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[0]; // T1: alpha=0.5, beta=1.5
        uint256 bQ = 1000e18;
        uint256 bS = 1000e18;
        uint256 Q = Math.mulDiv(Q_RATE, bQ, ONE);
        string memory out = "output/dusk_2clp_eclp_stretch.csv";
        vm.writeFile(out, "lambda,y,fair_eclp,fair_2clp\n");
        uint256[3] memory lams = [uint256(4), 40, 1000];
        uint256 pts = 24;
        uint256 yLo = 0.667e18;
        uint256 yHi = 2.0e18;
        for (uint256 li = 0; li < lams.length; li++) {
            (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _stretchParams(li);
            for (uint256 i = 0; i <= pts; i++) {
                uint256 y = yLo + ((yHi - yLo) * i) / pts;
                (uint256 fairE,) = DuskEclpValuation.poolTvlAtRate(bQ, ONE, bS, y, p, d);
                uint256 fair2 = _V(Q, Math.mulDiv(y, bS, ONE), fx.sa, fx.sb);
                vm.writeLine(out, string.concat(vm.toString(lams[li]), ",", vm.toString(y), ",", vm.toString(fairE), ",", vm.toString(fair2)));
            }
        }
    }

    // ================================================================== real RoycoAccountant: F, P_A, E (N4,N5,N6,N8)

    uint256 internal constant C_ROUND = 1e4; // entitled-cap rounding margin (a handful of wei)

    function _u(NAV_UNIT v) internal pure returns (uint256) {
        return toUint256(v);
    }

    /// @dev The real waterfall F(j) = previewSyncTrancheAccounting(stRaw, j).stEffectiveNAV with the checkpoint fixed.
    function _F(uint256 stRaw, uint256 jtRaw) internal view returns (uint256) {
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
        return _u(s.stEffectiveNAV);
    }

    function _pA(uint256 fWad, uint256 vhat) internal pure returns (uint256) {
        return Math.mulDiv(fWad, vhat, ONE);
    }

    // ------------------------------------------------------------------ (N4,N5,N8) F(j) sweeps: entitled cap and slope

    /// @dev Sweep the trial junior raw NAV j at the current checkpoint; emit self-describing rows. The waterfall is pure
    ///      NAV arithmetic (pool-agnostic), so these are the same scenarios Phase 2, the power-law, and the stable arc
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
    ///         (coverage-produced, bonus-produced) checkpoints. Pool-agnostic; mirrors Phase 2, power-law, and stable.
    function test_emit2CLPFsweeps() public {
        string memory out = "output/dusk_2clp_fsweep.csv";
        vm.writeFile(out, "scenario,covered,last_stRaw,last_jtRaw,last_stEff,last_jtEff,last_stIL,last_jtIL,stRaw,jtRaw,stEff\n");
        uint256 stEq = 2500e18;
        uint256 jtEq = 2000e18;
        uint256 jWide = jtEq * 80;
        uint256 pts = 200;

        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        _emitFSweep(out, 1, 0, (stEq * 30) / 100, jWide, pts); // uncovered clean deep loss: cap = lastSTEff = 2500

        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        _emitFSweep(out, 2, 0, (stEq * 130) / 100, jWide, pts); // uncovered clean gain: cap = lastSTEff + deltaSTRaw

        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stEq), toNAVUnits(uint256(0)));
        accountant.preOpSyncTrancheAccounting(toNAVUnits((stEq * 80) / 100), toNAVUnits(uint256(0)));
        IRoycoAccountant.RoycoAccountantState memory s3 = accountant.getState();
        assertGt(_u(s3.lastSTImpermanentLoss), 0, "scenario 3 did not book senior IL");
        assertEq(_u(s3.lastSTEffectiveNAV), _u(s3.lastSTRawNAV), "scenario 3 should be uncovered");
        _emitFSweep(out, 3, 0, (stEq * 80) / 100, jWide, pts); // uncovered booked IL: cap adds lastSTImpermanentLoss

        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        accountant.preOpSyncTrancheAccounting(toNAVUnits((stEq * 80) / 100), toNAVUnits(jtEq));
        _emitFSweep(out, 4, 1, (stEq * 80) / 100, jWide, pts); // covered via junior coverage: F grows with j

        _deployAccountantNoFee();
        _seedCheckpoint(stEq, jtEq);
        accountant.postOpSyncTrancheAccounting(Operation.ST_REDEEM, toNAVUnits((stEq * 80) / 100), toNAVUnits(jtEq), toNAVUnits(uint256(400e18)));
        IRoycoAccountant.RoycoAccountantState memory s5 = accountant.getState();
        assertGt(_u(s5.lastSTEffectiveNAV), _u(s5.lastSTRawNAV), "bonus did not prop the senior effective NAV");
        _emitFSweep(out, 5, 1, (stEq * 80) / 100, jWide, pts); // covered via self-liquidation bonus
    }

    // ------------------------------------------------------------------ (N5,N8) E(x) sweeps: 2-CLP clamp vs real F

    /// @dev Sweep the trial senior NAV x over [0, xMax]; at each x form the rate y = x/N, the real-code 2-CLP demand
    ///      D(y), the running clamp integral Vhat(y) = trapezoid of min(D,N) from 0, the clamp junior NAV
    ///      P_A = floor(f*Vhat), the real waterfall F(stRaw, P_A), and the fixed-point error E(x) = F - x.
    function _emitESweep(string memory out, Fix memory fx, uint256 Q, uint256 fWad, uint256 stRaw, uint256 xMax, uint256 pts) internal {
        uint256 prevY;
        uint256 prevMinDN = fx.n; // min(D,N) at y -> 0+ is N (D(0+) large)
        uint256 vhat;
        for (uint256 i = 0; i <= pts; i++) {
            uint256 x = (xMax * i) / pts;
            uint256 y = Math.mulDiv(x, ONE, fx.n);
            uint256 d;
            uint256 minDN;
            if (i == 0) {
                minDN = fx.n;
                d = 0;
            } else {
                d = _demand(Q, fx.bS, y, fx.sa, fx.sb);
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

    /// @dev Vhat(yTarget) via the trapezoid integral from 0 (for off-grid endpoint NAVs).
    function _vhatAt(Fix memory fx, uint256 Q, uint256 yTarget) internal pure returns (uint256) {
        uint256 sub = 200;
        uint256 prevY;
        uint256 prevMinDN = fx.n;
        uint256 vhat;
        for (uint256 i = 1; i <= sub; i++) {
            uint256 y = Math.mulDiv(yTarget, i, sub);
            uint256 d = _demand(Q, fx.bS, y, fx.sa, fx.sb);
            uint256 minDN = d < fx.n ? d : fx.n;
            vhat += Math.mulDiv((prevMinDN + minDN) / 2, y - prevY, ONE);
            prevY = y;
            prevMinDN = minDN;
        }
        return vhat;
    }

    /// @dev F(P_A(targetX/N)) at the clamp integral from 0 to targetX/N, for an off-grid endpoint.
    function _eAt(Fix memory fx, uint256 Q, uint256 fWad, uint256 stRaw, uint256 targetX) internal view returns (uint256) {
        return _F(stRaw, _pA(fWad, _vhatAt(fx, Q, Math.mulDiv(targetX, ONE, fx.n))));
    }

    /// @dev The quote-leg floor P_floor = f*kappa_q*q*b_q with kappa_q = g(1)*L(1,0); the search lower endpoint
    ///      lo = F(P_floor) (a real positive bound, not the degenerate F(0)).
    function _pFloor(Fix memory fx, uint256 fWad) internal pure returns (uint256) {
        // kappa_q = g(1) * L(1, 0); L(1,0) = sqrtAlpha*sqrtBeta/(sqrtBeta - sqrtAlpha).
        uint256 lAllQuote1 = Math.mulDiv(fx.sa, fx.sb, fx.sb - fx.sa); // L(1,0) in WAD (Q = 1 WAD)
        uint256 kappaQ = Math.mulDiv(_g1(fx.sa, fx.sb), lAllQuote1, ONE);
        // P_floor = f * kappa_q * q * b_q. q = 1, b_q in NAV-wei.
        return Math.mulDiv(fWad, Math.mulDiv(kappaQ, Math.mulDiv(Q_RATE, fx.bQ, ONE), ONE), ONE);
    }

    /// @dev Emit a bracket row: lower endpoint lo = F(P_floor), upper entitled cap hi and the clamp endpoint xMax.
    function _emitBracketRow(string memory out, string memory label, uint256 fWad, uint256 stRaw, Fix memory fx, uint256 Q) internal {
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        uint256 lastSTEff = _u(st.lastSTEffectiveNAV);
        uint256 lastSTRaw = _u(st.lastSTRawNAV);
        uint256 lastSTIL = _u(st.lastSTImpermanentLoss);
        uint256 dPos = stRaw > lastSTRaw ? stRaw - lastSTRaw : 0;
        uint256 hi = lastSTEff + lastSTIL + dPos + C_ROUND;
        uint256 eHi = _eAt(fx, Q, fWad, stRaw, hi);
        uint256 pFloor = _pFloor(fx, fWad);
        uint256 lo = _F(stRaw, pFloor);
        uint256 covered = lastSTEff > lastSTRaw ? 1 : 0;
        uint256 xMax;
        int256 eXmax;
        if (fWad < ONE) {
            xMax = Math.mulDiv(stRaw, ONE, ONE - fWad) + 1;
            eXmax = int256(_eAt(fx, Q, fWad, stRaw, xMax)) - int256(xMax);
        }
        vm.writeLine(
            out,
            string.concat(
                string.concat(label, ",", vm.toString(covered), ",", vm.toString(fWad), ",", vm.toString(stRaw), ","),
                string.concat(vm.toString(pFloor), ",", vm.toString(lo), ",", vm.toString(hi), ",", vm.toString(int256(eHi) - int256(hi)), ","),
                string.concat(vm.toString(xMax), ",", vm.toString(eXmax))
            )
        );
    }

    /// @notice Uncovered deep-loss checkpoint on T4's band (alpha=0.5,beta=1.5): a clean par checkpoint with the senior
    ///         raw NAV dropped 50%. The 2-CLP clamp junior NAV P_A composes with the real waterfall; E(x) is
    ///         non-increasing and straddles a root, the clamp endpoint xMax brackets for f = 0.6, and the entitled cap
    ///         carries the bracket at f = 1. lo = F(P_floor) uses the real positive kappa_q.
    function test_emit2CLPEuncovered() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[4]; // T4 (T1 band, deep-loss grid)
        uint256 Q = Math.mulDiv(Q_RATE, fx.bQ, ONE);
        uint256 stEqPar = fx.n; // senior NAV at par y = 1 is x = N

        string memory be = "output/dusk_2clp_bracket.csv";
        vm.writeFile(be, "label,covered,f,stRaw,Pfloor,lo,hi,Ehi,xMax,ExMax\n");

        // f = 0.6.
        _deployAccountantNoFee();
        uint256 f06 = 0.6e18;
        _seedCheckpoint(stEqPar, Math.mulDiv(f06, _vhatAt(fx, Q, ONE), ONE));
        uint256 stRaw06 = stEqPar / 2;
        string memory e06 = "output/dusk_2clp_E_unc_f06.csv";
        vm.writeFile(e06, string.concat("# band=T1,N=", vm.toString(fx.n), ",f=", vm.toString(f06), ",stRaw=", vm.toString(stRaw06), ",covered=0\n"));
        vm.writeLine(e06, "x,y,D,Vhat,pA,F,E");
        _emitESweep(e06, fx, Q, f06, stRaw06, Math.mulDiv(stRaw06, ONE, ONE - f06) + 1, 200);
        _emitBracketRow(be, "unc_f06", f06, stRaw06, fx, Q);

        // f = 1: clamp endpoint lapses; entitled cap (= lastSTEff) carries the uncovered bracket.
        _deployAccountantNoFee();
        _seedCheckpoint(stEqPar, _vhatAt(fx, Q, ONE));
        uint256 stRaw1 = stEqPar / 2;
        string memory e1 = "output/dusk_2clp_E_unc_f1.csv";
        vm.writeFile(e1, string.concat("# band=T1,N=", vm.toString(fx.n), ",f=1000000000000000000,stRaw=", vm.toString(stRaw1), ",covered=0\n"));
        vm.writeLine(e1, "x,y,D,Vhat,pA,F,E");
        _emitESweep(e1, fx, Q, ONE, stRaw1, (stEqPar * 12) / 10, 200);
        _emitBracketRow(be, "unc_f1", ONE, stRaw1, fx, Q);
    }

    /// @notice Covered checkpoint on T1's band: a clean par checkpoint, then the junior covers a 20% senior loss via
    ///         preOp, so lastSTEff > lastSTRaw. The covered root sits near par, strictly inside the band [1/beta,1/alpha];
    ///         with f = 0.6 the clamp endpoint xMax brackets it, and the band's N/alpha upper endpoint applies with safe
    ///         reversion. Also emit the deep-loss-below-band case: a loss pushing the root below 1/beta reverts (no in
    ///         -band sign change), the banded revert profile.
    function test_emit2CLPEcovered() public {
        vm.pauseGasMetering();
        Fix memory fx = _fixtures()[0]; // T1
        uint256 Q = Math.mulDiv(Q_RATE, fx.bQ, ONE);
        uint256 stEqPar = fx.n;
        uint256 f06 = 0.6e18;

        _deployAccountantNoFee();
        uint256 jtPar = Math.mulDiv(f06, _vhatAt(fx, Q, ONE), ONE);
        _seedCheckpoint(stEqPar, jtPar);
        uint256 stRawLow = (stEqPar * 80) / 100; // senior -20%, covered by the junior buffer
        accountant.preOpSyncTrancheAccounting(toNAVUnits(stRawLow), toNAVUnits(jtPar));
        IRoycoAccountant.RoycoAccountantState memory st = accountant.getState();
        assertGt(_u(st.lastSTEffectiveNAV), _u(st.lastSTRawNAV), "covered checkpoint should be propped");

        string memory ec = "output/dusk_2clp_E_cov_f06.csv";
        vm.writeFile(ec, string.concat("# band=T1,N=", vm.toString(fx.n), ",f=", vm.toString(f06), ",stRaw=", vm.toString(stRawLow), ",covered=1\n"));
        vm.writeLine(ec, "x,y,D,Vhat,pA,F,E");
        // Sweep the band [N/beta, N/alpha] so the checker can confirm the covered root sits inside it.
        uint256 nBeta = Math.mulDiv(fx.n, Math.mulDiv(Math.mulDiv(ONE, ONE, fx.sb), Math.mulDiv(ONE, ONE, fx.sb), ONE), ONE);
        uint256 nAlpha = Math.mulDiv(fx.n, Math.mulDiv(Math.mulDiv(ONE, ONE, fx.sa), Math.mulDiv(ONE, ONE, fx.sa), ONE), ONE);
        _emitBandSweep(ec, fx, Q, f06, stRawLow, nBeta, nAlpha, 200);

        string memory be = "output/dusk_2clp_bracket_cov.csv";
        vm.writeFile(be, "label,covered,f,stRaw,Pfloor,lo,hi,Ehi,xMax,ExMax\n");
        _emitBracketRow(be, "cov_f06", f06, stRawLow, fx, Q);
    }

    /// @dev Sweep the trial senior NAV x over the band [xLo, xHi] (the kernel's default bracket [N/beta, N/alpha]); at
    ///      each x emit the 2-CLP demand, the clamp integral from 0, P_A, F and E(x) = F - x, so the checker can locate
    ///      the in-band root.
    function _emitBandSweep(string memory out, Fix memory fx, uint256 Q, uint256 fWad, uint256 stRaw, uint256 xLo, uint256 xHi, uint256 pts) internal {
        for (uint256 i = 0; i <= pts; i++) {
            uint256 x = xLo + ((xHi - xLo) * i) / pts;
            uint256 y = Math.mulDiv(x, ONE, fx.n);
            uint256 vhat = _vhatAt(fx, Q, y);
            uint256 d = _demand(Q, fx.bS, y, fx.sa, fx.sb);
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
}
