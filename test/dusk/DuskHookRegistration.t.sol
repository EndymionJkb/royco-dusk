// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { DuskRateRefreshHook } from "../../src/dusk/DuskRateRefreshHook.sol";
import { ISeniorNavSource } from "../../src/dusk/interfaces/ISeniorNavSource.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

import { IRateProvider } from "@balancer-labs/v3-interfaces/contracts/solidity-utils/helpers/IRateProvider.sol";
import { LiquidityManagement, PoolSwapParams, TokenConfig, TokenType } from "@balancer-labs/v3-interfaces/contracts/vault/VaultTypes.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Settable senior NAV source with validity / as-of controls, for the hook's fail-closed staleness tests.
contract HookNavSource is ISeniorNavSource {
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
 * @notice Production-hardening tests for the hook: `onRegister` validation and the senior-NAV validity / staleness
 *         fail-closed behavior. The test contract acts as the Vault (`VAULT == address(this)`), so it can drive the
 *         `onlyVault` callbacks directly.
 */
contract DuskHookRegistrationTest is DuskTestBase {
    uint256 internal constant B_Q = 1000e18;
    uint256 internal constant B_S = 1000e18;
    uint256 internal constant N = 2500e18;
    uint256 internal constant STALENESS = 1 hours;

    address internal constant SENIOR = address(0x5E11);
    address internal constant QUOTE = address(0x9401E);
    address internal constant FACTORY = address(0xFAC7);
    address internal constant POOL = address(0xF001); // placeholder pool address (not called)

    DuskKernel internal kernel;
    HookNavSource internal navSource;
    DuskRateRefreshHook internal hook;

    function setUp() public {
        _deployAccountantNoFee();
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        kernel = _deployKernel(address(accountant), makeConfig(B_Q, WAD, B_S, 1e18, 1e18, N), p, d);
        _seedCheckpoint(N, kernel.previewJuniorRawNav(WAD));

        navSource = new HookNavSource(N);
        // VAULT == address(this): this test plays the Vault, so it can call the onlyVault callbacks.
        hook = new DuskRateRefreshHook(
            kernel,
            navSource,
            address(this),
            DuskRateRefreshHook.RegistrationConfig({ expectedSenior: SENIOR, expectedQuote: QUOTE, expectedFactory: FACTORY, maxNavStalenessSeconds: STALENESS })
        );
        kernel.setRateRefreshHook(address(hook));
        kernel.initializeRateAtPar(); // a cached par rate to check "unchanged" against on fail-closed
    }

    // ---- TokenConfig helpers ----

    function _validTokens() internal view returns (TokenConfig[] memory tc) {
        tc = new TokenConfig[](2);
        tc[0] = TokenConfig({ token: IERC20(SENIOR), tokenType: TokenType.WITH_RATE, rateProvider: IRateProvider(address(kernel)), paysYieldFees: false });
        tc[1] = TokenConfig({ token: IERC20(QUOTE), tokenType: TokenType.STANDARD, rateProvider: IRateProvider(address(0)), paysYieldFees: false });
    }

    function _lm() internal pure returns (LiquidityManagement memory lm) {
        return lm; // all flags false
    }

    // ============================================================ 5. onRegister validation

    function test_onRegister_success_bindsPool() public {
        vm.expectEmit(true, true, false, false, address(hook));
        emit DuskRateRefreshHook.Registered(POOL, FACTORY);
        bool ok = hook.onRegister(FACTORY, POOL, _validTokens(), _lm());
        assertTrue(ok, "valid registration returns true");
        assertEq(hook.pool(), POOL, "hook bound to the pool");
    }

    function test_onRegister_onlyVault() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.OnlyVault.selector, address(0xBEEF)));
        hook.onRegister(FACTORY, POOL, _validTokens(), _lm());
    }

    function test_onRegister_wrongFactory_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.UnexpectedFactory.selector, address(0xBAD)));
        hook.onRegister(address(0xBAD), POOL, _validTokens(), _lm());
    }

    function test_onRegister_wrongTokenCount_reverts() public {
        TokenConfig[] memory tc = new TokenConfig[](3);
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.UnexpectedTokenCount.selector, uint256(3)));
        hook.onRegister(FACTORY, POOL, tc, _lm());
    }

    function test_onRegister_seniorNotWithRate_reverts() public {
        TokenConfig[] memory tc = _validTokens();
        tc[0].tokenType = TokenType.STANDARD; // senior must be WITH_RATE
        vm.expectRevert(DuskRateRefreshHook.SeniorNotWithRate.selector);
        hook.onRegister(FACTORY, POOL, tc, _lm());
    }

    function test_onRegister_seniorRateProviderMismatch_reverts() public {
        TokenConfig[] memory tc = _validTokens();
        tc[0].rateProvider = IRateProvider(address(0xDEAD)); // not the kernel
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.SeniorRateProviderMismatch.selector, address(0xDEAD)));
        hook.onRegister(FACTORY, POOL, tc, _lm());
    }

    function test_onRegister_unexpectedToken_reverts() public {
        TokenConfig[] memory tc = _validTokens();
        tc[1].token = IERC20(address(0xABCD)); // neither senior nor quote
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.UnexpectedToken.selector, address(0xABCD)));
        hook.onRegister(FACTORY, POOL, tc, _lm());
    }

    function test_onRegister_rebindDifferentPool_reverts() public {
        hook.onRegister(FACTORY, POOL, _validTokens(), _lm());
        // Re-registering for the same pool is idempotent.
        assertTrue(hook.onRegister(FACTORY, POOL, _validTokens(), _lm()), "same pool re-register ok");
        // A different pool is rejected (the kernel is pool-specific).
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.AlreadyBoundToPool.selector, POOL));
        hook.onRegister(FACTORY, address(0xF00D), _validTokens(), _lm());
    }

    // ============================================================ 2. senior-NAV validity / staleness fail-closed

    /// @notice A valid, fresh NAV lets the before-hook re-solve and republish the rate.
    function test_refresh_validFreshNav_updatesRate() public {
        navSource.set((N * 15) / 100); // a loss => solved rate below par
        PoolSwapParams memory sp;
        hook.onBeforeSwap(sp, POOL); // VAULT == address(this)
        assertLt(kernel.getRate(), WAD, "valid fresh NAV re-solved and lowered the rate");
    }

    /// @notice An invalid NAV fails the before-hook closed; the operation reverts and the cached rate is untouched.
    function test_refresh_invalidNav_failsClosed() public {
        uint256 cached = kernel.getRate();
        navSource.setValid(false);
        PoolSwapParams memory sp;
        vm.expectRevert(DuskRateRefreshHook.SeniorNavInvalid.selector);
        hook.onBeforeSwap(sp, POOL);
        assertEq(kernel.getRate(), cached, "invalid NAV did not overwrite the cached rate");
    }

    /// @notice A stale NAV (older than the bound) fails the before-hook closed; the cached rate is untouched.
    function test_refresh_staleNav_failsClosed() public {
        uint256 cached = kernel.getRate();
        vm.warp(1_000_000);
        navSource.setAsOf(block.timestamp - STALENESS - 1); // just past the staleness bound
        PoolSwapParams memory sp;
        vm.expectRevert(abi.encodeWithSelector(DuskRateRefreshHook.SeniorNavStale.selector, block.timestamp - STALENESS - 1, block.timestamp));
        hook.onBeforeSwap(sp, POOL);
        assertEq(kernel.getRate(), cached, "stale NAV did not overwrite the cached rate");
    }

    /// @notice A NAV exactly at the staleness boundary is still accepted (the bound is inclusive).
    function test_refresh_navAtStalenessBoundary_ok() public {
        navSource.set((N * 15) / 100);
        vm.warp(1_000_000);
        navSource.setAsOf(block.timestamp - STALENESS); // exactly at the bound
        PoolSwapParams memory sp;
        hook.onBeforeSwap(sp, POOL);
        assertLt(kernel.getRate(), WAD, "NAV at the boundary is fresh enough to re-solve");
    }
}
