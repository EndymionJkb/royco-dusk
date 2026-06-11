// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { IRoycoAccountant } from "../interfaces/IRoycoAccountant.sol";
import { SyncedAccountingState } from "../libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../libraries/Units.sol";

import { DuskCoverageLib } from "./DuskCoverageLib.sol";
import { DuskEclpValuation } from "./DuskEclpValuation.sol";
import { DuskLiveCompositionLib } from "./DuskLiveCompositionLib.sol";
import { IDuskPoolStateSource } from "./interfaces/IDuskPoolStateSource.sol";
import { IRateProvider } from "./interfaces/IRateProvider.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { AccessManaged } from "@openzeppelin/contracts/access/manager/AccessManaged.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title DuskKernel
 * @notice Reference implementation of the Royco Dusk senior-rate path.
 *
 * The senior tranche share token is a Balancer V3 WITH_RATE token, and this kernel is its rate provider. The design:
 *
 *   1. SYNC/REFRESH (`sync`): solves the NAV fixed point `x = F(P_A(x / N))` by integer bisection and writes the solved
 *      senior rate to a cache. `F` is the REAL Royco waterfall (`RoycoAccountant.previewSyncTrancheAccounting(...)`)
 *      and `P_A` is the REAL Gyro E-CLP fair value (`DuskEclpValuation`) with the senior demand capped at the supply
 *      `N` (the integral-form clamp; see `DuskEclpValuation.clampedPoolTvlAtRate`). The cache holds the result of an
 *      in-transaction solve, NOT a value carried over from an earlier transaction: production drives `sync` from the
 *      before-swap / before-add / before-remove hooks (`DuskRateRefreshHook`) against a LIVE senior NAV, so the rate
 *      the operation consumes is solved in that operation's own transaction. A rate carried over from an earlier
 *      transaction would be a stale price feed and a way to drain the pool. See `DuskRateRefreshHook`.
 *   2. `getRate()`: a cheap, NON-reentrant storage read returning the cached rate. It does NOT solve, and does NOT
 *      call the accountant, the ECLP oracle, or any Balancer Vault live-balance / rate function. It reverts only
 *      when UNINITIALIZED (and on the re-entrancy sentinel); it must NOT revert on staleness, because the Vault reads
 *      it once BEFORE the before-hook runs (the hook's solve, not `getRate`, is where the operation reverts).
 *   3. The senior rate enters the junior BPT value EXACTLY ONCE: through token-rate scaling -> live balances ->
 *      invariant. The external ECLP price ratio stays [1, 1].
 *   4. Solvency checks use the accountant's post-waterfall `JT_EFFECTIVE_NAV` directly. NAV conservation already removes
 *      the internal self-supported coverage from that buffer (it marks the junior's in-pool senior shares at the raw
 *      backing rate), so there is NO phantom subtraction; `V_S` is surfaced as a diagnostic only. The rate is solved
 *      and published from the full `P_A`. See `previewCoverage`.
 *   5. The solver reverts rather than returning a bad rate. The bracket is the pool-supported price range
 *      `[N/beta, N/alpha]`, NOT an economic bound: a large senior loss can push the correct rate outside it. The solve
 *      requires a sign change across the bracket and reverts on no straddle, non-convergence, or residual over
 *      tolerance; it never returns a boundary value and never reuses the previous cached rate. A configurable loop-gain
 *      ceiling (`_maxLoopGainWad`, conservative `f * phi`) additionally reverts on the degenerate corner the sign
 *      change cannot catch. See `previewSolve` and `loopGainWad`.
 *
 * `N` is the total senior share supply (including protocol-fee shares, matching `RoycoVaultTranche.convertToAssets`),
 * with NO `+1` virtual share, so `getRate() == solvedSeniorEffectiveNAV * WAD / N == convertToAssets(WAD).nav`.
 *
 * Production hardening in this pass:
 *
 *   - Solve-time raw balances. When a pool-state source is set (`setPoolStateSource`), `sync` refreshes the dynamic
 *     pool composition (raw balances, BPT amounts, `N`) from it BEFORE solving, so the rate is solved against current
 *     pool state, not stale config. The source must read RAW, non-rate-recursive Vault getters (see
 *     `IDuskPoolStateSource`). With no source set, the kernel solves from the configured composition (the original
 *     reference behavior, used by the in-process test harness). The E-CLP params stay immutable.
 *   - Governance. Risk parameters and wiring (`_maxLoopGainWad`, the pool-state source, the rate-refresh hook, the par
 *     bootstrap) are governed by the OpenZeppelin `AccessManager` authority (`restricted`), matching `RoycoAccountant` /
 *     `RoycoKernel`. `sync` is callable only by the registered rate-refresh hook or an authorized caller
 *     (`onlyRateUpdater`), so an attacker cannot publish a rate from an arbitrary `stRaw`.
 *   - Bootstrap. `getRate()` reverts until the rate is initialized; `initializeRateAtPar()` seeds the par rate once so
 *     `vault.initialize` (which loads `getRate()` before any hook) succeeds. The first post-initialization operation's
 *     before-hook replaces par with the solved rate.
 *
 * A production kernel additionally implements the full `IRoycoKernel` surface, wiring `_getJuniorTrancheRawNAV()` to
 * `previewJuniorRawNav(getRate())`.
 */
contract DuskKernel is IRateProvider, AccessManaged {
    uint256 internal constant WAD = 1e18;
    uint256 public constant MAX_ITER = 256;
    uint256 public constant DEFAULT_TOL = 1e9;

    enum SolveStatus {
        OK,
        NO_SIGN_CHANGE,
        MAX_ITER_NO_CONVERGE,
        RESIDUAL_EXCEEDS_TOL
    }

    struct PoolConfig {
        uint256 bQuoteRaw; // raw quote balance (token0), share/asset-wei
        uint256 quoteRateWAD; // quote token rate (WAD); 1e18 if STANDARD
        uint256 bSeniorRaw; // raw senior-share balance (token1), share-wei
        uint256 juniorBpt; // junior tranche's BPT holding
        uint256 bptTotalSupply; // pool BPT total supply
        uint256 totalSeniorShareSupply; // N: total senior share supply incl. protocol-fee shares
    }

    struct SolveResult {
        uint256 solvedStEff; // x* (senior effective NAV at the fixed point)
        uint256 seniorRateWAD; // x* * WAD / N (the rate getRate() will publish)
        uint256 jtRaw; // P_A(x*/N), the FULL junior NAV used for the rate
        uint256 iterations;
        int256 residual; // E(x*) = F(P_A(x*/N)) - x*
        SolveStatus status;
    }

    /// @notice Coverage verdict for a given senior raw NAV, plus the diagnostic self-support value.
    struct CoverageView {
        SolveStatus status;
        uint256 solvedStEff;
        uint256 seniorRateWAD;
        uint256 jtRaw; // FULL P_A(y*): solves/publishes the rate and is the value the waterfall consumes
        uint256 jtEff; // junior loss-absorption buffer from the waterfall (NAV conservation: stRaw + jtRaw - stEff)
        uint256 utilizationWAD; // accountant's utilization using jtEff (the coverage measure)
        bool coverageSatisfied; // utilizationWAD <= WAD (the coverage verdict)
        uint256 vS; // DIAGNOSTIC ONLY: self-supported value in jtRaw; already cancelled in jtEff; NOT a check input
    }

    /// @notice DIAGNOSTIC-ONLY readout of live vs fair composition. Affects nothing; see `previewLiveComposition`.
    struct LiveCompositionView {
        SolveStatus status;
        uint256 seniorRateWAD; // solved y*
        DuskLiveCompositionLib.Composition comp; // jtRawFair, fair reserves, realizable-stable floor, jtLiveExt
    }

    IRoycoAccountant public immutable ACCOUNTANT;

    PoolConfig internal _cfg;
    IGyroECLPPool.EclpParams internal _params;
    IGyroECLPPool.DerivedEclpParams internal _derived;

    uint256 internal _cachedSeniorRateWAD;
    bool internal _rateInitialized;
    bool internal _solving; // reentrancy sentinel: getRate() must never be read mid-solve
    SolveResult internal _lastSolve;

    /**
     * @notice Source of the CURRENT raw pool composition, read at solve time. When zero, the kernel solves from the
     *         configured composition (the reference / test-harness path). When set, `sync` refreshes the dynamic config
     *         fields from it before every solve so the rate reflects current pool state. See `IDuskPoolStateSource`.
     */
    IDuskPoolStateSource internal _poolStateSource;

    /**
     * @notice The Balancer rate-refresh hook permitted to drive `sync` (alongside the AccessManager authority). The
     *         hook reads the live senior NAV and re-solves in every rate-consuming operation; restricting `sync` to it
     *         prevents anyone else from publishing a rate from an arbitrary `stRaw`. See `DuskRateRefreshHook`.
     */
    address internal _rateRefreshHook;

    /**
     * @notice Loop-gain ceiling (WAD): the publish path reverts when `loopGainWad() >= _maxLoopGainWad`.
     * @dev The sign-change bracket guarantees a root EXISTS but not that the iteration map `T(x) = F(P_A(x/N))` is a
     *      contraction with a UNIQUE root. That needs the loop gain `g < 1`. At equilibrium `g(1) = f * phi` with
     *      `f = juniorBpt / bptTotalSupply` and `phi = bSeniorRaw / N`, and `g` rises above `f * phi` at the low-rate
     *      end of a wide bracket (the spot-price amplification `m(p) > 1`). `loopGainWad()` returns the conservative
     *      lower bound `f * phi`; `_maxLoopGainWad` is the configurable ceiling. The EXACT production threshold (the
     *      margin below WAD that absorbs the `m(p)` amplification, and any hard cap on `f` and the in-pool senior
     *      fraction) is a ROYCO RISK PARAMETER. Default WAD only rejects the exact `f = phi = 1` corner; markets that
     *      allow a wide bracket with the junior owning nearly all BPT must set it below WAD with margin.
     */
    uint256 internal _maxLoopGainWad;

    event RateSynced(uint256 seniorRateWAD, uint256 solvedStEff, uint256 jtRaw, uint256 iterations, int256 residual);
    event MaxLoopGainSet(uint256 maxLoopGainWad);
    event PoolStateSourceSet(address indexed poolStateSource);
    event RateRefreshHookSet(address indexed rateRefreshHook);
    event RateInitializedAtPar(uint256 seniorRateWAD);

    error RateNotInitialized();
    error GetRateReentered();
    error SolveFailed(SolveStatus status);
    /// @notice Reverts when the conservative loop gain `f * phi` reaches the configured ceiling (degenerate config).
    error LoopGainExceeded(uint256 loopGainWad, uint256 maxLoopGainWad);
    /// @notice Reverts when the solve is attempted with zero senior share supply (`N == 0`); the rate is undefined.
    error NoSeniorSupply();
    /// @notice `maxLoopGainWad` must be nonzero; `0` would reject every config (and is nonsensical as a ceiling).
    error InvalidMaxLoopGain();
    /// @notice The par bootstrap is one-time; it cannot overwrite an already-initialized (bootstrapped or solved) rate.
    error RateAlreadyInitialized();

    /**
     * @param authority The OpenZeppelin `AccessManager` that guards the `restricted` setters and the bootstrap, matching
     *        the Royco production access-control pattern (`RoycoAccountant` / `RoycoKernel`). Must be a valid
     *        AccessManager; a non-contract authority bricks the `restricted` paths.
     */
    constructor(
        address accountant,
        PoolConfig memory cfg,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived,
        address authority
    )
        AccessManaged(authority)
    {
        ACCOUNTANT = IRoycoAccountant(accountant);
        _cfg = cfg;
        _params = params;
        _derived = derived;
        // Default ceiling: reject only the exact `f = phi = 1` degenerate corner. Production must tighten this with
        // margin per market (see `_maxLoopGainWad`). This is the loosest defensible default, not a recommended value.
        _maxLoopGainWad = WAD;
    }

    // ============================================================ getRate(): cached, non-re-entrant read

    /**
     * @inheritdoc IRateProvider
     * @dev Cheap SLOAD only. Reverts if a solve is in progress (sentinel) or if the rate is UNINITIALIZED. It NEVER
     *      computes a rate on the fly, so it cannot re-enter the accountant / oracle / Vault, and it does NOT revert
     *      on staleness: the Vault reads it once before the before-hook runs, and the hook's solve (not `getRate`) is
     *      where the operation reverts. "Uninitialized" means neither bootstrapped nor solved; see `initializeRateAtPar`
     *      for why the bootstrap is required before `vault.initialize`.
     */
    function getRate() external view override(IRateProvider) returns (uint256) {
        if (_solving) revert GetRateReentered();
        if (!_rateInitialized) revert RateNotInitialized();
        return _cachedSeniorRateWAD;
    }

    function rateInitialized() external view returns (bool) {
        return _rateInitialized;
    }

    function lastSolve() external view returns (SolveResult memory) {
        return _lastSolve;
    }

    function config() external view returns (PoolConfig memory) {
        return _cfg;
    }

    /// @notice The pool-state source the solve refreshes from (zero => solve from the configured composition).
    function poolStateSource() external view returns (address) {
        return address(_poolStateSource);
    }

    /// @notice The rate-refresh hook permitted to drive `sync` (alongside the AccessManager authority).
    function rateRefreshHook() external view returns (address) {
        return _rateRefreshHook;
    }

    // ============================================================ bootstrap (par seed before pool initialization)

    /**
     * @notice Publish the par rate (`WAD`) ONCE, before the pool is initialized, so the Vault's first rate load
     *         succeeds. Restricted to governance and one-time.
     * @dev The bootstrap deadlock this resolves: `vault.initialize(pool)` loads `getRate()` UNCONDITIONALLY, before any
     *      hook, so an uninitialized `getRate()` reverts pool initialization. Seeding par breaks it: at a fresh market
     *      there is no senior loss yet, so par is the correct rate; the first post-initialization operation's
     *      before-hook then re-solves the true rate against the live senior NAV. This cannot overwrite an
     *      already-initialized rate (it is for the pre-activation window only). Deployment order: deploy kernel ->
     *      `initializeRateAtPar` -> register pool with the hook -> `vault.initialize` -> operate.
     */
    function initializeRateAtPar() external restricted {
        if (_rateInitialized) revert RateAlreadyInitialized();
        _cachedSeniorRateWAD = WAD;
        _rateInitialized = true;
        emit RateInitializedAtPar(WAD);
    }

    // ============================================================ loop-gain guard (conditioning of the solve)

    /// @notice The configured loop-gain ceiling (WAD). The publish path reverts at `loopGainWad() >= this`.
    function maxLoopGainWad() external view returns (uint256) {
        return _maxLoopGainWad;
    }

    /**
     * @notice Conservative loop gain `g(1) = f * phi` (WAD): `f = juniorBpt / bptTotalSupply`, `phi = bSeniorRaw / N`.
     * @dev This is a LOWER bound on the true max loop gain over the bracket: `g(y)` rises above `f * phi` toward the
     *      low-rate end. It is the cheap conservative proxy the design doc recommends over an exact per-endpoint `g`
     *      evaluation. A production kernel may instead check `g < 1` at the bracket endpoints; this reference uses
     *      `f * phi` so the guard is one multiply, with the margin to WAD carrying the `m(p)` amplification.
     */
    function loopGainWad() public view returns (uint256) {
        if (_cfg.bptTotalSupply == 0 || _cfg.totalSeniorShareSupply == 0) return 0;
        uint256 fWad = Math.mulDiv(_cfg.juniorBpt, WAD, _cfg.bptTotalSupply, Math.Rounding.Ceil); // f in WAD
        return Math.mulDiv(fWad, _cfg.bSeniorRaw, _cfg.totalSeniorShareSupply, Math.Rounding.Ceil); // f * phi in WAD
    }

    /// @notice True when the configured loop gain is below the ceiling (the solve is in the contraction regime).
    function loopGainOk() public view returns (bool) {
        return loopGainWad() < _maxLoopGainWad;
    }

    /**
     * @notice Set the loop-gain ceiling (WAD). Restricted to governance (`restricted`); a market risk parameter.
     * @dev Validation: reverts on `0` (a zero ceiling rejects every config). Values in `(0, WAD]` are meaningful, since
     *      `loopGainWad()` is `f * phi` with `f, phi in [0, 1]` so it never exceeds `WAD`; a tighter ceiling adds margin
     *      for the `m(p)` amplification the proxy omits. A value `> WAD` is accepted but DISABLES the guard (the proxy
     *      can never reach it) and must be a deliberate, documented choice. There is no automatic margin: production
     *      must choose the margin below `WAD` per market (see `_maxLoopGainWad`).
     */
    function setMaxLoopGainWad(uint256 v) external restricted {
        if (v == 0) revert InvalidMaxLoopGain();
        _maxLoopGainWad = v;
        emit MaxLoopGainSet(v);
    }

    // ============================================================ governance wiring (pool-state source, hook, access)

    /**
     * @notice The set of callers allowed to drive `sync`: the registered rate-refresh hook, or any caller the
     *         AccessManager authority authorizes for this selector (e.g. the admin / a keeper role).
     * @dev Restricting `sync` matters because it accepts `stRaw`: an unrestricted `sync` would let anyone publish a rate
     *      from a fabricated senior NAV. The hook reads the live NAV source and is the normal production caller; the
     *      authority path keeps the reference / tests (and an emergency keeper) able to drive a solve. The hook
     *      short-circuit avoids per-pool AccessManager role plumbing for the common path.
     */
    modifier onlyRateUpdater() {
        if (msg.sender != _rateRefreshHook) {
            _checkCanCall(msg.sender, msg.data); // reverts (AccessManagedUnauthorized) unless the authority allows it
        }
        _;
    }

    /**
     * @notice Set the pool-state source the solve refreshes from. Restricted to governance. Zero disables the refresh (the
     *         kernel then solves from the configured composition). The source MUST use raw, non-rate-recursive reads.
     */
    function setPoolStateSource(IDuskPoolStateSource source) external restricted {
        _poolStateSource = source;
        emit PoolStateSourceSet(address(source));
    }

    /// @notice Set the rate-refresh hook permitted to drive `sync`. Restricted to governance.
    function setRateRefreshHook(address hook) external restricted {
        _rateRefreshHook = hook;
        emit RateRefreshHookSet(hook);
    }

    /**
     * @notice Refresh the dynamic config fields from the pool-state source (raw balances, BPT amounts, `N`). No-op when
     *         no source is set. Called at the start of every `sync` so the solve and the loop-gain guard see current
     *         state.
     */
    function _refreshConfigFromSource() internal {
        if (address(_poolStateSource) == address(0)) return;
        IDuskPoolStateSource.DuskPoolState memory s = _poolStateSource.getDuskPoolState();
        _cfg.bQuoteRaw = s.bQuoteRaw;
        _cfg.quoteRateWAD = s.quoteRateWAD;
        _cfg.bSeniorRaw = s.bSeniorRaw;
        _cfg.juniorBpt = s.juniorBpt;
        _cfg.bptTotalSupply = s.bptTotalSupply;
        _cfg.totalSeniorShareSupply = s.totalSeniorShareSupply;
    }

    // ============================================================ P_A and the fixed-point map

    /**
     * @notice `P_A(rate)`: the junior tranche raw BPT NAV at the given senior rate (real Gyro fair value), with the
     *         senior demand capped at the supply `N` in the integral form (the clamp; see
     *         `DuskEclpValuation.clampedPoolTvlAtRate`). `N` is the same `totalSeniorShareSupply` the solve divides by
     *         in `residualAt`, frozen for the duration of a sync by `_refreshConfigFromSource`.
     */
    function previewJuniorRawNav(uint256 seniorRateWAD) public view returns (uint256) {
        return DuskEclpValuation.juniorRawNavClamped(
            _cfg.bQuoteRaw,
            _cfg.quoteRateWAD,
            _cfg.bSeniorRaw,
            seniorRateWAD,
            _cfg.totalSeniorShareSupply,
            _cfg.juniorBpt,
            _cfg.bptTotalSupply,
            _params,
            _derived
        );
    }

    /// @notice The full-pool fair value of the senior leg at external price 1 (= L * yHat(1)); used for V_S.
    function previewSeniorReserveNavFair(uint256 seniorRateWAD) public view returns (uint256) {
        return DuskEclpValuation.seniorReserveNavFair(_cfg.bQuoteRaw, _cfg.quoteRateWAD, _cfg.bSeniorRaw, seniorRateWAD, _params, _derived);
    }

    /// @notice F(jtRaw) = the real Royco waterfall's senior effective NAV for a fixed senior raw NAV.
    function waterfallStEff(uint256 stRaw, uint256 jtRaw) public view returns (uint256) {
        SyncedAccountingState memory s = ACCOUNTANT.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(jtRaw));
        return toUint256(s.stEffectiveNAV);
    }

    /**
     * @notice E(x) = F(P_A(x / N)) - x. Strictly decreasing in valid states (monotonicity proof), so a sign change
     *         brackets a single root in the contraction regime the loop-gain guard enforces
     *         (`loopGainWad() < maxLoopGainWad`).
     */
    function residualAt(uint256 stRaw, uint256 x) public view returns (int256) {
        uint256 rate = Math.mulDiv(x, WAD, _cfg.totalSeniorShareSupply, Math.Rounding.Floor);
        uint256 jtRaw = previewJuniorRawNav(rate);
        uint256 stEff = waterfallStEff(stRaw, jtRaw);
        return int256(stEff) - int256(x);
    }

    // ============================================================ fixed-point solver (integer bisection)

    /**
     * @notice The pool-supported OPERATING bracket `[N/beta, N/alpha]` mapped into `x = stEff` space:
     *         `[mulDiv(N, WAD, beta), mulDiv(N, WAD, alpha)]`.
     * @dev This is the set of senior rates the in-range E-CLP can represent, NOT a proven economic bound: a large
     *      enough senior loss can put the correct rate below `1/beta`, outside the band. When that happens the solve
     *      finds no sign change and reverts (`previewSolve` -> `NO_SIGN_CHANGE`, `sync` reverts); it never returns a
     *      boundary value. Band width is a deliberate product choice (how much senior repricing the pool accommodates
     *      before reverting).
     */
    function defaultBracket() public view returns (uint256 loX, uint256 hiX) {
        uint256 n = _cfg.totalSeniorShareSupply;
        loX = Math.mulDiv(n, WAD, uint256(_params.beta), Math.Rounding.Floor);
        hiX = Math.mulDiv(n, WAD, uint256(_params.alpha), Math.Rounding.Ceil);
    }

    /**
     * @notice Solve E(x)=0 by integer bisection. Pure view: computes but does NOT cache.
     * @dev Guards that revert: (1) require a sign change across [loX, hiX]; (2) cap iterations; (3) require the final
     *      residual within `tol`. On any failure the returned status is non-OK and no rate is published.
     */
    function previewSolve(uint256 stRaw, uint256 loX, uint256 hiX, uint256 tol, uint256 maxIter) public view returns (SolveResult memory r) {
        if (maxIter > MAX_ITER) maxIter = MAX_ITER;
        int256 eLo = residualAt(stRaw, loX);
        int256 eHi = residualAt(stRaw, hiX);

        // E is decreasing: a valid bracket has E(lo) >= 0 >= E(hi). Reject anything else (revert).
        if (!((eLo >= 0 && eHi <= 0))) {
            r.status = SolveStatus.NO_SIGN_CHANGE;
            return r;
        }

        uint256 lo = loX;
        uint256 hi = hiX;
        uint256 it;
        while (hi - lo > tol && it < maxIter) {
            uint256 mid = lo + (hi - lo) / 2;
            int256 eMid = residualAt(stRaw, mid);
            if (eMid == 0) {
                lo = mid;
                hi = mid;
                break;
            }
            // Keep the half that still straddles the root (E decreasing => E>0 on the low side).
            if (eMid > 0) {
                lo = mid;
            } else {
                hi = mid;
            }
            unchecked {
                ++it;
            }
        }

        uint256 root = lo + (hi - lo) / 2;
        int256 res = residualAt(stRaw, root);
        r.solvedStEff = root;
        r.seniorRateWAD = Math.mulDiv(root, WAD, _cfg.totalSeniorShareSupply, Math.Rounding.Floor);
        r.jtRaw = previewJuniorRawNav(r.seniorRateWAD);
        r.iterations = it;
        r.residual = res;

        uint256 absRes = res >= 0 ? uint256(res) : uint256(-res);
        if (absRes <= tol) {
            r.status = SolveStatus.OK;
        } else if (it >= maxIter) {
            r.status = SolveStatus.MAX_ITER_NO_CONVERGE;
        } else {
            r.status = SolveStatus.RESIDUAL_EXCEEDS_TOL;
        }
    }

    /// @notice Convenience solve with the default bracket and tolerance.
    function previewSolveDefault(uint256 stRaw) public view returns (SolveResult memory r) {
        (uint256 loX, uint256 hiX) = defaultBracket();
        return previewSolve(stRaw, loX, hiX, DEFAULT_TOL, MAX_ITER);
    }

    // ============================================================ sync/update: refresh, solve, then cache

    /**
     * @notice Solve the fixed point against the CURRENT pool state and CACHE the senior rate, with a caller-supplied
     *         bracket. Restricted to the rate-refresh hook / authority. Reverts if the solve does not converge, so a
     *         stale/unverified rate is never published.
     * @dev Refreshes the dynamic config from the pool-state source (if set) before solving. With a source set, an
     *      explicit bracket here is the caller's responsibility to match the refreshed `N`; the hook uses `syncDefault`,
     *      which derives the bracket from the refreshed `N`.
     */
    function sync(uint256 stRaw, uint256 loX, uint256 hiX, uint256 tol, uint256 maxIter) public onlyRateUpdater returns (SolveResult memory r) {
        _refreshConfigFromSource();
        return _sync(stRaw, loX, hiX, tol, maxIter);
    }

    /**
     * @notice Sync with the default (pool-supported) bracket and tolerance. The production hook path; the bracket is
     *         derived from the refreshed `N` so it tracks current pool state. Restricted to the rate-refresh hook /
     *         authority.
     */
    function syncDefault(uint256 stRaw) external onlyRateUpdater returns (SolveResult memory r) {
        _refreshConfigFromSource();
        (uint256 loX, uint256 hiX) = defaultBracket();
        return _sync(stRaw, loX, hiX, DEFAULT_TOL, MAX_ITER);
    }

    /**
     * @notice Guard, solve, and cache against the (already refreshed) config. No access control or refresh here; the
     *         external `sync` / `syncDefault` entrypoints own both.
     * @dev Revert order: (1) `N == 0` is undefined, revert `NoSeniorSupply`; (2) the loop-gain guard rejects a
     *      degenerate config whose contraction/uniqueness the sign change cannot guarantee; (3) the solve must return
     *      `OK` (sign change, converged, residual within tolerance) or `sync` reverts and the cache is left untouched.
     */
    function _sync(uint256 stRaw, uint256 loX, uint256 hiX, uint256 tol, uint256 maxIter) internal returns (SolveResult memory r) {
        if (_cfg.totalSeniorShareSupply == 0) revert NoSeniorSupply();

        uint256 g = loopGainWad();
        if (g >= _maxLoopGainWad) revert LoopGainExceeded(g, _maxLoopGainWad);

        _solving = true;
        r = previewSolve(stRaw, loX, hiX, tol, maxIter);
        _solving = false;

        if (r.status != SolveStatus.OK) revert SolveFailed(r.status);

        _cachedSeniorRateWAD = r.seniorRateWAD;
        _rateInitialized = true;
        _lastSolve = r;
        emit RateSynced(r.seniorRateWAD, r.solvedStEff, r.jtRaw, r.iterations, r.residual);
    }

    // ============================================================ solvency checks (post-waterfall JT_EFFECTIVE_NAV)

    /**
     * @notice Coverage view for `stRaw`. Solves the fixed point with the FULL `P_A`, then takes the coverage verdict
     *         from the accountant's post-waterfall `JT_EFFECTIVE_NAV`. NAV conservation already removes internal
     *         self-support from that buffer, so there is no phantom subtraction. `vS` is surfaced as a DIAGNOSTIC only;
     *         it is NOT an input to any check.
     */
    function previewCoverage(uint256 stRaw) public view returns (CoverageView memory v) {
        SolveResult memory r = previewSolveDefault(stRaw);
        v.status = r.status;
        if (r.status != SolveStatus.OK) return v;
        v.solvedStEff = r.solvedStEff;
        v.seniorRateWAD = r.seniorRateWAD;
        v.jtRaw = r.jtRaw;

        SyncedAccountingState memory s = ACCOUNTANT.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(r.jtRaw));
        v.jtEff = toUint256(s.jtEffectiveNAV);
        v.utilizationWAD = s.utilizationWAD;
        v.coverageSatisfied = s.utilizationWAD <= WAD;

        // DIAGNOSTIC ONLY: V_S measures the self-supported part of the FULL P_A. NAV conservation already cancels it
        // inside jtEff, so it is NOT subtracted from the verdict above.
        v.vS = DuskCoverageLib.phantomVS(previewSeniorReserveNavFair(r.seniorRateWAD), _cfg.juniorBpt, _cfg.bptTotalSupply, r.solvedStEff, stRaw);
    }

    /**
     * @notice Max senior deposit that keeps coverage satisfied. Solves the rate, then delegates to the accountant's
     *         audited limit, which uses the post-waterfall `JT_EFFECTIVE_NAV` (no phantom subtraction).
     */
    function maxSeniorDeposit(uint256 stRaw) external view returns (uint256) {
        SolveResult memory r = previewSolveDefault(stRaw);
        if (r.status != SolveStatus.OK) return 0;
        return toUint256(ACCOUNTANT.maxSTDepositGivenCoverage(toNAVUnits(stRaw), toNAVUnits(r.jtRaw)));
    }

    /**
     * @notice Max junior withdrawal that keeps coverage satisfied. Solves the rate, then delegates to the accountant's
     *         audited limit, which uses the post-waterfall `JT_EFFECTIVE_NAV` (no phantom subtraction).
     */
    function maxJuniorWithdraw(uint256 stRaw, uint256 jtClaimOnSt, uint256 jtClaimOnJt) external view returns (uint256) {
        SolveResult memory r = previewSolveDefault(stRaw);
        if (r.status != SolveStatus.OK) return 0;
        (NAV_UNIT totalNAVClaimable,,) =
            ACCOUNTANT.maxJTWithdrawalGivenCoverage(toNAVUnits(stRaw), toNAVUnits(r.jtRaw), toNAVUnits(jtClaimOnSt), toNAVUnits(jtClaimOnJt));
        return toUint256(totalNAVClaimable);
    }

    // ============================================================ live-composition diagnostics (read-only, no checks)

    /**
     * @notice DIAGNOSTIC: the junior buffer's fair vs live composition, to MEASURE the realizable-stable gap.
     * @dev Affects nothing. The coverage, utilization, and max checks above keep using the post-waterfall
     *      `JT_EFFECTIVE_NAV`; this view never feeds a live balance into a valuation, a check, or the solve. The design
     *      handles live composition with `beta` (a risk parameter) and rejects an instantaneous `min(fair, live)` cap,
     *      so this reference exposes the numbers a market needs to calibrate `beta` (or an OPTIONAL time-weighted status)
     *      but feeds into no check. `jtRawFair` (== JT_live_raw) barely differs from `jtLiveExt`, while `liveQuoteFloor`
     *      (the realizable stable now) can be far below `fairQuoteReserve`: that gap is the realizability concern, and
     *      only `beta` reaches it.
     */
    function previewLiveComposition(uint256 stRaw) external view returns (LiveCompositionView memory v) {
        SolveResult memory r = previewSolveDefault(stRaw);
        v.status = r.status;
        if (r.status != SolveStatus.OK) return v;
        v.seniorRateWAD = r.seniorRateWAD;

        uint256 seniorFairWhole = previewSeniorReserveNavFair(r.seniorRateWAD);
        uint256 liveQuoteWhole = Math.mulDiv(_cfg.bQuoteRaw, _cfg.quoteRateWAD, WAD, Math.Rounding.Floor);
        v.comp = DuskLiveCompositionLib.composition(
            r.jtRaw, seniorFairWhole, liveQuoteWhole, _cfg.bSeniorRaw, stRaw, _cfg.totalSeniorShareSupply, _cfg.juniorBpt, _cfg.bptTotalSupply
        );
    }
}
