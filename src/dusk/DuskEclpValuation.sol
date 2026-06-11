// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { GyroECLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/GyroECLPMath.sol";
import { SignedFixedPoint } from "@balancer-labs/v3-pool-gyro/contracts/lib/SignedFixedPoint.sol";
import { FixedPoint } from "@balancer-labs/v3-solidity-utils/contracts/math/FixedPoint.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title DuskEclpValuation
 * @notice The junior-BPT valuation `P_A(rate)` built on the REAL Balancer V3 Gyro E-CLP math (the pinned
 *         `lib/balancer-v3-monorepo` submodule), called directly.
 *
 * @dev Pricing chain (the senior share token is a Balancer WITH_RATE token, the Dusk kernel is its rate
 *      provider, and the senior rate enters the Gyro E-CLP invariant through the Vault's token-rate scaling):
 *
 *        liveBalances = [ b_q_raw * q_rate , b_s_raw * seniorRate ]      (toScaled18ApplyRateRoundDown == mulDown)
 *        L            = computeInvariant(liveBalances, ROUND_DOWN)        (GyroECLPPool: currentInvariant - err)
 *        TVL          = EclpLPOracle._computeEclpTvl(params, L, prices=[1,1])   (= g(1) * L, in-range branch)
 *        P_A(rate)    = floor( juniorBpt / bptTotalSupply * TVL )         (junior's pro-rata BPT claim, floored)
 *        Vhat         = TVL with the senior demand capped at the supply N (the clamp; see clampedPoolTvlAtRate)
 *        P_A clamped  = floor( juniorBpt / bptTotalSupply * Vhat )        (the form the kernel's solve consumes)
 *
 *      The senior rate is supplied ONCE, through the invariant. The external ECLP price ratio is pinned at [1, 1]
 *      (a senior live-balance unit is already a NAV unit), so it is NOT double-counted as an oracle price. Because
 *      alpha < 1 < beta for any admissible pool, prices=[1,1] always takes the in-range branch and `g(1)` is constant.
 *
 *      `computeEclpTvl` is a VERBATIM copy of EclpLPOracle._computeEclpTvl (pkg/oracles/contracts/EclpLPOracle.sol),
 *      so the only "port" is that function copy; all invariant/reserve math is the production library called directly.
 *      The invariant ROUND_DOWN convention matches GyroECLPPool.computeInvariant (`inv - err`).
 */
library DuskEclpValuation {
    using SignedFixedPoint for int256;
    using FixedPoint for uint256;
    using SafeCast for int256;

    int256 private constant _MIN_PRICE_ECLP = 1e11; // matches EclpLPOracle
    uint256 internal constant WAD = 1e18;

    error TokenPriceTooSmall();

    // --------------------------------------------------------------------- invariant + TVL (production math)

    /// @notice The pool invariant L under the oracle's ROUND_DOWN convention (GyroECLPPool.computeInvariant).
    function invariantRoundDown(
        uint256[] memory liveBals,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256)
    {
        (int256 inv, int256 err) = GyroECLPMath.calculateInvariantWithError(liveBals, params, derived);
        return uint256(inv - err);
    }

    /// @notice VERBATIM copy of EclpLPOracle._computeEclpTvl: fair pool value at external `prices`, rounding down.
    function computeEclpTvl(
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derivedParams,
        uint256 invariant,
        int256[] memory prices
    )
        internal
        pure
        returns (uint256 tvl)
    {
        if (prices[0] < _MIN_PRICE_ECLP || prices[1] < _MIN_PRICE_ECLP) revert TokenPriceTooSmall();
        (int256 px, int256 py) = (prices[0], prices[1]);

        int256 pxIny = px.divDownMag(py);
        if (pxIny < params.alpha) {
            int256 bP = _removePrecision(GyroECLPMath.mulAinv(params, derivedParams.tauBeta).x - GyroECLPMath.mulAinv(params, derivedParams.tauAlpha).x);
            tvl = (bP.mulDownMag(px)).toUint256().mulDown(invariant);
        } else if (pxIny > params.beta) {
            int256 bP = _removePrecision(GyroECLPMath.mulAinv(params, derivedParams.tauAlpha).y - GyroECLPMath.mulAinv(params, derivedParams.tauBeta).y);
            tvl = (bP.mulDownMag(py)).toUint256().mulDown(invariant);
        } else {
            IGyroECLPPool.Vector2 memory vec = GyroECLPMath.mulAinv(params, GyroECLPMath.tau(params, pxIny));
            vec.x = _removePrecision(GyroECLPMath.mulAinv(params, derivedParams.tauBeta).x) - vec.x;
            vec.y = _removePrecision(GyroECLPMath.mulAinv(params, derivedParams.tauAlpha).y) - vec.y;
            tvl = GyroECLPMath.scalarProd(IGyroECLPPool.Vector2(px, py), vec).toUint256().mulDown(invariant);
        }
    }

    function _removePrecision(int256 value) private pure returns (int256) {
        return value / 1e20;
    }

    // --------------------------------------------------------------------- valuation wrappers

    /**
     * @notice Live (scaled18) balances after rate scaling. token0 = quote, token1 = senior share. Rounds down
     *         (mulDown), matching Balancer ScalingHelpers.toScaled18ApplyRateRoundDown for 18-decimal tokens.
     */
    function liveBalances(uint256 bQuoteRaw, uint256 quoteRateWAD, uint256 bSeniorRaw, uint256 seniorRateWAD) internal pure returns (uint256[] memory live) {
        live = new uint256[](2);
        live[0] = bQuoteRaw.mulDown(quoteRateWAD);
        live[1] = bSeniorRaw.mulDown(seniorRateWAD);
    }

    /// @notice The full-pool fair TVL at external prices [1,1] and the given senior rate.
    function poolTvlAtRate(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256 tvl, uint256 invariant)
    {
        uint256[] memory live = liveBalances(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD);
        invariant = invariantRoundDown(live, params, derived);
        int256[] memory prices = new int256[](2);
        prices[0] = int256(WAD);
        prices[1] = int256(WAD);
        tvl = computeEclpTvl(params, derived, invariant, prices);
    }

    /**
     * @notice The UNCAPPED `P_A(rate)` = floor( (juniorBpt / bptTotalSupply) * TVL ): the junior's pro-rata claim on
     *         the full `V`, with no demand cap. The kernel's solve consumes `juniorRawNavClamped`; this form remains
     *         as the `V` reference the cap is measured against and for diagnostics.
     */
    function juniorRawNav(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        uint256 juniorBpt,
        uint256 bptTotalSupply,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256)
    {
        (uint256 tvl,) = poolTvlAtRate(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD, params, derived);
        return Math.mulDiv(tvl, juniorBpt, bptTotalSupply, Math.Rounding.Floor);
    }

    // --------------------------------------------------------------------- demand cap (the clamp, paper 3.3 / 5.5)

    /**
     * @notice The senior demand `D(rate) = dV/d(rate)` in share-wei: the senior-share count whose repricing drives the
     *         pool value at this rate. Equals the in-pool senior balance at the balanced point and stays finite at
     *         every rate.
     * @dev Closed form from the degree-one invariant: Euler gives `L = a * L_a + c * L_c` and the internal spot price
     *      of token0 in token1 units is `spot = L_a / L_c`, so with live (scaled18) balances `[a, c]`,
     *
     *        D(rate) = g(1) * L_c * bSeniorRaw = bSeniorRaw * V(rate) / (spot * a + c).
     *
     *      `V` (the TVL at prices [1, 1]) and `spot * a + c` (the live-balance value at the internal spot) are both
     *      NAV-unit values, so the ratio is the dimensionless amplification `m(rate)` and `D = bSeniorRaw * m`. The
     *      closed form is validated against the numerical derivative of `V` in
     *      analysis/convergence/clamp-parameterization-characterization.md. Rounds the demand UP (favors senior: a
     *      larger demand makes the cap bind earlier and the junior mark lower). Returns 0 for a zero-value pool.
     */
    function seniorDemandAtRate(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256 demand)
    {
        (,, demand) = _tvlAndDemand(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD, params, derived);
    }

    /// @dev `poolTvlAtRate` plus the demand at the same rate, sharing one invariant computation.
    function _tvlAndDemand(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        private
        pure
        returns (uint256 tvl, uint256 invariant, uint256 demand)
    {
        uint256[] memory live = liveBalances(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD);
        invariant = invariantRoundDown(live, params, derived);
        int256[] memory prices = new int256[](2);
        prices[0] = int256(WAD);
        prices[1] = int256(WAD);
        tvl = computeEclpTvl(params, derived, invariant, prices);
        if (invariant == 0 || tvl == 0) return (tvl, invariant, 0);
        uint256 spot = GyroECLPMath.calcSpotPrice0in1(live, params, derived, int256(invariant));
        uint256 denom = Math.mulDiv(spot, live[0], WAD, Math.Rounding.Floor) + live[1];
        if (denom == 0) return (tvl, invariant, 0);
        demand = Math.mulDiv(bSeniorRaw, tvl, denom, Math.Rounding.Ceil);
    }

    /**
     * @notice `Vhat(rate)`: the pool TVL with the senior demand capped at the total senior share supply `N` (the
     *         clamp of the Royco Dusk paper, Sections 3.3 and 5.5), in the INTEGRAL form
     *
     *           Vhat(y) = V(0) + integral over [0, y] of min(D(u), N) du,
     *
     *         with `V = poolTvlAtRate` and `D = seniorDemandAtRate`. The cap bounds the valuation's rate sensitivity
     *         by `N`, so a unit step of senior NAV moves `f * Vhat` by at most `f` in the solve loop; demand the curve
     *         quotes beyond the `N` senior shares that exist is phantom and is excluded from the mark.
     * @dev Closed form (`D` is non-increasing in the rate, so the split is unique). With `y_clamp` the highest rate
     *      where `D >= N`:
     *
     *        Vhat(y) = V(0) + N * y                                      for y <= y_clamp
     *        Vhat(y) = V(y) - C,   C = V(y_clamp) - V(0) - N * y_clamp   for y >= y_clamp
     *
     *      and `Vhat(y) = V(y)` exactly where `D < N` at and below `y` (the cap is inactive; in particular for a
     *      concentrated near-par pool at every rate). The integration constant `V(0)`, the value of the quote leg
     *      when the senior is worthless, is kept: the cap discards exactly the demand excess
     *      `integral of (D - N)^+`, never the quote collateral.
     *
     *      WARNING (paper Section 5.5): capping the share count inside the POINT value, `b_q + y * min(D, N)`, is a
     *      DIFFERENT function; its rate sensitivity exceeds `N` wherever the cap binds, which breaks the solve's
     *      monotonicity. Implement only the integral form above.
     *
     *      `y_clamp` is found by bisection on the monotone demand at every call, so this view is heavier than
     *      `poolTvlAtRate` (one demand read at the rate, one at 0, and about 60 more when the cap binds below the
     *      rate). A production kernel can locate `y_clamp` once per solve and reuse it across probes; the per-call
     *      form keeps this library stateless. Explicit roundings favor the senior tranche: the demand rounds up,
     *      `N * y` rounds down, `C` rounds up (floored subtrahend), and `Vhat` is capped at `V`.
     */
    function clampedPoolTvlAtRate(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        uint256 totalSeniorShareSupply,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256 tvlHat, uint256 invariant)
    {
        uint256 n = totalSeniorShareSupply;
        (uint256 v, uint256 inv, uint256 dAtY) = _tvlAndDemand(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD, params, derived);
        invariant = inv;

        if (dAtY >= n) {
            // y <= y_clamp: the cap binds at the probed rate, Vhat = V(0) + N * y (never above V there).
            (uint256 v0,,) = _tvlAndDemand(bQuoteRaw, quoteRateWAD, bSeniorRaw, 0, params, derived);
            tvlHat = v0 + Math.mulDiv(n, seniorRateWAD, WAD, Math.Rounding.Floor);
            if (tvlHat > v) tvlHat = v; // wei-level rounding guard; favors senior
            return (tvlHat, invariant);
        }

        (uint256 v0b,, uint256 d0) = _tvlAndDemand(bQuoteRaw, quoteRateWAD, bSeniorRaw, 0, params, derived);
        if (d0 <= n) {
            // The cap never binds at or below the probed rate: Vhat = V exactly.
            return (v, invariant);
        }

        // D(0) > N > D(y): bisect for y_clamp, the highest rate (wei precision) where the demand is still >= N.
        uint256 lo = 0;
        uint256 hi = seniorRateWAD;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (,, uint256 dMid) = _tvlAndDemand(bQuoteRaw, quoteRateWAD, bSeniorRaw, mid, params, derived);
            if (dMid >= n) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        (uint256 vClamp,,) = _tvlAndDemand(bQuoteRaw, quoteRateWAD, bSeniorRaw, lo, params, derived);

        // C = V(y_clamp) - V(0) - N * y_clamp >= 0 (D >= N on [0, y_clamp]); saturate against wei-level rounding.
        uint256 sub = v0b + Math.mulDiv(n, lo, WAD, Math.Rounding.Floor);
        uint256 c = vClamp > sub ? vClamp - sub : 0;
        tvlHat = v > c ? v - c : 0;
    }

    /**
     * @notice `P_A(rate)` on the capped value: floor( (juniorBpt / bptTotalSupply) * Vhat ). The junior tranche's raw
     *         BPT NAV with the demand cap applied (favors senior). This is the valuation the kernel's solve consumes;
     *         `juniorRawNav` is its uncapped form.
     */
    function juniorRawNavClamped(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        uint256 totalSeniorShareSupply,
        uint256 juniorBpt,
        uint256 bptTotalSupply,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256)
    {
        (uint256 tvlHat,) = clampedPoolTvlAtRate(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD, totalSeniorShareSupply, params, derived);
        return Math.mulDiv(tvlHat, juniorBpt, bptTotalSupply, Math.Rounding.Floor);
    }

    /**
     * @notice The whole-pool fair value of the SENIOR leg at external price 1 = L * yHat(1). Used for the self-support
     *         (phantom) correction V_S. Rounds the per-unit factor toward senior (computed from the round-down
     *         invariant).
     */
    function seniorReserveNavFair(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    )
        internal
        pure
        returns (uint256 seniorFairWhole)
    {
        uint256[] memory live = liveBalances(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD);
        uint256 invariant = invariantRoundDown(live, params, derived);
        // yHat(1) = removePrecision((A^{-1} tauAlpha).y) - (A^{-1} tau(1)).y  (in-range fair senior reserve per unit L).
        IGyroECLPPool.Vector2 memory v1 = GyroECLPMath.mulAinv(params, GyroECLPMath.tau(params, int256(WAD)));
        int256 yHat = _removePrecision(GyroECLPMath.mulAinv(params, derived.tauAlpha).y) - v1.y;
        seniorFairWhole = uint256(yHat).mulDown(invariant);
    }
}
