// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { DuskRateRefreshHook } from "../../src/dusk/DuskRateRefreshHook.sol";
import { ISeniorNavSource } from "../../src/dusk/interfaces/ISeniorNavSource.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { AddLiquidityKind, PoolSwapParams, RemoveLiquidityKind } from "@balancer-labs/v3-interfaces/contracts/vault/VaultTypes.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Mutable live senior NAV source: a "loss" lowers it. Models the per-market senior-NAV feed the hook reads each
 *         operation (condition 3 of the rate-freshness fix). Constructed at par and valid; `set` applies a PnL change,
 *         `setAsOf` ages the reading (0 => report `block.timestamp`, i.e. always fresh), `setValid` marks it down.
 */
contract MockSeniorNavSource is ISeniorNavSource {
    uint256 public rawNAV;
    uint256 internal _asOf; // 0 => report block.timestamp (always fresh)
    bool internal _valid = true;

    constructor(uint256 n) {
        rawNAV = n;
    }

    function set(uint256 n) external {
        rawNAV = n;
    }

    function setAsOf(uint256 t) external {
        _asOf = t;
    }

    function setValid(bool v) external {
        _valid = v;
    }

    function currentSeniorNav() external view returns (SeniorNav memory) {
        return SeniorNav({ rawNAV: rawNAV, asOfTimestamp: _asOf == 0 ? block.timestamp : _asOf, valid: _valid });
    }
}

/**
 * @notice Faithful harness for the Balancer V3 rate-load ordering around a rate-consuming operation: initial load
 *         (getRate #1) -> before-hook (the reload sits INSIDE `if (shouldCall<Op>Hook())`) -> reload (getRate #2) ->
 *         operation math on the RELOADED rate.
 *
 * @dev The reload runs ONLY when the matching before-hook is registered; an unregistered hook skips the reload and the
 *      operation consumes the stale pre-hook load. This isolates the one variable the hook controls (the consumed
 *      rate). The par-pool swap math (quote out = shares in * consumedRate) is a REFERENCE for "a senior-share seller
 *      is paid in proportion to the consumed rate", so a stale (too-high) rate overpays the seller: the stable drain.
 *      The exact E-CLP swap amount is heavier, but the drain mechanism (overpayment proportional to the rate error)
 *      is faithful. The harness does not mutate pool balances, since the rate-freshness mechanism is entirely in the
 *      consumed rate.
 */
contract MockBalancerVault {
    uint256 internal constant WAD = 1e18;

    DuskKernel public immutable KERNEL;
    DuskRateRefreshHook public hook;
    bool public beforeSwapRegistered;
    bool public beforeAddRegistered;
    bool public beforeRemoveRegistered;

    constructor(DuskKernel k) {
        KERNEL = k;
    }

    function setHook(DuskRateRefreshHook h) external {
        hook = h;
    }

    function setRegistrations(bool s, bool a, bool r) external {
        beforeSwapRegistered = s;
        beforeAddRegistered = a;
        beforeRemoveRegistered = r;
    }

    function _emptySwapParams() internal view returns (PoolSwapParams memory p) {
        p.balancesScaled18 = new uint256[](2);
        p.router = address(this);
    }

    /// @notice Swap senior shares -> quote, modelling the load/reload ordering. Returns (quoteOut, consumedRate).
    function swapSeniorForQuote(uint256 seniorSharesIn) external returns (uint256 quoteOut, uint256 consumedRate) {
        KERNEL.getRate(); // 1. initial load (getRate #1); recomputed away after the reload
        if (beforeSwapRegistered) {
            hook.onBeforeSwap(_emptySwapParams(), address(this)); // 2. before-hook re-solves + re-publishes
            consumedRate = KERNEL.getRate(); // 3. reload (getRate #2): the value the operation consumes
        } else {
            consumedRate = KERNEL.getRate(); // no reload: operation consumes the (still stale) pre-hook load
        }
        quoteOut = Math.mulDiv(seniorSharesIn, consumedRate, WAD); // 4. operation math on the reloaded rate
    }

    /// @notice Add-liquidity path: refreshes (if registered) then returns the rate the operation would consume.
    function addLiquidity() external returns (uint256 consumedRate) {
        KERNEL.getRate();
        if (beforeAddRegistered) {
            hook.onBeforeAddLiquidity(address(this), address(this), AddLiquidityKind.PROPORTIONAL, new uint256[](2), 0, new uint256[](2), "");
            consumedRate = KERNEL.getRate();
        } else {
            consumedRate = KERNEL.getRate();
        }
    }

    /// @notice Remove-liquidity path: refreshes (if registered) then returns the rate the operation would consume.
    function removeLiquidity() external returns (uint256 consumedRate) {
        KERNEL.getRate();
        if (beforeRemoveRegistered) {
            hook.onBeforeRemoveLiquidity(address(this), address(this), RemoveLiquidityKind.PROPORTIONAL, 0, new uint256[](2), new uint256[](2), "");
            consumedRate = KERNEL.getRate();
        } else {
            consumedRate = KERNEL.getRate();
        }
    }
}

