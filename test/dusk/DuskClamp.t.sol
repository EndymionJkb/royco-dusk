// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Baseline-suite property tests for the demand cap (the clamp, paper Sections 3.3 and 5.5) on the
 *         rate-scaling valuation. The full sweeps, the E-level pointwise-trap comparison, the bracket, the plateau,
 *         and the covered-checkpoint checks live in DuskClampOracle.t.sol + analysis/convergence/scratch/clamp_check.py;
 *         these are the quick always-on versions.
 */
contract DuskClampTest is DuskTestBase {
    uint256 internal constant TOL = 1e9; // wei tolerance on ~1e21-scale values, covering round-down jitter

    // WIDE eq fixture: b_q ~ b_s, phi = 0.99; the cap binds below y_clamp ~ 1.09.
    uint256 internal constant W_BQ = 1000e18;
    uint256 internal constant W_BS = 990e18;
    uint256 internal constant W_N = 1000e18;

    // TIGHT mainnet fixture: phi ~ 0.99; the demand stays below N at every rate.
    uint256 internal constant T_BQ = 1000e18;
    uint256 internal constant T_BS = 1000e18;
    uint256 internal constant T_N = 1010e18;

    function _vhat(
        uint256 bQ,
        uint256 bS,
        uint256 y,
        uint256 n,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
        pure
        returns (uint256 vhat)
    {
        (vhat,) = DuskEclpValuation.clampedPoolTvlAtRate(bQ, WAD, bS, y, n, p, d);
    }

    function _v(
        uint256 bQ,
        uint256 bS,
        uint256 y,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
        pure
        returns (uint256 v)
    {
        (v,) = DuskEclpValuation.poolTvlAtRate(bQ, WAD, bS, y, p, d);
    }

    /// @notice TIGHT pool: the demand never reaches N, so the cap is inactive and Vhat == V exactly.
    function test_clamp_tight_inactive_VhatEqualsV() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams();
        uint256[6] memory ys = [uint256(2e16), 5e17, 9998e14, 1e18, 10012e14, 2e18];
        for (uint256 i = 0; i < ys.length; i++) {
            uint256 dem = DuskEclpValuation.seniorDemandAtRate(T_BQ, WAD, T_BS, ys[i], p, d);
            assertLt(dem, T_N, "tight: demand must stay below N");
            assertEq(_vhat(T_BQ, T_BS, ys[i], T_N, p, d), _v(T_BQ, T_BS, ys[i], p, d), "tight: Vhat == V exactly");
        }
    }

    /// @notice WIDE pool: the demand exceeds N at the low-rate corner (the known 1.02..1.12 excess), the cap branch
    ///         marks V(0) + floor(N*y) there, and the excluded excess lowers the mark at par (Vhat < V).
    function test_clamp_wide_active_lowCorner() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 yCorner = 667e15; // 1/beta: the bracket's low edge
        uint256 dem = DuskEclpValuation.seniorDemandAtRate(W_BQ, WAD, W_BS, yCorner, p, d);
        assertGt(dem, W_N, "wide: demand exceeds N at the corner");
        assertLt(dem, (W_N * 113) / 100, "wide: corner excess within the known range");

        uint256 v0 = _v(W_BQ, W_BS, 0, p, d);
        uint256 vhatCorner = _vhat(W_BQ, W_BS, yCorner, W_N, p, d);
        assertEq(vhatCorner, v0 + Math.mulDiv(W_N, yCorner, WAD, Math.Rounding.Floor), "wide: capped branch is V(0) + N*y");

        assertLt(_vhat(W_BQ, W_BS, WAD, W_N, p, d), _v(W_BQ, W_BS, WAD, p, d), "wide: Vhat < V at par (excess excluded)");
    }

    /// @notice The integral form's gain bound and monotonicity on the wide pool: 0 <= dVhat <= N*dy per step, so the
    ///         solve's per-step gain is at most f. Also Vhat <= V at every probe.
    function test_clamp_gainBounded_and_monotone_wide() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 yPrev;
        uint256 vhPrev;
        for (uint256 i = 0; i <= 12; i++) {
            uint256 y = 2e16 + (i * 248e15); // 0.02 .. ~3.0
            uint256 vh = _vhat(W_BQ, W_BS, y, W_N, p, d);
            assertLe(vh, _v(W_BQ, W_BS, y, p, d), "Vhat <= V");
            if (i > 0) {
                assertGe(vh + TOL, vhPrev, "Vhat non-decreasing");
                assertLe(vh - vhPrev, Math.mulDiv(W_N, y - yPrev, WAD, Math.Rounding.Floor) + TOL, "gain <= f");
            }
            yPrev = y;
            vhPrev = vh;
        }
    }

    /// @notice The Section 5.5 trap: capping the share count inside the point value, V - y*(D-N)^+, moves FASTER
    ///         than N*dy where the cap binds (its gain exceeds f), which is why the integral form is the one
    ///         implemented. Verified here at the valuation level on the wide corner.
    function test_clamp_pointwiseForm_violatesGainBound() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 y1 = 30e16;
        uint256 y2 = 50e16; // both deep in the cap-binding region
        uint256 pw1 = _pointwise(y1, p, d);
        uint256 pw2 = _pointwise(y2, p, d);
        uint256 bound = Math.mulDiv(W_N, y2 - y1, WAD, Math.Rounding.Floor);
        assertGt(pw2 - pw1, bound + TOL, "pointwise form must exceed the N-Lipschitz bound where the cap binds");

        // The integral form on the same interval respects the bound.
        uint256 vh1 = _vhat(W_BQ, W_BS, y1, W_N, p, d);
        uint256 vh2 = _vhat(W_BQ, W_BS, y2, W_N, p, d);
        assertLe(vh2 - vh1, bound + TOL, "integral form respects the bound on the same interval");
    }

    function _pointwise(uint256 y, IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) internal pure returns (uint256) {
        uint256 v = _v(W_BQ, W_BS, y, p, d);
        uint256 dem = DuskEclpValuation.seniorDemandAtRate(W_BQ, WAD, W_BS, y, p, d);
        uint256 excess = dem > W_N ? dem - W_N : 0;
        return v - Math.mulDiv(y, excess, WAD, Math.Rounding.Floor);
    }

    /// @notice `juniorRawNavClamped` is the floored pro-rata share of Vhat and never exceeds the uncapped form.
    function test_clamp_juniorRawNavClamped_proRata_and_leq_uncapped() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 jBpt = 6e17;
        uint256 supply = 1e18;
        uint256[3] memory ys = [uint256(667e15), 1e18, 15e17];
        for (uint256 i = 0; i < ys.length; i++) {
            uint256 nav = DuskEclpValuation.juniorRawNavClamped(W_BQ, WAD, W_BS, ys[i], W_N, jBpt, supply, p, d);
            uint256 vhat = _vhat(W_BQ, W_BS, ys[i], W_N, p, d);
            assertEq(nav, Math.mulDiv(vhat, jBpt, supply, Math.Rounding.Floor), "floored pro-rata share of Vhat");
            assertLe(nav, DuskEclpValuation.juniorRawNav(W_BQ, WAD, W_BS, ys[i], jBpt, supply, p, d), "capped <= uncapped");
        }
    }
}
