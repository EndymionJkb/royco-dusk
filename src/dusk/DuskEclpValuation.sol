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
 * @notice Design A junior-BPT valuation `P_A(rate)` built on the REAL Balancer V3 Gyro E-CLP math (the pinned
 *         `lib/balancer-v3-monorepo` submodule), called directly.
 *
 * @dev Design A pricing chain (the senior share token is a Balancer WITH_RATE token, the Dusk kernel is its rate
 *      provider, and the senior rate enters the Gyro E-CLP invariant through the Vault's token-rate scaling):
 *
 *        liveBalances = [ b_q_raw * q_rate , b_s_raw * seniorRate ]      (toScaled18ApplyRateRoundDown == mulDown)
 *        L            = computeInvariant(liveBalances, ROUND_DOWN)        (GyroECLPPool: currentInvariant - err)
 *        TVL          = EclpLPOracle._computeEclpTvl(params, L, prices=[1,1])   (= g(1) * L, in-range branch)
 *        P_A(rate)    = floor( juniorBpt / bptTotalSupply * TVL )         (junior's pro-rata BPT claim, floored)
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

    // --------------------------------------------------------------------- Design A wrappers

    /**
     * @notice Live (scaled18) balances after rate scaling. token0 = quote, token1 = senior share. Rounds down
     *         (mulDown), matching Balancer ScalingHelpers.toScaled18ApplyRateRoundDown for 18-decimal tokens.
     */
    function liveBalances(uint256 bQuoteRaw, uint256 quoteRateWAD, uint256 bSeniorRaw, uint256 seniorRateWAD) internal pure returns (uint256[] memory live) {
        live = new uint256[](2);
        live[0] = bQuoteRaw.mulDown(quoteRateWAD);
        live[1] = bSeniorRaw.mulDown(seniorRateWAD);
    }

    /// @notice The full-pool fair TVL at external prices [1,1] and the given senior rate (Design A).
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

    /// @notice `P_A(rate)` = floor( (juniorBpt / bptTotalSupply) * TVL ): the junior tranche's raw BPT NAV (favors senior).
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