/**
 * @notice Stale-rate drain regression: proves a cached rate carried across the loss is a theft vector, that the
 *         before-hook refresh removes it, that add/remove refresh too, and that a failed solve fails closed (no stale
 *         consumed).
 */
contract DuskRateRefreshTest is DuskTestBase {
    // WIDE pool, junior owns all BPT, 40% of senior supply in the pool: a deep loss leaves a partial-coverage,
    // in-band fair rate (so the stale vs fresh gap is observable without failing closed).
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;
    uint256 internal constant LOSS = (N * 15) / 100; // deep senior loss -> partial coverage -> fair rate < par

    DuskKernel internal kernel;
    MockSeniorNavSource internal navSource;
    DuskRateRefreshHook internal hook;
    MockBalancerVault internal vault;

    function setUp() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD)); // par checkpoint

        navSource = new MockSeniorNavSource(N); // senior currently at par
        vault = new MockBalancerVault(kernel);
        hook = new DuskRateRefreshHook(kernel, navSource, address(vault), _hookReg());
        vault.setHook(hook);
        kernel.setRateRefreshHook(address(hook)); // authorize the hook to drive syncDefault

        kernel.syncDefault(N); // cache the rate at par: models the last keeper sync (the value that goes stale)
    }

    /**
     * @notice Hook registration config for the harness. The expected-token / factory checks only fire in `onRegister`,
     *         which this harness does not exercise (it drives the before-hooks directly), so they are left unset; the
     *         NAV staleness bound is generous so the mock's `block.timestamp` reading is always fresh.
     */
    function _hookReg() internal pure returns (DuskRateRefreshHook.RegistrationConfig memory) {
        return DuskRateRefreshHook.RegistrationConfig({
            expectedSenior: address(0),
            expectedQuote: address(0),
            expectedFactory: address(0),
            maxNavStalenessSeconds: 1 hours
        });
    }

    function _freshRate(uint256 stRaw) internal view returns (uint256) {
        return kernel.previewSolveDefault(stRaw).seniorRateWAD;
    }

    // ---- Test A: a stale cached rate is unsafe (the senior-share seller is overpaid; stables drain) ----
    function test_A_staleCachedRate_overpaysSeller() public {
        uint256 staleRate = kernel.getRate();
        assertApproxEqAbs(staleRate, WAD, 1e15, "rate cached at par (~1.0)");

        // Senior takes a loss; the cache is NOT refreshed (no sync between keeper runs).
        navSource.set(LOSS);
        uint256 freshRate = _freshRate(LOSS);
        assertLt(freshRate, staleRate, "post-loss fair rate is below the stale cached rate");

        // A swap with the before-swap hook NOT registered consumes the stale rate (no post-hook reload).
        vault.setRegistrations(false, false, false);
        uint256 sharesIn = 100e18;
        (uint256 quoteOut, uint256 consumed) = vault.swapSeniorForQuote(sharesIn);
        assertEq(consumed, staleRate, "operation consumed the STALE rate");

        // The seller is paid at the stale rate; the shares are truly worth only the fresh rate. Overpayment drains
        // stables from the pool.
        uint256 fairQuoteOut = Math.mulDiv(sharesIn, freshRate, WAD);
        uint256 overpaid = quoteOut - fairQuoteOut;
        assertGt(overpaid, 0, "stale rate overpays the seller (stable drain)");

        emit log_named_uint("stale rate consumed (WAD)", consumed);
        emit log_named_uint("fresh fair rate (WAD)", freshRate);
        emit log_named_uint("quote paid at stale rate", quoteOut);
        emit log_named_uint("quote owed at fresh rate", fairQuoteOut);
        emit log_named_uint("OVERPAYMENT (stable drain)", overpaid);
    }

    // ---- Test B: a before-hook refresh fixes the drain (the consumed rate is the post-loss solve) ----
    function test_B_beforeHookRefresh_removesDrain() public {
        uint256 staleRate = kernel.getRate();
        navSource.set(LOSS);
        uint256 freshRate = _freshRate(LOSS);

        // Register the before-swap hook: the swap re-solves before the consumed reload.
        vault.setRegistrations(true, false, false);
        uint256 sharesIn = 100e18;
        (uint256 quoteOut, uint256 consumed) = vault.swapSeniorForQuote(sharesIn);

        assertLt(consumed, staleRate, "consumed rate is below the stale rate (it was refreshed)");
        // The hook's solve uses the same bracket/tol as `_freshRate`, so the result is deterministic and identical.
        assertEq(consumed, freshRate, "operation consumed the post-hook FRESH rate");
        // No overpayment: the seller is paid exactly at the fresh rate. The drain is gone.
        assertEq(quoteOut, Math.mulDiv(sharesIn, freshRate, WAD), "seller paid at the fresh rate; no drain");
    }

    // ---- Test C (add): the before-add hook refreshes before the consumed reload ----
    function test_C_addPath_refreshes() public {
        uint256 staleRate = kernel.getRate();
        navSource.set(LOSS);
        uint256 freshRate = _freshRate(LOSS);
        assertEq(kernel.getRate(), staleRate, "cache still stale before the operation");

        vault.setRegistrations(false, true, false);
        uint256 consumed = vault.addLiquidity();
        assertEq(consumed, freshRate, "add path consumed the refreshed rate");
        assertEq(kernel.getRate(), freshRate, "before-add refreshed the cache in-transaction");
    }

    // ---- Test C (remove): the before-remove hook refreshes before the consumed reload ----
    function test_C_removePath_refreshes() public {
        uint256 staleRate = kernel.getRate();
        navSource.set(LOSS);
        uint256 freshRate = _freshRate(LOSS);
        assertEq(kernel.getRate(), staleRate, "cache still stale before the operation");

        vault.setRegistrations(false, false, true);
        uint256 consumed = vault.removeLiquidity();
        assertEq(consumed, freshRate, "remove path consumed the refreshed rate");
        assertEq(kernel.getRate(), freshRate, "before-remove refreshed the cache in-transaction");
    }

    // ---- Test (hook ordering, T4): getRate is stale BEFORE the hook and fresh AFTER; the op consumes the latter ----
    function test_hookOrdering_reloadConsumesPostHookValue() public {
        uint256 staleRate = kernel.getRate();
        navSource.set(LOSS);
        uint256 freshRate = _freshRate(LOSS);

        // Before the hook runs the published rate is still stale (the Vault's first load reads this).
        assertEq(kernel.getRate(), staleRate, "pre-hook load reads the stale rate");

        // Drive the before-swap hook directly (as the Vault would), then read the reload value.
        vault.setRegistrations(true, false, false);
        (, uint256 consumed) = vault.swapSeniorForQuote(1e18);
        assertEq(kernel.getRate(), freshRate, "post-hook reload reads the fresh rate");
        assertEq(consumed, freshRate, "operation consumed the post-hook (reloaded) value, not the pre-hook load");
    }

    // ---- Test (T4): omitting the before-swap hook leaves the swap consuming the stale rate (the reload is skipped) ----
    function test_hookOrdering_omittingBeforeSwapHook_consumesStale() public {
        uint256 staleRate = kernel.getRate();
        navSource.set(LOSS);
        uint256 freshRate = _freshRate(LOSS);
        assertLt(freshRate, staleRate, "fresh < stale after the loss");

        vault.setRegistrations(false, false, false); // before-swap hook NOT registered
        (, uint256 consumed) = vault.swapSeniorForQuote(1e18);
        assertEq(consumed, staleRate, "without the before-swap hook the reload is skipped: stale rate consumed");
    }

    // ---- Test D: a failed (out-of-band) solve fails closed; the operation reverts rather than consuming a stale rate ----
    function test_D_failClosed_revertsRatherThanConsumeStale() public {
        // TIGHT near-par pool with a small buffer: a large senior loss has NO in-band root, so the hook's solve fails
        // closed. The pool-supported band cannot express the loss.
        (DuskKernel tk, MockSeniorNavSource tnav,, MockBalancerVault tvault) = _deployTightSmallBuffer();
        uint256 tn = tk.config().totalSeniorShareSupply;

        tk.syncDefault(tn); // cache at par
        uint256 parRate = tk.getRate();
        assertApproxEqAbs(parRate, WAD, 1e15, "tight pool cached at par");

        // Deep loss: the fair rate is far below the band floor 1/beta, so the pure solve already fails closed.
        uint256 deepLoss = (tn * 5) / 100;
        tnav.set(deepLoss);
        DuskKernel.SolveResult memory pr = tk.previewSolveDefault(deepLoss);
        assertTrue(uint8(pr.status) != uint8(DuskKernel.SolveStatus.OK), "out-of-band: pure solve fails closed");

        // A swap with the before-hook registered must REVERT (the hook's syncDefault reverts), not consume the stale rate.
        tvault.setRegistrations(true, false, false);
        vm.expectRevert();
        tvault.swapSeniorForQuote(100e18);

        // The cache still holds the OLD par rate: the reverted operation wrote nothing and consumed nothing.
        assertEq(tk.getRate(), parRate, "no clamped/stale rate written; cache unchanged after the fail-closed revert");
    }

    /**
     * @notice TIGHT pool whose pool value (the junior buffer) is small relative to N, so even full junior propping
     *         cannot lift the senior effective NAV into the narrow band on a deep loss: the solve has no in-band root.
     */
    function _deployTightSmallBuffer() internal returns (DuskKernel tk, MockSeniorNavSource tnav, DuskRateRefreshHook thook, MockBalancerVault tvault) {
        _deployAccountantNoFee(); // fresh checkpoint for this independent kernel
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams();
        uint256 tn = 2500e18;
        tk = _deployKernel(address(accountant), makeConfig(100e18, WAD, 100e18, 1e18, 1e18, tn), p, d);
        _seedCheckpoint(tn, tk.previewJuniorRawNav(WAD));
        tnav = new MockSeniorNavSource(tn);
        tvault = new MockBalancerVault(tk);
        thook = new DuskRateRefreshHook(tk, tnav, address(tvault), _hookReg());
        tvault.setHook(thook);
        tk.setRateRefreshHook(address(thook)); // authorize the hook to drive syncDefault
    }
}
