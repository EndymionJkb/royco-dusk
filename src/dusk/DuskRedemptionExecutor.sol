// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { IRoycoAccountant } from "../interfaces/IRoycoAccountant.sol";
import { SyncedAccountingState } from "../libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../libraries/Units.sol";

import { DuskEclpValuation } from "./DuskEclpValuation.sol";
import { DuskKernel } from "./DuskKernel.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { GyroECLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/GyroECLPMath.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title DuskRedemptionExecutor
 * @notice Reference implementation of the Royco Dusk redemption (withdrawal) recursion: the SECOND fixed point. The
 *         first fixed point is the sync solve `DuskKernel` publishes (`x = F(P_A(x / N))`); this is the outer loop that
 *         arises when a junior pool position is unwound on exit, because the unwind is a remove-liquidity that moves the
 *         pool reserves, which moves the senior rate, which moves the valuation that sized the unwind. It sizes a
 *         redemption so the rate it induces is the rate it is priced at, drawing on the same real primitives the rest of
 *         the path uses. See analysis/convergence/redemption-recursion-robust.md for the design and the proof, and
 *         analysis/convergence/redemption-implementation-test.md for the real-code confirmation.
 *
 * @dev The recursion is governed by one ratio, the pool's senior-value fraction
 *
 *        rho(y) = y * D(y) / V(y) = y * D(y) / (b_q(y) + y * D(y)),
 *
 *      the share of the pool's value carried by its senior leg, with `D` the senior demand and `V` the conservative
 *      fair value (`DuskEclpValuation`). The redemption splits on the kind of remove:
 *
 *        - A PROPORTIONAL remove scales both reserves by a common factor. The marginal price is degree-0 homogeneous in
 *          the reserves, so the rate does not move: there is no recursion and the redemption is exact in one step.
 *        - A SINGLE-ASSET remove (the holder wants out in quote) changes the reserve ratio, so the rate moves and the
 *          operator recurses. The payout is Royco's geometric cleaning series: round `k` delivers the clean quote part
 *          `(1 - rho) * residual` and carries the senior part `rho * residual` to the next round, the clean parts
 *          summing to the entitlement `T` and the residual senior content falling to zero at ratio `rho`.
 *
 *      The recursion converges and terminates whenever `rho` stays uniformly below one across the compositions a single
 *      redemption can reach, which the entitlement ceiling (`previewEntitlement`, the accountant's coverage cap) and the
 *      pool's own remove-liquidity invariant-ratio floor (`GyroECLPMath.MIN_INVARIANT_RATIO`, the per-remove fence) keep
 *      off the all-senior corner; the kernel price band is the safe-reversion backstop for a senior repricing. The only
 *      pool-specific quantity is the numeric `rho_max`; everything else (the cleaning split, the remove sizing) is
 *      pool-agnostic.
 *
 *      This contract is the SIZING (preview) half: it computes the entitlement, the senior-value fraction, and the
 *      single-asset remove, the quantities a redemption is sized from. The EXECUTE half (performing the sized removes
 *      through the Vault, whose before-remove hook re-solves the rate per `DuskRateRefreshHook`, and settling the
 *      `JT_REDEEM` on the accountant) is the integration boundary a full deployment wires on top of these previews. The
 *      kernel and the E-CLP params are immutable wiring, set at construction; there is no governable risk parameter on
 *      this contract.
 */
contract DuskRedemptionExecutor {
    uint256 internal constant WAD = 1e18;

    /// @notice The sync-solve kernel: the first fixed point this recursion calls once per outer step, and the source of
    ///         the published rate, the junior raw NAV `P_A`, and the coverage limits the redemption is capped by.
    DuskKernel public immutable KERNEL;

    /// @notice The Royco accountant the entitlement and the settlement delegate to (read from the kernel at construction
    ///         so there is one source of truth for the wiring).
    IRoycoAccountant public immutable ACCOUNTANT;

    /// @dev The immutable E-CLP parameters, mirroring the kernel's, used for the conservative fair value `V` and the
    ///      demand `D` the senior-value fraction is formed from. Structs cannot be `immutable`, so they are set once in
    ///      the constructor and never changed (the Gyro pool's params are immutable on-chain).
    IGyroECLPPool.EclpParams internal _params;
    IGyroECLPPool.DerivedEclpParams internal _derived;

    error KernelMismatch();

    /**
     * @param kernel The Dusk kernel for this market. Its accountant is adopted as this executor's accountant.
     * @param params_ The E-CLP parameters; MUST match the kernel's (the fair value and the demand must be the same curve
     *        the kernel prices against). Not checkable through the kernel's public surface, so it is a deployment
     *        invariant, not enforced here.
     * @param derived_ The derived E-CLP parameters paired with `params_`.
     */
    constructor(DuskKernel kernel, IGyroECLPPool.EclpParams memory params_, IGyroECLPPool.DerivedEclpParams memory derived_) {
        if (address(kernel) == address(0)) revert KernelMismatch();
        KERNEL = kernel;
        ACCOUNTANT = kernel.ACCOUNTANT();
        _params = params_;
        _derived = derived_;
    }

    /// @notice The E-CLP parameters this executor prices the senior-value fraction against (the kernel's curve).
    function params() external view returns (IGyroECLPPool.EclpParams memory, IGyroECLPPool.DerivedEclpParams memory) {
        return (_params, _derived);
    }

    // ============================================================ the entitlement (coverage ceiling)

    /**
     * @notice The redemption entitlement: the maximum NAV value a junior withdrawal can claim while coverage holds, plus
     *         the junior raw NAV and the junior buffer it is measured from. Solves the rate against the kernel's current
     *         composition, then delegates to the accountant's audited `maxJTWithdrawalGivenCoverage`. A holder's
     *         redemption is `min(its pro-rata claim on jtEff, ceilingT)`.
     * @param stRaw The senior raw NAV the rate is solved against.
     * @param jtClaimOnSt The junior's claim on the senior raw NAV (the cross-tranche part; `0` for a pure pool-asset
     *        withdrawal). With `jtClaimOnJt` it sets the split `K_S` the accountant retains coverage against.
     * @param jtClaimOnJt The junior's claim on its own raw NAV.
     * @return ceilingT The coverage ceiling on the withdrawal (`0` if the solve does not converge).
     * @return jtRaw The junior raw NAV `P_A` at the solved rate (the value the waterfall consumed).
     * @return jtEff The post-waterfall junior buffer the pro-rata claim is taken from.
     */
    function previewEntitlement(
        uint256 stRaw,
        uint256 jtClaimOnSt,
        uint256 jtClaimOnJt
    )
        external
        view
        returns (uint256 ceilingT, uint256 jtRaw, uint256 jtEff)
    {
        DuskKernel.SolveResult memory r = KERNEL.previewSolveDefault(stRaw);
        if (r.status != DuskKernel.SolveStatus.OK) return (0, 0, 0);
        jtRaw = r.jtRaw;
        (NAV_UNIT t,,) =
            ACCOUNTANT.maxJTWithdrawalGivenCoverage(toNAVUnits(stRaw), toNAVUnits(jtRaw), toNAVUnits(jtClaimOnSt), toNAVUnits(jtClaimOnJt));
        ceilingT = toUint256(t);
        SyncedAccountingState memory s = ACCOUNTANT.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
        jtEff = toUint256(s.jtEffectiveNAV);
    }

    // ============================================================ the senior-value fraction rho = y*D/V

    /**
     * @notice The senior-value fraction `rho = y * D / V` (WAD) at a composition and the rate it is priced at, the
     *         contraction ratio of the redemption recursion. `V` is the conservative fair value and `D` the senior
     *         demand, both the real E-CLP valuation. `rho` is strictly below one whenever the pool holds quote
     *         (`b_q > 0`), and approaches one only at the all-senior corner. Returns `V` and `D` alongside so a caller
     *         (or a verifier) can reconstruct the ratio.
     * @dev The rate is supplied by the caller, the kernel's solved rate for the current composition (in production from
     *      the before-remove hook's re-solve, `DuskRateRefreshHook`). Passing the composition explicitly lets the same
     *      formula price the senior-value fraction at any reachable composition the recursion visits, not only the
     *      kernel's current one.
     */
    function seniorValueFraction(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD
    )
        public
        view
        returns (uint256 rhoWad, uint256 value, uint256 demand)
    {
        (value,) = DuskEclpValuation.poolTvlAtRate(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD, _params, _derived);
        demand = DuskEclpValuation.seniorDemandAtRate(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD, _params, _derived);
        // rho = (y*D/WAD)/V = mulDiv(y, D, V) in WAD; equals the senior leg's value over the total pool value.
        rhoWad = value == 0 ? 0 : Math.mulDiv(seniorRateWAD, demand, value);
    }

    // ============================================================ the cleaning series and the single-asset remove

    /**
     * @notice One round of the single-asset cleaning series: deliver the clean quote part `(1 - rho) * residual` and
     *         carry the senior part `rho * residual` to the next round. The clean part is floored, so the holder is
     *         never paid more than its share this round and the residual rounds toward the part still held by the pool,
     *         the senior-favoring direction the accountant's settlement also applies. Summed over rounds the clean parts
     *         deliver the entitlement; the residual `rho^k * residual` falls to zero.
     */
    function cleaningRound(uint256 rhoWad, uint256 residual) public pure returns (uint256 clean, uint256 newResidual) {
        clean = Math.mulDiv(WAD - rhoWad, residual, WAD); // floor favors senior
        newResidual = residual - clean; // == ceil(rho * residual)
    }

    /**
     * @notice The reserve move of a single-asset quote remove of `deltaQuoteRaw`: the quote leg drops, the senior leg is
     *         unchanged. This is the non-proportional remove that moves the rate and drives the recursion. Saturates at
     *         zero (the all-senior corner); a production caller fences the size with `singleRemoveInvariantRatioWad`
     *         below before performing the remove.
     */
    function singleAssetRemoveQuote(uint256 bQuoteRaw, uint256 deltaQuoteRaw) public pure returns (uint256 newBQuoteRaw) {
        newBQuoteRaw = bQuoteRaw > deltaQuoteRaw ? bQuoteRaw - deltaQuoteRaw : 0;
    }

    // ============================================================ the per-remove invariant-ratio fence

    /// @notice The pool's minimum invariant ratio (WAD): the floor a single remove may not shrink the invariant below,
    ///         the real `GyroECLPMath.MIN_INVARIANT_RATIO`. A single quote remove whose ratio falls below this is
    ///         rejected by the Vault, which fences a single remove off the all-senior corner at `rho < 1`.
    function minInvariantRatioWad() public pure returns (uint256) {
        return GyroECLPMath.MIN_INVARIANT_RATIO;
    }

    /**
     * @notice The invariant ratio `L(after) / L(before)` (WAD) of a single quote remove of `deltaQuoteRaw` at the given
     *         rate, from the real E-CLP invariant. A production caller compares it to `minInvariantRatioWad()` to size a
     *         single remove within the pool's floor (a larger redemption is delivered in several fenced removes, the
     *         cleaning series). Returns `0` if the prior invariant is zero.
     */
    function singleRemoveInvariantRatioWad(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 seniorRateWAD,
        uint256 deltaQuoteRaw
    )
        external
        view
        returns (uint256 ratioWad)
    {
        uint256[] memory before = DuskEclpValuation.liveBalances(bQuoteRaw, quoteRateWAD, bSeniorRaw, seniorRateWAD);
        uint256 lBefore = DuskEclpValuation.invariantRoundDown(before, _params, _derived);
        if (lBefore == 0) return 0;
        uint256[] memory after_ =
            DuskEclpValuation.liveBalances(singleAssetRemoveQuote(bQuoteRaw, deltaQuoteRaw), quoteRateWAD, bSeniorRaw, seniorRateWAD);
        uint256 lAfter = DuskEclpValuation.invariantRoundDown(after_, _params, _derived);
        ratioWad = Math.mulDiv(lAfter, WAD, lBefore);
    }
}
