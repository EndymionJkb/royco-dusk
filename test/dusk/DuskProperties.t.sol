// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskCoverageLib } from "../../src/dusk/DuskCoverageLib.sol";
import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/// @notice Fuzz / property tests for the Dusk Design A prototype.
contract DuskPropertiesTest is DuskTestBase {
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;

    DuskKernel internal kernel;

    function setUp() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x >= 0 ? uint256(x) : uint256(-x);
    }

    // ---- P_A(rate) is monotone non-decreasing in the rate ----
    function testFuzz_PA_monotoneInRate(uint256 r1, uint256 r2) public view {
        r1 = bound(r1, 0.4e18, 2.5e18);
        r2 = bound(r2, 0.4e18, 2.5e18);
        if (r1 > r2) (r1, r2) = (r2, r1);
        assertLe(kernel.previewJuniorRawNav(r1), kernel.previewJuniorRawNav(r2), "P_A monotone non-decreasing");
    }

    // ---- E(x) = F(P_A(x/N)) - x is monotone non-increasing (single crossing) ----
    function testFuzz_E_monotoneDecreasing(uint256 stRawFrac, uint256 x1, uint256 x2) public {
        uint256 stRaw = bound(stRawFrac, N / 10, 2 * N);
        x1 = bound(x1, N / 2, 2 * N);
        x2 = bound(x2, N / 2, 2 * N);
        if (x1 > x2) (x1, x2) = (x2, x1);
        int256 e1 = kernel.residualAt(stRaw, x1);
        int256 e2 = kernel.residualAt(stRaw, x2);
        assertGe(e1, e2, "E non-increasing in x (so it has a single crossing)");
    }

    // ---- the solver always converges (small residual) or fails closed; it never reverts in-range ----
    function testFuzz_solverConvergesOrFailsClosed(uint256 stRawFrac) public {
        uint256 stRaw = bound(stRawFrac, N / 20, 3 * N);
        DuskKernel.SolveResult memory r = kernel.previewSolveDefault(stRaw);
        if (uint8(r.status) == uint8(DuskKernel.SolveStatus.OK)) {
            assertLe(_abs(r.residual), 1e9, "OK => residual within default tol");
            // A published rate is internally consistent.
            assertEq(r.seniorRateWAD, (r.solvedStEff * WAD) / N, "rate consistency");
        }
        // Else: a non-OK status is a fail-closed outcome (no revert, no rate published).
    }

    // ---- diagnostic V_S is bounded by P_A(y*): it is a sub-part of the BPT value, never an addition ----
    function testFuzz_VS_leq_PA(uint256 stRawFrac) public {
        uint256 stRaw = bound(stRawFrac, N / 10, N); // impairment regime where coverage may be provided
        DuskKernel.SolveResult memory r = kernel.previewSolveDefault(stRaw);
        if (uint8(r.status) != uint8(DuskKernel.SolveStatus.OK)) return;
        uint256 seniorFair = kernel.previewSeniorReserveNavFair(r.seniorRateWAD);
        uint256 vS = DuskCoverageLib.phantomVS(seniorFair, 1e18, 1e18, r.solvedStEff, stRaw);
        assertLe(vS, r.jtRaw, "diagnostic V_S <= P_A(y*)");
    }

    // ---- V_S > 0 exactly when the senior is propped above its raw backing (y* > y_raw) ----
    function testFuzz_VS_positiveIffPropped(uint256 stRawFrac) public {
        uint256 stRaw = bound(stRawFrac, N / 20, 2 * N);
        DuskKernel.SolveResult memory r = kernel.previewSolveDefault(stRaw);
        if (uint8(r.status) != uint8(DuskKernel.SolveStatus.OK)) return;
        uint256 seniorFair = kernel.previewSeniorReserveNavFair(r.seniorRateWAD);
        uint256 vS = DuskCoverageLib.phantomVS(seniorFair, 1e18, 1e18, r.solvedStEff, stRaw);
        if (r.solvedStEff > stRaw) {
            assertGt(vS, 0, "propped (stEff>stRaw) => V_S>0");
        } else {
            assertEq(vS, 0, "not propped => V_S==0");
        }
    }

    // ---- the kernel's coverage verdict uses the accountant's post-waterfall jtEff (no phantom strip) ----
    function testFuzz_previewCoverageMatchesAccountant(uint256 stRawFrac) public {
        uint256 stRaw = bound(stRawFrac, N / 10, 2 * N);
        DuskKernel.CoverageView memory v = kernel.previewCoverage(stRaw);
        if (uint8(v.status) != uint8(DuskKernel.SolveStatus.OK)) return;
        SyncedAccountingState memory s = accountant.previewSyncTrancheAccounting(toNAVUnits(stRaw), toNAVUnits(v.jtRaw));
        assertEq(v.utilizationWAD, s.utilizationWAD, "kernel utilization == accountant utilization (jtEff buffer)");
        assertEq(v.coverageSatisfied, s.utilizationWAD <= WAD, "kernel verdict == accountant verdict");
    }

    // ---- edge: low-liquidity (small but realistic) balances do not break the valuation ----
    // NOTE: ultra-dust balances (~1e6 wei == 1e-12 token) can underflow the ROUND_DOWN invariant `inv - err` because
    // the additive error term can exceed the tiny invariant. Balancer enforces minimum pool balances, so this is a
    // documented floor, not a production path. 1e15 wei (1e-3 token) is comfortably above it.
    function test_edge_lowLiquidity() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel k = _deployKernel(address(accountant), makeConfig(1e15, WAD, 1e15, 1e18, 1e18, 2e15), p, d);
        uint256 pa = k.previewJuniorRawNav(WAD);
        assertGt(pa, 0, "P_A positive for low-liquidity balances");
    }

    // ---- edge: all senior shares are in the pool (phi = 1, b_s_raw == N): the loop-gain corner g = f*phi = 1 ----
    // The pure solver (previewSolveDefault) is unguarded and either converges or fails closed here; the publish path
    // (sync) would fail closed at this corner via the loop-gain guard. See DuskLoopGain.t.sol.
    function test_edge_allSeniorInPool() public {
        _deployAccountantNoFee(); // fresh accountant for an independent checkpoint
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        uint256 n = B_S; // phi = b_s/N = 1
        DuskKernel k = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, n), p, d);
        _seedCheckpoint(n, k.previewJuniorRawNav(WAD));
        DuskKernel.SolveResult memory r = k.previewSolveDefault((n * 60) / 100); // senior -40%
        // Either converges or fails closed (high self-coverage can push the equilibrium outside the bracket).
        if (uint8(r.status) == uint8(DuskKernel.SolveStatus.OK)) {
            assertLe(_abs(r.residual), 1e9, "residual within tol");
        }
    }

    // ---- edge: smallest nonzero supply (N == 1 wei): rate/P_A arithmetic is safe; there is NO +1 virtual share ----
    function test_edge_smallestNonzeroSupply_noDivByZero() public {
        // N is the senior share supply (totalSupply + protocol-fee shares), with NO +1 virtual share. A live market
        // always has nonzero senior supply; production must ensure N > 0 (N == 0 fails closed by reverting). This edge
        // only confirms the rate = stEff * WAD / N and P_A arithmetic are safe at the smallest nonzero N.
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel k = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, 1), p, d);
        uint256 pa = k.previewJuniorRawNav(WAD);
        assertGt(pa, 0, "valuation defined; nonzero N avoids div-by-zero");
    }
}
