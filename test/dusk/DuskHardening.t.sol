// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { IDuskPoolStateSource } from "../../src/dusk/interfaces/IDuskPoolStateSource.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";

import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { IAccessManaged } from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

/**
 * @notice Settable mock pool-state source. Stands in for the production adapter, which would assemble the same fields
 *         from the Vault's RAW getters (`getPoolTokenInfo` + `totalSupply` + the junior BPT balance + the senior
 *         supply), never from a rate-recursive getter.
 */
contract MockDuskPoolStateSource is IDuskPoolStateSource {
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
 * @notice Production-hardening tests for the kernel: solve-time pool-state refresh (raw balances), governance on the
 *         risk parameters and the rate-update path, and the bootstrap / zero-supply policy.
 */
contract DuskHardeningTest is DuskTestBase {
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;

    address internal constant ATTACKER = address(0xBEEF);

    function setUp() public {
        _deployAccountantNoFee();
    }

    function _wide() internal pure returns (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) {
        return wideParams();
    }

    function _poolState(
        uint256 bQuoteRaw,
        uint256 bSeniorRaw,
        uint256 juniorBpt,
        uint256 bptTotalSupply,
        uint256 totalSeniorShareSupply
    )
        internal
        pure
        returns (IDuskPoolStateSource.DuskPoolState memory)
    {
        return IDuskPoolStateSource.DuskPoolState({
            bQuoteRaw: bQuoteRaw,
            quoteRateWAD: WAD,
            bSeniorRaw: bSeniorRaw,
            juniorBpt: juniorBpt,
            bptTotalSupply: bptTotalSupply,
            totalSeniorShareSupply: totalSeniorShareSupply
        });
    }

    // ============================================================ 1. solve-time raw-balance refresh from the source

    /**
     * @notice `sync` refreshes the working config from the pool-state source before solving: a successful sync copies
     *         the source's (different) balances into the kernel config, and the rate solves against them.
     */
    function test_poolStateSource_refreshAppliedToConfig() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();

        // Deploy with config A (quote = 1000); the source returns config B (quote = 3000), same N, healthy loop gain.
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        assertEq(kernel.config().bQuoteRaw, B_Q, "config starts at A (quote = 1000)");

        // Seed the accountant checkpoint at par for config B (P_A(WAD) under B), so the post-refresh solve converges.
        DuskKernel tmpB = _deployKernel(address(accountant), makeConfig(3000e18, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, tmpB.previewJuniorRawNav(WAD));

        MockDuskPoolStateSource source = new MockDuskPoolStateSource(_poolState(3000e18, B_S, 1e18, 1e18, N));
        kernel.setPoolStateSource(source);
        assertEq(kernel.poolStateSource(), address(source), "source wired");

        DuskKernel.SolveResult memory r = kernel.syncDefault(N); // at par
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "solve ok against refreshed config");
        assertEq(kernel.config().bQuoteRaw, 3000e18, "config refreshed from the source (quote now 3000)");
        assertApproxEqAbs(kernel.getRate(), WAD, 1e15, "par solve at par stRaw");
    }

    /**
     * @notice The refresh feeds the loop-gain guard: a degenerate config supplied by the source is rejected even
     *         though the kernel was deployed with a healthy config. This proves the guard reads the refreshed (source)
     *         values.
     */
    function test_poolStateSource_feedsLoopGainGuard() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();

        // Deploy healthy (phi = 0.4); the source returns the degenerate corner f = phi = 1 (loop gain == WAD).
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        assertEq(kernel.loopGainWad(), 0.4e18, "deployed config is healthy (0.4)");
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));

        MockDuskPoolStateSource source = new MockDuskPoolStateSource(_poolState(B_Q, B_S, 1e18, 1e18, B_S)); // N == bSeniorRaw
        kernel.setPoolStateSource(source);

        // syncDefault refreshes to the degenerate config and the guard (which now sees f = phi = 1) fails closed.
        vm.expectRevert(abi.encodeWithSelector(DuskKernel.LoopGainExceeded.selector, WAD, WAD));
        kernel.syncDefault((B_S * 60) / 100);
    }

    // ============================================================ 4. governance on risk parameters / rate updates

    function test_setMaxLoopGain_onlyAuthorized() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);

        // Unauthorized caller: reverts.
        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, ATTACKER));
        kernel.setMaxLoopGainWad(0.9e18);

        // Authorized (this test is the AccessManager admin): succeeds and emits.
        vm.expectEmit(false, false, false, true, address(kernel));
        emit DuskKernel.MaxLoopGainSet(0.9e18);
        kernel.setMaxLoopGainWad(0.9e18);
        assertEq(kernel.maxLoopGainWad(), 0.9e18, "admin set the ceiling");
    }

    function test_setMaxLoopGain_rejectsZeroButAllowsHighDeliberately() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);

        // Zero is nonsensical (rejects every config): reverts.
        vm.expectRevert(DuskKernel.InvalidMaxLoopGain.selector);
        kernel.setMaxLoopGainWad(0);

        // A value at/above WAD is deliberate (disables the guard, since f*phi <= WAD); it is allowed.
        kernel.setMaxLoopGainWad(2 * WAD);
        assertEq(kernel.maxLoopGainWad(), 2 * WAD, "high ceiling allowed (deliberate)");
        assertTrue(kernel.loopGainOk(), "guard never binds above the f*phi range");
    }

    function test_setPoolStateSource_and_hook_onlyAuthorized() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);

        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, ATTACKER));
        kernel.setPoolStateSource(IDuskPoolStateSource(address(0xCAFE)));

        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, ATTACKER));
        kernel.setRateRefreshHook(address(0xCAFE));

        // Admin can set both.
        kernel.setRateRefreshHook(address(0xABCD));
        assertEq(kernel.rateRefreshHook(), address(0xABCD), "admin set the hook");
    }

    /**
     * @notice `sync` / `syncDefault` are gated to the rate-refresh hook or the authority: an arbitrary caller cannot
     *         publish a rate from a fabricated stRaw, while the registered hook (and the admin) can.
     */
    function test_sync_onlyRateUpdaterOrAuthority() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));

        // Arbitrary caller: rejected.
        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, ATTACKER));
        kernel.syncDefault((N * 75) / 100);

        // The designated hook can drive it (the kernel short-circuits the auth check for the hook address).
        kernel.setRateRefreshHook(ATTACKER); // use ATTACKER as the stand-in hook address
        vm.prank(ATTACKER);
        DuskKernel.SolveResult memory r = kernel.syncDefault((N * 75) / 100);
        assertEq(uint8(r.status), uint8(DuskKernel.SolveStatus.OK), "designated hook drives sync");

        // The authority admin (this contract) can always drive it too.
        kernel.syncDefault((N * 50) / 100);
        assertTrue(kernel.rateInitialized(), "admin drove sync");
    }

    // ============================================================ 6. bootstrap / zero-supply / uninitialized rate

    function test_getRate_revertsUninitialized() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        vm.expectRevert(DuskKernel.RateNotInitialized.selector);
        kernel.getRate();
    }

    function test_initializeRateAtPar_seedsParOnce_authorizedOnly() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);

        // Unauthorized bootstrap: reverts.
        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, ATTACKER));
        kernel.initializeRateAtPar();

        // Admin bootstrap: getRate returns par and the rate is initialized (so vault.initialize can load it).
        vm.expectEmit(false, false, false, true, address(kernel));
        emit DuskKernel.RateInitializedAtPar(WAD);
        kernel.initializeRateAtPar();
        assertTrue(kernel.rateInitialized(), "rate initialized after bootstrap");
        assertEq(kernel.getRate(), WAD, "getRate == par after bootstrap");

        // One-time: a second bootstrap reverts.
        vm.expectRevert(DuskKernel.RateAlreadyInitialized.selector);
        kernel.initializeRateAtPar();
    }

    /// @notice After bootstrap, the first solve replaces par with the solved rate (the post-initialization operation).
    function test_bootstrapThenSolveReplacesPar() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));

        kernel.initializeRateAtPar();
        assertEq(kernel.getRate(), WAD, "par before the first solve");

        kernel.syncDefault((N * 15) / 100); // deep loss => solved rate < par
        assertLt(kernel.getRate(), WAD, "first solve replaced par with the solved rate");
    }

    function test_sync_revertsOnZeroN() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        // N == 0: the rate is undefined; the solve fails closed (rather than dividing by zero).
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, 0), p, d);
        vm.expectRevert(DuskKernel.NoSeniorSupply.selector);
        kernel.syncDefault(0);
    }

    function test_poolStateSource_zeroN_failsClosed() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        // Healthy deployed config, but the source reports N == 0: the refresh propagates it and the solve fails closed.
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        MockDuskPoolStateSource source = new MockDuskPoolStateSource(_poolState(B_Q, 0, 1e18, 1e18, 0));
        kernel.setPoolStateSource(source);
        vm.expectRevert(DuskKernel.NoSeniorSupply.selector);
        kernel.syncDefault(0);
    }

    /// @notice A failed refresh (out-of-band solve) reverts and does NOT overwrite a previously published rate.
    function test_failedRefresh_doesNotOverwriteCache() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = _wide();
        DuskKernel kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));

        // Publish a good rate first.
        kernel.syncDefault((N * 75) / 100);
        uint256 good = kernel.getRate();
        uint256 tol = kernel.DEFAULT_TOL();
        uint256 mi = kernel.MAX_ITER();

        // A bad-bracket sync (no sign change) reverts; the previously published rate is unchanged.
        vm.expectRevert(abi.encodeWithSelector(DuskKernel.SolveFailed.selector, DuskKernel.SolveStatus.NO_SIGN_CHANGE));
        kernel.sync((N * 75) / 100, 3 * N, 4 * N, tol, mi);
        assertEq(kernel.getRate(), good, "failed refresh did not overwrite the cached rate");
    }
}
