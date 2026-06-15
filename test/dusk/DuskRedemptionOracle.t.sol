// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { GyroECLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/GyroECLPMath.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";
import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { DuskRedemptionExecutor } from "../../src/dusk/DuskRedemptionExecutor.sol";
import { IDuskPoolStateSource } from "../../src/dusk/interfaces/IDuskPoolStateSource.sol";
import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

/**
 * @notice Settable pool-state source. Stands in for the production adapter (which assembles the same fields from the
 *         Vault's RAW getters); used by the real-sync path test to move the live composition the kernel solves against.
 */
contract MockRedemptionPoolStateSource is IDuskPoolStateSource {
    DuskPoolState internal _s;

    constructor(DuskPoolState memory s) {
        _s = s;
    }

    function set(DuskPoolState memory s) external {
        _s = s;
    }

    function getDuskPoolState() external view returns (DuskPoolState memory) {
        return _s;
    }
}

/**
 * @notice Real-code redemption (withdrawal) recursion oracle (NOT part of the baseline suite; exclude with
 *         `--no-match-contract Oracle`). It drives the production `src/dusk/DuskRedemptionExecutor` on the E-CLP
 *         reference and emits raw real-library columns for analysis/convergence/redemption_implementation_check.py, which
 *         recomputes each of the four load-bearing claims of analysis/convergence/redemption-recursion-robust.md and
 *         prints PASS or FAIL.
 *
 *         The executor sizes the redemption from the real primitives (the accountant entitlement, the kernel-solved
 *         rate, the GyroECLPMath value/demand, the single-asset remove); this harness drives those sizing previews and
 *         the real `syncDefault` band reversion. The one test-only mechanism is `_solveAt`: it re-solves the rate at an
 *         arbitrary probed composition by deploying a kernel pinned to it and reading its view solver, so the sweeps can
 *         probe out-of-band compositions without reverting. In production the rate is re-solved through the persistent
 *         kernel's before-remove hook (`DuskRateRefreshHook` -> `DuskKernel.syncDefault`), exercised by the revert test.
 *
 *         The four claims (carried from the design):
 *           1. The single-asset series delivers exactly T: drain quote via the executor's single-asset remove, the clean
 *              value summing to the real accountant entitlement T with the residual senior content -> 0 and dust senior-favoring.
 *           2. The proportional remove is exact in one step: the real GyroECLPMath spot is invariant under a proportional
 *              scaling of the reserves (degree-0), so the redemption operator does not recurse.
 *           3. The fence reverts before rho reaches one: the executor's invariant-ratio floor (the real MIN_INVARIANT_RATIO)
 *              fences a single remove off the corner; the real syncDefault reverts on a deep uncovered senior loss.
 *           4. rho_max < 1 against the real pool, and the closed-form sum sized from it delivers T.
 *
 *         CSVs (output/):
 *           dusk_redemption_entitlement.csv  executor entitlement ceiling, jtEff, claims, checkpoint (claims 1,4)
 *           dusk_redemption_series.csv       single-asset drain series: rho pieces + clean + residual per round (claim 1)
 *           dusk_redemption_prop.csv         proportional scaling: spot/V/L at [a,c] vs [t*a,t*c] (claim 2)
 *           dusk_redemption_fence.csv        drain sweep: status, rate, rho pieces, single-remove invariant ratio (claims 3,4)
 *           dusk_redemption_revert.csv       the real syncDefault band safe-reversion outcomes (claim 3)
 *           dusk_redemption_settle.csv       real JT_REDEEM postOp: before/after NAVs, conservation (claim 1 dust)
 *
 *         Run: forge test --match-contract DuskRedemptionOracle
 */
