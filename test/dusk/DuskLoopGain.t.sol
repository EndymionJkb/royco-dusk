// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/**
 * @notice Loop-gain guard + bracket / out-of-range fail-closed behavior.
 *
 * The sign-change bracket guarantees a root EXISTS but not that the solve is single-rooted / contracting. That needs
 * the loop gain `g < 1`. The conservative proxy `loopGainWad() = f * phi` (`f = juniorBpt / bptTotalSupply`,
 * `phi = bSeniorRaw / N`) is enforced at the publish path (`sync`), failing closed at the configurable ceiling
 * `maxLoopGainWad`. These tests pin the proxy, show the healthy config publishes, and show the degenerate corner
 * (junior owns nearly all BPT AND the pool holds nearly all senior supply) is caught — by the default ceiling at the
 * exact corner, and by a configured margin for the near-degenerate case.
 */
contract DuskLoopGainTest is DuskTestBase {
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18; // phi = B_S / N = 0.4 (healthy)

    function setUp() public {
        _deployAccountantNoFee();
    }

    function _kernel(uint256 bSeniorRaw, uint256 juniorBpt, uint256 bptSupply, uint256 n) internal returns (DuskKernel k) {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        k = _deployKernel(address(accountant), makeConfig(B_Q, WAD, bSeniorRaw, juniorBpt, bptSupply, n), p, d);
    }

    // ---- loopGainWad() equals the conservative f * phi ----
    function test_loopGain_equalsFPhi() public {
        DuskKernel k = _kernel(B_S, 1e18, 1e18, N); // f = 1, phi = 1000/2500 = 0.4
        assertEq(k.loopGainWad(), 0.4e18, "loopGain == f * phi");
        // Half the junior BPT (f = 0.5): the gain halves.
        DuskKernel k2 = _kernel(B_S, 0.5e18, 1e18, N); // f = 0.5, phi = 0.4 -> 0.2
        assertEq(k2.loopGainWad(), 0.2e18, "loopGain scales with f");
        assertEq(k.maxLoopGainWad(), WAD, "default ceiling is WAD");
        assertTrue(k.loopGainOk(), "0.4 < 1.0 -> ok");
    }

    // ---- healthy config publishes (the guard does not bind) and the solve is single-rooted on the bracket ----
    function test_loopGain_healthyConfig_syncSucceedsSingleRooted() public {
        DuskKernel k = _kernel(B_S, 1e18, 1e18, N); // f = 1, phi = 0.4
        _seedCheckpoint(N, k.previewJuniorRawNav(WAD));
        assertTrue(k.loopGainOk(), "healthy config under the ceiling");

        // Publishes (no LoopGainExceeded) on a moderate loss.
        DuskKernel.SolveResult memory r = k.syncDefault((N * 75) / 100);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "healthy config publishes a rate");

        // Single-rooted on the operating bracket: E(x) is strictly decreasing, so it crosses zero exactly once.
        (uint256 lo, uint256 hi) = k.defaultBracket();
        int256 prev = type(int256).max;
        for (uint256 i = 0; i <= 10; i++) {
            uint256 x = lo + ((hi - lo) * i) / 10;
            int256 e = k.residualAt((N * 75) / 100, x);
            assertLt(e, prev, "E strictly decreasing across the bracket (single crossing)");
            prev = e;
        }
    }

    // ---- the EXACT degenerate corner (f = phi = 1) is caught by the DEFAULT ceiling (WAD) ----
    function test_loopGain_exactCorner_defaultCeiling_failsClosed() public {
        DuskKernel k = _kernel(B_S, 1e18, 1e18, B_S); // bSeniorRaw == N -> phi = 1; f = 1 -> loopGain = WAD
        assertEq(k.loopGainWad(), WAD, "f = phi = 1 -> loopGain == WAD");
        assertFalse(k.loopGainOk(), "not ok at the default ceiling");

        // The publish path fails closed BEFORE solving; no rate is published.
        vm.expectRevert(abi.encodeWithSelector(DuskKernel.LoopGainExceeded.selector, WAD, WAD));
        k.syncDefault((B_S * 60) / 100);
        assertFalse(k.rateInitialized(), "no rate published at the degenerate corner");
    }

    // ---- the NEAR-degenerate corner (f = 1, phi = 0.99) passes the default but a configured margin catches it ----
    function test_loopGain_nearDegenerate_configurableGuard_failsClosed() public {
        // f = 1, phi = 0.99: junior owns all BPT and the pool holds ~all senior supply. This is exactly the corner
        // where the design doc shows the true loop gain can exceed 1 at the low-rate end of a wide bracket even though
        // f * phi < 1. The conservative proxy is 0.99; the default WAD ceiling does not catch it.
        DuskKernel k = _kernel(990e18, 1e18, 1e18, 1000e18); // phi = 990/1000 = 0.99
        assertEq(k.loopGainWad(), 0.99e18, "loopGain == 0.99");
        assertTrue(k.loopGainOk(), "0.99 < default WAD: default does NOT catch the near-degenerate corner");

        // A market that wants margin sets the ceiling below WAD. 0.95 catches this config.
        k.setMaxLoopGainWad(0.95e18);
        assertFalse(k.loopGainOk(), "0.99 >= 0.95: the configured guard now binds");
        vm.expectRevert(abi.encodeWithSelector(DuskKernel.LoopGainExceeded.selector, 0.99e18, 0.95e18));
        k.syncDefault((1000e18 * 60) / 100);
        assertFalse(k.rateInitialized(), "no rate published once the configured guard binds");
    }

    // ---- the ceiling is configurable both ways: a market may tighten it to reject an otherwise-healthy config ----
    function test_loopGain_ceilingIsConfigurable() public {
        DuskKernel k = _kernel(B_S, 1e18, 1e18, N); // phi = 0.4
        _seedCheckpoint(N, k.previewJuniorRawNav(WAD));
        // Default WAD: publishes.
        k.syncDefault((N * 75) / 100);
        assertTrue(k.rateInitialized(), "publishes under the default ceiling");

        // Tighten the ceiling below the config's 0.4 gain: the same config now fails closed.
        DuskKernel k2 = _kernel(B_S, 1e18, 1e18, N);
        k2.setMaxLoopGainWad(0.3e18);
        vm.expectRevert(abi.encodeWithSelector(DuskKernel.LoopGainExceeded.selector, 0.4e18, 0.3e18));
        k2.syncDefault((N * 75) / 100);
    }

    // ---- bracket out-of-range: no sign change fails closed at the publish path; never clamps to a boundary ----
    function test_bracket_noStraddle_failsClosed_neverClampsBoundary() public {
        DuskKernel k = _kernel(B_S, 1e18, 1e18, N);
        _seedCheckpoint(N, k.previewJuniorRawNav(WAD));
        uint256 stRaw = (N * 75) / 100;
        uint256 tol = k.DEFAULT_TOL();
        uint256 mi = k.MAX_ITER();

        // A bracket entirely ABOVE the root: both endpoints give E < 0 (no straddle).
        DuskKernel.SolveResult memory r = k.previewSolve(stRaw, 3 * N, 4 * N, tol, mi);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.NO_SIGN_CHANGE), "no sign change -> fail closed");
        // The failed solve does NOT return either bracket boundary as the root/rate (no clamping).
        assertEq(r.solvedStEff, 0, "failed solve returns no root (not a boundary)");
        assertTrue(r.solvedStEff != 3 * N && r.solvedStEff != 4 * N, "never clamps to a bracket boundary");

        // sync with the bad bracket reverts; no rate is published.
        vm.expectRevert(abi.encodeWithSelector(DuskKernel.SolveFailed.selector, DuskKernel.SolveStatus.NO_SIGN_CHANGE));
        k.sync(stRaw, 3 * N, 4 * N, tol, mi);
        assertFalse(k.rateInitialized(), "no rate published after a no-straddle bracket");
    }

    // ---- after a bracket failure, the previous cache is never replaced by a stale/garbage value ----
    function test_bracket_noStaleConsumedAfterFailure() public {
        DuskKernel k = _kernel(B_S, 1e18, 1e18, N);
        _seedCheckpoint(N, k.previewJuniorRawNav(WAD));

        // Publish a good rate first.
        k.syncDefault((N * 75) / 100);
        uint256 good = k.getRate();
        uint256 tol = k.DEFAULT_TOL();
        uint256 mi = k.MAX_ITER();

        // A subsequent bad-bracket sync reverts; the previously published rate is unchanged (not overwritten).
        vm.expectRevert();
        k.sync((N * 75) / 100, 3 * N, 4 * N, tol, mi);
        assertEq(k.getRate(), good, "failed solve does not overwrite the published rate with a stale/boundary value");
    }
}
