// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT } from "../../src/libraries/Units.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/**
 * @notice Accountant shim that forwards `previewSyncTrancheAccounting` to a real accountant but can be put into a
 *         "trap" mode that reverts. The kernel calls this only during the SOLVE, never during getRate(); if getRate()
 *         ever called the accountant, the trap would fire.
 */
contract TrapAccountant {
    IRoycoAccountant public immutable REAL;
    bool public trap;

    constructor(IRoycoAccountant real) {
        REAL = real;
    }

    function setTrap(bool t) external {
        trap = t;
    }

    function previewSyncTrancheAccounting(NAV_UNIT st, NAV_UNIT jt) external view returns (SyncedAccountingState memory) {
        require(!trap, "TRAPPED");
        return REAL.previewSyncTrancheAccounting(st, jt);
    }
}

/// @notice Accountant shim that re-enters the kernel's getRate() mid-solve, to exercise the reentrancy sentinel.
contract ReentrantAccountant {
    IRoycoAccountant public immutable REAL;
    DuskKernel public kernel;

    constructor(IRoycoAccountant real) {
        REAL = real;
    }

    function setKernel(DuskKernel k) external {
        kernel = k;
    }

    function previewSyncTrancheAccounting(NAV_UNIT st, NAV_UNIT jt) external view returns (SyncedAccountingState memory) {
        // Re-enter: read the rate while a solve is in progress. The kernel's sentinel must reject this.
        kernel.getRate();
        return REAL.previewSyncTrancheAccounting(st, jt);
    }
}

contract DuskRateProviderTest is DuskTestBase {
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;

    DuskKernel internal kernel;

    function setUp() public {
        _deployAccountantNoFee();
        // Seed an equilibrium checkpoint on the REAL accountant (this contract is its KERNEL).
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));
    }

    function _stRawImpaired() internal pure returns (uint256) {
        return (N * 15) / 100; // deep loss => partial coverage => a non-trivial solved rate
    }

    // ---- getRate() returns the cached solved rate ----
    function test_getRate_returnsCachedSolvedRate() public {
        DuskKernel.SolveResult memory r = kernel.syncDefault(_stRawImpaired());
        assertTrue(kernel.rateInitialized());
        assertEq(kernel.getRate(), r.seniorRateWAD, "getRate == solved rate");
        assertEq(kernel.getRate(), (r.solvedStEff * WAD) / N, "rate == solvedStEff * WAD / N");
    }

    // ---- getRate() reverts before any sync (never fabricates a rate by solving live) ----
    function test_getRate_revertsBeforeInit() public {
        vm.expectRevert(DuskKernel.RateNotInitialized.selector);
        kernel.getRate();
    }

    // ---- getRate() does NOT call the accountant (proven by the trap) ----
    function test_getRate_doesNotCallAccountant() public {
        TrapAccountant trapAcc = new TrapAccountant(accountant);
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel k = _deployKernel(address(trapAcc), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);

        // Solve once (trap off) to cache the rate.
        k.syncDefault(_stRawImpaired());
        uint256 cached = k.getRate();

        // Arm the trap: any accountant call now reverts. getRate() must still succeed (it reads cache only).
        trapAcc.setTrap(true);
        assertEq(k.getRate(), cached, "getRate works with accountant trapped => it never calls the accountant");

        // And the solve path DOES call the accountant: it must now revert.
        vm.expectRevert(bytes("TRAPPED"));
        k.previewSolveDefault(_stRawImpaired());
    }

    // ---- getRate() is cheap (a storage read), not a live solve ----
    function test_getRate_isCheap() public {
        kernel.syncDefault(_stRawImpaired());
        uint256 g0 = gasleft();
        kernel.getRate();
        uint256 used = g0 - gasleft();
        // A solve calls the accountant ~50+ times (millions of gas). A cached read is a few thousand.
        assertLt(used, 20_000, "getRate must be a cheap cached read");
        emit log_named_uint("getRate gas", used);
    }

    // ---- sync/update computes and stores a new rate; re-sync updates it ----
    function test_sync_updatesCachedRate() public {
        kernel.syncDefault((N * 75) / 100); // moderate loss => rate ~ 1.0
        uint256 r1 = kernel.getRate();
        kernel.syncDefault((N * 15) / 100); // deep loss => rate < 1.0
        uint256 r2 = kernel.getRate();
        assertGt(r1, r2, "deeper loss => lower published rate");
    }

    // ---- the reentrancy sentinel rejects reading the rate mid-solve ----
    function test_getRate_reentrancyGuard() public {
        ReentrantAccountant reAcc = new ReentrantAccountant(accountant);
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        DuskKernel k = _deployKernel(address(reAcc), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        reAcc.setKernel(k);

        // sync() sets the _solving sentinel, then the (reentrant) accountant calls getRate() -> must revert.
        uint256 mi = k.MAX_ITER();
        uint256 stRaw = (N * 15) / 100;
        uint256 lo = N / 2;
        uint256 hi = 2 * N;
        vm.expectRevert(DuskKernel.GetRateReentered.selector);
        k.sync(stRaw, lo, hi, 1e6, mi);
    }
}