contract DuskRedemptionOracleTest is DuskTestBase {
    uint256 internal constant ONE = 1e18;
    uint256 internal constant Q_RATE = 1e18; // quote rate q = 1 (par stablecoin)

    DuskRedemptionExecutor internal exec;
    IGyroECLPPool.EclpParams internal P;
    IGyroECLPPool.DerivedEclpParams internal D;

    // E-CLP wide reference fixture (alpha=0.5, beta=1.5): band [N/beta, N/alpha] = [0.667N, 2N].
    uint256 internal constant B_Q = 1000e18; // raw quote
    uint256 internal constant B_S = 990e18; // raw senior (phi = b_s/N = 0.980)
    uint256 internal constant NSUP = 1010e18; // senior share supply N
    uint256 internal constant F_WAD = 0.6e18; // junior BPT fraction f = juniorBpt/bptTotalSupply
    uint256 internal constant JBPT = 600e18; // juniorBpt
    uint256 internal constant BPTS = 1000e18; // bptTotalSupply

    function setUp() public {
        (P, D) = wideParams();
        _deployAccountantNoFee();
        // The executor holds a kernel pinned to the par composition; the sweeps probe other compositions via _solveAt.
        DuskKernel baseKernel = _deployKernel(address(accountant), _cfg(B_Q, B_S), P, D);
        exec = new DuskRedemptionExecutor(baseKernel, P, D);
    }

    function _cfg(uint256 bQ, uint256 bS) internal pure returns (DuskKernel.PoolConfig memory) {
        return DuskKernel.PoolConfig({
            bQuoteRaw: bQ,
            quoteRateWAD: Q_RATE,
            bSeniorRaw: bS,
            juniorBpt: JBPT,
            bptTotalSupply: BPTS,
            totalSeniorShareSupply: NSUP
        });
    }

    /// @dev Test-only probe: re-solve the rate at an arbitrary composition by deploying a kernel pinned to it and
    ///      reading its view solver (returns the non-OK status rather than reverting). Production re-solves through the
    ///      persistent kernel's before-remove hook instead; see test_fenceReverts_realSync.
    function _solveAt(uint256 bQ, uint256 bS, uint256 stRaw) internal returns (DuskKernel.SolveResult memory r) {
        DuskKernel k = _deployKernel(address(accountant), _cfg(bQ, bS), P, D);
        return k.previewSolveDefault(stRaw);
    }

    /// @dev The live quote leg, senior leg, and internal spot at a composition and rate (for the checker's two-way rho
    ///      cross-check). All real GyroECLPMath.
    function _acspot(uint256 bQ, uint256 bS, uint256 rate) internal view returns (uint256 a, uint256 c, uint256 spot) {
        uint256[] memory live = DuskEclpValuation.liveBalances(bQ, Q_RATE, bS, rate);
        uint256 inv = DuskEclpValuation.invariantRoundDown(live, P, D);
        return (live[0], live[1], GyroECLPMath.calcSpotPrice0in1(live, P, D, int256(inv)));
    }

    /// @dev V_hat(rate): the clamp valuation (kernel solve consumes this), via the real library.
    function _vhat(uint256 bQ, uint256 bS, uint256 rate) internal view returns (uint256 tvlHat) {
        (tvlHat,) = DuskEclpValuation.clampedPoolTvlAtRate(bQ, Q_RATE, bS, rate, NSUP, P, D);
    }

    /// @dev Seed a clean par checkpoint consistent with the pool: senior NAV N at par, junior buffer f * V_hat(par).
    function _seedPar() internal returns (uint256 stEqPar, uint256 jtPar) {
        stEqPar = NSUP; // x = N at rate 1
        jtPar = Math.mulDiv(F_WAD, _vhat(B_Q, B_S, ONE), ONE);
        _seedCheckpoint(stEqPar, jtPar);
    }

    // ================================================================== (claims 1,4) the entitlement T

    /// @notice Emit the executor's entitlement ceiling for a few claim splits at the par checkpoint. The checker reads
    ///         T as the coverage ceiling the single-asset series must deliver and the pro-rata claim is capped by.
    function test_emitEntitlement() public {
        vm.pauseGasMetering();
        (uint256 stEqPar, uint256 jtPar) = _seedPar();
        uint256 stRaw = stEqPar; // healthy: senior NAV at par

        string memory out = "output/dusk_redemption_entitlement.csv";
        vm.writeFile(
            out,
            string.concat(
                "# bQ=", vm.toString(B_Q), ",bS=", vm.toString(B_S), ",N=", vm.toString(NSUP), ",f=", vm.toString(F_WAD),
                ",jtPar=", vm.toString(jtPar), ",stRaw=", vm.toString(stRaw), ",cov=", vm.toString(uint256(coverageWAD)), "\n"
            )
        );
        vm.writeLine(out, "label,claimOnSt,claimOnJt,jtRaw,jtEff,ceilingT");
        // The junior withdraws against its own JT raw NAV (the live single-asset case): claimOnJt = jtRaw, claimOnSt = 0.
        (, uint256 jtRaw0,) = exec.previewEntitlement(stRaw, 0, jtPar);
        uint256[3] memory claimsSt = [uint256(0), jtRaw0 / 10, jtRaw0 / 2];
        uint256[3] memory claimsJt = [jtRaw0, jtRaw0, jtRaw0 / 2];
        string[3] memory labels = ["self", "split_10", "split_50"];
        for (uint256 i = 0; i < 3; i++) {
            (uint256 ceilingT, uint256 jtRaw, uint256 jtEff) = exec.previewEntitlement(stRaw, claimsSt[i], claimsJt[i]);
            vm.writeLine(
                out,
                string.concat(
                    labels[i], ",", vm.toString(claimsSt[i]), ",", vm.toString(claimsJt[i]), ",",
                    vm.toString(jtRaw), ",", vm.toString(jtEff), ",", vm.toString(ceilingT)
                )
            );
        }
    }

    // ================================================================== (claim 1) the single-asset cleaning series

    /// @notice Drive the single-asset redemption as the geometric cleaning series against the real pool, using the
    ///         executor's sizing. The entitlement T is the holder's pro-rata claim (a fraction of the real junior buffer
    ///         jtEff), capped by the executor's coverage ceiling. Each round: re-solve the rate at the current (drained)
    ///         composition, measure rho from the executor, deliver the clean quote part by the executor's single-asset
    ///         remove, and carry the senior residual to the next round. The checker confirms the clean parts sum to T,
    ///         the residual falls to zero, and the dust rounds toward senior.
    function test_emitSingleAssetSeries() public {
        vm.pauseGasMetering();
        (uint256 stEqPar, uint256 jtPar) = _seedPar();
        uint256 stRaw = stEqPar;

        // Entitlement: a 10% holder's pro-rata claim on the real junior buffer, capped by the real coverage ceiling.
        (uint256 ceilingT,, uint256 jtEff) = exec.previewEntitlement(stRaw, 0, jtPar);
        uint256 T = jtEff / 10; // pro-rata claim of a 10% junior holder
        if (T > ceilingT) T = ceilingT;

        uint256 rounds = 48;
        string memory out = "output/dusk_redemption_series.csv";
        vm.writeFile(
            out,
            string.concat(
                "# bQ=", vm.toString(B_Q), ",bS=", vm.toString(B_S), ",N=", vm.toString(NSUP), ",stRaw=", vm.toString(stRaw),
                ",jtEff=", vm.toString(jtEff), ",ceilingT=", vm.toString(ceilingT), ",T=", vm.toString(T), ",rounds=", vm.toString(rounds), "\n"
            )
        );
        vm.writeLine(out, "k,bQuoteRaw,status,rate,V,D,a,c,spot,rhoWAD,residualIn,clean,residualOut");

        uint256 residual = T;
        uint256 bQ = B_Q;
        for (uint256 k = 0; k < rounds; k++) {
            DuskKernel.SolveResult memory s = _solveAt(bQ, B_S, stRaw);
            uint256 rhoWad;
            uint256 v;
            uint256 d;
            if (s.status == DuskKernel.SolveStatus.OK) {
                (rhoWad, v, d) = exec.seniorValueFraction(bQ, Q_RATE, B_S, s.seniorRateWAD);
            }
            (uint256 a, uint256 c, uint256 spot) = _acspot(bQ, B_S, s.seniorRateWAD);
            // The executor sizes the clean delivery and carries the senior residual; cap at the available quote.
            (uint256 clean, uint256 residualOut) = exec.cleaningRound(rhoWad, residual);
            if (s.status != DuskKernel.SolveStatus.OK) (clean, residualOut) = (0, residual);
            if (clean > bQ) (clean, residualOut) = (bQ, residual - bQ);
            vm.writeLine(
                out,
                string.concat(
                    string.concat(vm.toString(k), ",", vm.toString(bQ), ",", vm.toString(uint256(s.status)), ",", vm.toString(s.seniorRateWAD), ","),
                    string.concat(vm.toString(v), ",", vm.toString(d), ",", vm.toString(a), ",", vm.toString(c), ","),
                    string.concat(vm.toString(spot), ",", vm.toString(rhoWad), ",", vm.toString(residual), ",", vm.toString(clean), ",", vm.toString(residualOut))
                )
            );
            residual = residualOut;
            bQ = exec.singleAssetRemoveQuote(bQ, clean); // the real single-asset reserve move: quote drops, senior fixed
            if (residual == 0) break;
        }
    }

    // ================================================================== (claim 2) the proportional remove

    /// @notice The proportional remove scales both reserves by a common factor t = 1 - s. Emit, from the real
    ///         GyroECLPMath, the internal spot and the invariant L at [a, c] and at [t*a, t*c] across a grid of t. The
    ///         checker confirms the spot is invariant (degree-0 homogeneous, so the rate the redemption is marked at does
    ///         not move and there is no recursion) and L scales by t (degree-1).
    function test_emitProportional() public {
        uint256 rate = ONE; // par; the spot/scaling facts are rate-independent
        uint256[] memory live = DuskEclpValuation.liveBalances(B_Q, Q_RATE, B_S, rate);
        uint256 inv0 = DuskEclpValuation.invariantRoundDown(live, P, D);
        uint256 spot0 = GyroECLPMath.calcSpotPrice0in1(live, P, D, int256(inv0));
        (uint256 v0,) = DuskEclpValuation.poolTvlAtRate(B_Q, Q_RATE, B_S, rate, P, D);

        string memory out = "output/dusk_redemption_prop.csv";
        vm.writeFile(
            out,
            string.concat("# bQ=", vm.toString(B_Q), ",bS=", vm.toString(B_S), ",rate=", vm.toString(rate), ",spot0=", vm.toString(spot0), ",inv0=", vm.toString(inv0), ",V0=", vm.toString(v0), "\n")
        );
        vm.writeLine(out, "t,spotT,invT,VT");
        uint256[5] memory ts = [uint256(0.99e18), 0.9e18, 0.5e18, 0.1e18, 0.01e18];
        for (uint256 i = 0; i < ts.length; i++) {
            uint256 t = ts[i];
            uint256 bQt = Math.mulDiv(t, B_Q, ONE);
            uint256 bSt = Math.mulDiv(t, B_S, ONE);
            uint256[] memory liveT = DuskEclpValuation.liveBalances(bQt, Q_RATE, bSt, rate);
            uint256 invT = DuskEclpValuation.invariantRoundDown(liveT, P, D);
            uint256 spotT = GyroECLPMath.calcSpotPrice0in1(liveT, P, D, int256(invT));
            (uint256 vT,) = DuskEclpValuation.poolTvlAtRate(bQt, Q_RATE, bSt, rate, P, D);
            vm.writeLine(out, string.concat(vm.toString(t), ",", vm.toString(spotT), ",", vm.toString(invT), ",", vm.toString(vT)));
        }
    }

    // ================================================================== (claims 3,4) the fence and rho_max

    /// @notice Drive the pool toward the senior-heavy corner by draining quote, re-solving the real rate at each step,
    ///         and emit the executor's senior-value fraction and its single-remove invariant ratio (from par). The
    ///         checker measures rho_max over the in-band rows, confirms the executor's invariant-ratio floor fences a
    ///         single remove while rho is still below one with margin, and derives the step count.
    function test_emitFenceSweep() public {
        vm.pauseGasMetering();
        _seedPar();
        uint256 stRaw = NSUP;
        uint256 parRate = _solveAt(B_Q, B_S, stRaw).seniorRateWAD;

        string memory out = "output/dusk_redemption_fence.csv";
        vm.writeFile(
            out,
            string.concat("# bQ0=", vm.toString(B_Q), ",bS=", vm.toString(B_S), ",N=", vm.toString(NSUP), ",stRaw=", vm.toString(stRaw), ",minInvRatio=", vm.toString(exec.minInvariantRatioWad()), "\n")
        );
        vm.writeLine(out, "bQuoteRaw,status,rate,V,D,a,c,spot,rhoWAD,invRatioWAD");
        // Sweep the quote leg from full down toward the all-senior corner.
        uint256 steps = 40;
        for (uint256 i = 0; i <= steps; i++) {
            uint256 bQ = B_Q - (B_Q - 10e18) * i / steps; // from 1000e18 down to 10e18
            DuskKernel.SolveResult memory s = _solveAt(bQ, B_S, stRaw);
            uint256 rhoWad;
            uint256 v;
            uint256 d;
            if (s.status == DuskKernel.SolveStatus.OK) (rhoWad, v, d) = exec.seniorValueFraction(bQ, Q_RATE, B_S, s.seniorRateWAD);
            (uint256 a, uint256 c, uint256 spot) = _acspot(bQ, B_S, s.seniorRateWAD);
            // The invariant ratio of a single quote remove from the par state to this composition (the per-remove fence).
            uint256 invRatio = exec.singleRemoveInvariantRatioWad(B_Q, Q_RATE, B_S, parRate, B_Q - bQ);
            vm.writeLine(
                out,
                string.concat(
                    string.concat(vm.toString(bQ), ",", vm.toString(uint256(s.status)), ",", vm.toString(s.seniorRateWAD), ","),
                    string.concat(vm.toString(v), ",", vm.toString(d), ",", vm.toString(a), ",", vm.toString(c), ","),
                    string.concat(vm.toString(spot), ",", vm.toString(rhoWad), ",", vm.toString(invRatio))
                )
            );
        }
    }

    /// @notice The band safe-reversion (the item-7 backstop): drive the production sync path (settable pool-state source
    ///         -> DuskKernel.syncDefault, the same call the before-remove hook makes). A healthy senior NAV solves and
    ///         caches a rate in band; a deep, uncovered senior loss whose self-consistent rate falls below the band floor
    ///         N/beta reverts (SolveFailed / NO_SIGN_CHANGE). The junior buffer is thin here on purpose: at the
    ///         over-covered fixture the coverage cap keeps the senior at par and the band never binds (see the fence
    ///         sweep), so this case isolates the band backstop on the senior side, the same reversion item 7 uses.
    function test_fenceReverts_realSync() public {
        // Thin junior so a senior loss is not fully covered (f = juniorBpt/bptTotalSupply = 0.03).
        uint256 jbptThin = 30e18;
        DuskKernel.PoolConfig memory thin = DuskKernel.PoolConfig({
            bQuoteRaw: B_Q, quoteRateWAD: Q_RATE, bSeniorRaw: B_S, juniorBpt: jbptThin, bptTotalSupply: BPTS, totalSeniorShareSupply: NSUP
        });
        uint256 jtPar = Math.mulDiv(jbptThin, _vhat(B_Q, B_S, ONE), BPTS);
        _seedCheckpoint(NSUP, jtPar);

        DuskKernel kernel = _deployKernel(address(accountant), thin, P, D);
        MockRedemptionPoolStateSource source = new MockRedemptionPoolStateSource(
            IDuskPoolStateSource.DuskPoolState({ bQuoteRaw: B_Q, quoteRateWAD: Q_RATE, bSeniorRaw: B_S, juniorBpt: jbptThin, bptTotalSupply: BPTS, totalSeniorShareSupply: NSUP })
        );
        kernel.setPoolStateSource(source);

        string memory out = "output/dusk_redemption_revert.csv";
        vm.writeFile(out, "# band safe-reversion via the production sync path (thin junior, deep uncovered senior loss)\n");
        vm.writeLine(out, "case,solved,status,rate");

        // Healthy senior NAV at par: the production sync solves and caches a rate in band.
        DuskKernel.SolveResult memory r = kernel.syncDefault(NSUP);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "healthy senior NAV solves in band");
        assertGt(kernel.getRate(), 0, "rate published");
        vm.writeLine(out, string.concat("healthy,1,", vm.toString(uint256(r.status)), ",", vm.toString(r.seniorRateWAD)));

        // Deep uncovered senior loss: the self-consistent rate is below N/beta, so the real syncDefault reverts rather
        // than publishing an out-of-band rate. The remove that would induce this state reverts with it (item 7).
        bool reverted;
        try kernel.syncDefault(NSUP / 3) returns (DuskKernel.SolveResult memory rr) {
            vm.writeLine(out, string.concat("deep_loss,1,", vm.toString(uint256(rr.status)), ",", vm.toString(rr.seniorRateWAD)));
        } catch (bytes memory reason) {
            reverted = true;
            assertEq(bytes4(reason), DuskKernel.SolveFailed.selector, "reverts via SolveFailed");
            vm.writeLine(out, "deep_loss,0,reverted,0");
        }
        assertTrue(reverted, "deep uncovered senior loss reverts (band safe-reversion)");
    }

    // ================================================================== (claim 1 dust) the real JT_REDEEM settlement

    /// @notice The dust is senior-favoring: settle a JT_REDEEM of the delivered amount through the REAL accountant and
    ///         emit the before/after NAVs. The checker confirms NAV conservation (stRaw + jtRaw == stEff + jtEff) holds
    ///         exactly and that the junior impermanent-loss claim the redeemer gives up rounds DOWN (the accountant's
    ///         Floor: jtIL_post = floor(jtIL_pre * jtEff_post / jtEff_pre)), never returning the redeemer more recovery
    ///         optionality than its share, which favors senior. A fixed-term market keeps the JT coverage IL booked.
    function test_emitSettlement() public {
        // Fixed-term market so the JT coverage impermanent loss persists (perpetual would erase it).
        fixedTermDuration = 7 days;
        _deployAccountantNoFee();

        uint256 stEqPar = NSUP;
        uint256 jtPar = Math.mulDiv(F_WAD, _vhat(B_Q, B_S, ONE), ONE);
        _seedCheckpoint(stEqPar, jtPar);
        // Junior covers a senior loss (preOp): lastJTEffectiveNAV drops and the JT books an impermanent-loss claim that
        // persists in the fixed term.
        accountant.preOpSyncTrancheAccounting(toNAVUnits((stEqPar * 90) / 100), toNAVUnits(jtPar));

        IRoycoAccountant.RoycoAccountantState memory pre = accountant.getState();
        uint256 stRawPre = toUint256(pre.lastSTRawNAV);
        uint256 jtRawPre = toUint256(pre.lastJTRawNAV);

        string memory out = "output/dusk_redemption_settle.csv";
        vm.writeFile(out, "# JT_REDEEM settlement, fixed-term covered checkpoint (jtIL persists)\n");
        vm.writeLine(out, "phase,stRaw,jtRaw,stEff,jtEff,stIL,jtIL");
        vm.writeLine(
            out,
            string.concat(
                "pre,", vm.toString(stRawPre), ",", vm.toString(jtRawPre), ",", vm.toString(toUint256(pre.lastSTEffectiveNAV)), ",",
                vm.toString(toUint256(pre.lastJTEffectiveNAV)), ",", vm.toString(toUint256(pre.lastSTImpermanentLoss)), ",", vm.toString(toUint256(pre.lastJTImpermanentLoss))
            )
        );

        // The junior redeems part of its raw NAV: a JT_REDEEM reduces jtRaw (its assets leave the pool). The accountant
        // realizes the junior's proportional impermanent-loss share, rounding it down (Floor) in favor of senior.
        uint256 redeem = jtRawPre / 4;
        SyncedAccountingState memory post =
            accountant.postOpSyncTrancheAccounting(Operation.JT_REDEEM, toNAVUnits(stRawPre), toNAVUnits(jtRawPre - redeem), toNAVUnits(uint256(0)));
        vm.writeLine(
            out,
            string.concat(
                "post,", vm.toString(stRawPre), ",", vm.toString(jtRawPre - redeem), ",", vm.toString(toUint256(post.stEffectiveNAV)), ",",
                vm.toString(toUint256(post.jtEffectiveNAV)), ",", vm.toString(toUint256(post.stImpermanentLoss)), ",", vm.toString(toUint256(post.jtImpermanentLoss))
            )
        );
    }
}
