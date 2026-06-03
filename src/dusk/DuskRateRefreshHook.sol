// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskKernel } from "./DuskKernel.sol";
import { ISeniorNavSource } from "./interfaces/ISeniorNavSource.sol";
import { IHooks } from "@balancer-labs/v3-interfaces/contracts/vault/IHooks.sol";
import {
    AddLiquidityKind,
    AfterSwapParams,
    HookFlags,
    LiquidityManagement,
    PoolSwapParams,
    RemoveLiquidityKind,
    TokenConfig,
    TokenType
} from "@balancer-labs/v3-interfaces/contracts/vault/VaultTypes.sol";

/**
 * @title DuskRateRefreshHook
 * @notice Balancer V3 hook that re-solves and re-publishes the senior rate in the SAME transaction as every
 *         rate-consuming operation, so the Vault's post-hook rate reload consumes a fresh rate, not a stale cache.
 *
 * @dev The rate-freshness fix. For a swap, add, or remove the Vault loads balances and rates (calls `getRate()`), then
 *      calls the before-operation hook, then calls `reloadBalancesAndRates` (calls `getRate()` AGAIN), and the
 *      operation math consumes the RELOADED value. A hook that re-solves the fixed point from the CURRENT senior NAV
 *      and writes the rate before returning therefore controls the rate the operation uses. This hook does exactly
 *      that for all three before-operation callbacks.
 *
 *      The four conditions that make this safe (each load-bearing; the original cached design stated none):
 *        1. Register all three before-hooks. The reload is inside the `if (shouldCall<Op>Hook())` branch in the Vault,
 *           so an unregistered hook skips the reload and the operation consumes the stale pre-hook rate. `getHookFlags`
 *           advertises all three; `onRegister` additionally asserts they are set (the before-SWAP one matters most: the
 *           swap is what gets exploited).
 *        2. `getRate()` must not hard-revert on staleness; it is read once BEFORE this hook runs. The safety check is
 *           in the solve: `DuskKernel.sync` reverts on a bad bracket, non-convergence, residual over tolerance, or a
 *           degenerate loop gain, which reverts the whole operation. `getRate()` reverts only when uninitialized.
 *        3. Read a LIVE, VALID senior NAV. `_refresh` reads `NAV_SOURCE.currentSeniorNav()` each call and REVERTS if
 *           it is invalid or older than `MAX_NAV_STALENESS`, rather than letting the operation proceed on a stale
 *           cached rate. The residual freshness limit is then the source's own quality and manipulation-resistance.
 *        4. The solve is self-contained: `DuskKernel` applies the trial rate to the raw balances itself and computes
 *           the invariant directly, with no `getCurrentLiveBalances` / `getRate` / oracle re-entrancy. The kernel's
 *           `_solving` sentinel makes any mid-solve `getRate()` revert.
 *
 *      Paths that do NOT route through this hook (a production deployment must account for both):
 *        - `removeLiquidityRecovery` is `onlyInRecoveryMode`, redeems a pro-rata slice of the RAW token balances, and
 *          calls NO before-hook and NO rate provider (it does not read rates in Recovery Mode). It therefore cannot
 *          consume a stale senior rate (it never reads one); the stale-rate drain does not apply. It is a recovery-only
 *          path, restricted to governance (or permissionless only when the pool/Vault is paused). Confirmed safe
 *          against the stale-rate drain; documented rather than disabled.
 *        - View reads of the rate (`getRate()` directly, `getBptRate`, `getCurrentLiveBalances`) return the cached
 *          value with NO hook refresh. They are not fund-moving for Dusk's own pool, but any THIRD PARTY that consumes
 *          the senior token rate or the Dusk BPT rate as its own oracle would read a value that is fresh only as of the
 *          last operation's solve. Document that staleness bound for any such consumer.
 *
 *      Production notes. This hook drives `DuskKernel.syncDefault`, which solves with the pool-supported bracket and
 *      reverts. The kernel reads the current raw pool composition from its pool-state source at solve time when
 *      one is wired (`DuskKernel.setPoolStateSource`). `KERNEL`, `NAV_SOURCE`, `VAULT` and the registration
 *      expectations are immutable, set at deployment: they are not mutable risk parameters, so there is no governance
 *      surface on this contract. `onlyVault` restricts the callbacks to the registered Vault.
 */
contract DuskRateRefreshHook is IHooks {
    /**
     * @notice Deployment-time registration expectations and the NAV staleness bound (all immutable; no setters).
     * @param expectedSenior The senior share token; `onRegister` requires it be `WITH_RATE` with the kernel as its rate
     *        provider. Must be set (nonzero) for registration to succeed.
     * @param expectedQuote The quote token; `onRegister` requires it be the pool's other token. Must be set.
     * @param expectedFactory The trusted pool factory; `onRegister` requires `factory == expectedFactory` when set.
     *        `address(0)` disables the factory check (reference only; production should set it).
     * @param maxNavStalenessSeconds The hook reverts when the senior NAV is older than this.
     */
    struct RegistrationConfig {
        address expectedSenior;
        address expectedQuote;
        address expectedFactory;
        uint256 maxNavStalenessSeconds;
    }

    DuskKernel public immutable KERNEL;
    ISeniorNavSource public immutable NAV_SOURCE;
    address public immutable VAULT;

    address public immutable EXPECTED_SENIOR;
    address public immutable EXPECTED_QUOTE;
    address public immutable EXPECTED_FACTORY;
    uint256 public immutable MAX_NAV_STALENESS;

    /**
     * @notice The pool this hook is bound to, set on the first `onRegister`. The kernel is pool-specific, so the hook
     *         serves exactly one pool; a second registration for a different pool reverts.
     */
    address public pool;

    /// @notice Emitted on each in-transaction refresh, so tests can assert the hook re-solved before the reload.
    event RateRefreshed(address indexed caller, uint256 stRaw, uint256 seniorRateWAD, uint256 solvedStEff);
    /// @notice Emitted once when the hook binds to its pool at registration.
    event Registered(address indexed pool, address indexed factory);

    error OnlyVault(address caller);
    error AlreadyBoundToPool(address boundPool);
    error UnexpectedFactory(address factory);
    error UnexpectedTokenCount(uint256 count);
    error UnexpectedToken(address token);
    error SeniorTokenMissing();
    error QuoteTokenMissing();
    error SeniorNotWithRate();
    error SeniorRateProviderMismatch(address rateProvider);
    error MissingBeforeHookFlags();
    error SeniorNavInvalid();
    error SeniorNavStale(uint256 asOfTimestamp, uint256 nowTimestamp);

    /// @dev Restrict the rate-consuming callbacks to the registered Vault, as Balancer hooks must.
    modifier onlyVault() {
        if (msg.sender != VAULT) revert OnlyVault(msg.sender);
        _;
    }

    constructor(DuskKernel kernel, ISeniorNavSource navSource, address vault, RegistrationConfig memory reg) {
        KERNEL = kernel;
        NAV_SOURCE = navSource;
        VAULT = vault;
        EXPECTED_SENIOR = reg.expectedSenior;
        EXPECTED_QUOTE = reg.expectedQuote;
        EXPECTED_FACTORY = reg.expectedFactory;
        MAX_NAV_STALENESS = reg.maxNavStalenessSeconds;
    }

    // ============================================================ the refresh (shared by all three before-hooks)

    /**
     * @notice Read the live senior NAV and re-solve + re-publish the rate. Reverts the whole operation on an invalid or
     *         stale NAV, or on a failed solve, rather than letting the operation consume a stale or out-of-band rate.
     */
    function _refresh() internal returns (uint256 seniorRateWAD) {
        ISeniorNavSource.SeniorNav memory nav = NAV_SOURCE.currentSeniorNav();
        if (!nav.valid) revert SeniorNavInvalid();
        if (block.timestamp > nav.asOfTimestamp + MAX_NAV_STALENESS) {
            revert SeniorNavStale(nav.asOfTimestamp, block.timestamp);
        }
        // syncDefault reverts on a bad bracket / non-convergence / degenerate loop gain.
        DuskKernel.SolveResult memory r = KERNEL.syncDefault(nav.rawNAV);
        emit RateRefreshed(msg.sender, nav.rawNAV, r.seniorRateWAD, r.solvedStEff);
        return r.seniorRateWAD;
    }

    // ============================================================ registration + advertised flags

    /**
     * @inheritdoc IHooks
     * @dev Production registration validation. `onlyVault`, since the Vault is the registrar; this also stops an
     *      attacker front-running registration to bind the hook to a wrong pool. Binds the hook to a single pool and
     *      checks, as far as the registration API allows: the trusted factory (when configured); exactly the senior +
     *      quote tokens; the senior token is `WITH_RATE` with the kernel as its rate provider (so the senior rate
     *      enters through token-rate scaling); and that this hook advertises all three before-operation flags
     *      (condition 1). What the API cannot prove here is a deployment-checklist item: the external E-CLP price
     *      convention `[1, 1]`, and that the senior NAV source and pool-state source point at this pool.
     */
    function onRegister(address factory, address pool_, TokenConfig[] memory tokenConfig, LiquidityManagement calldata) external onlyVault returns (bool) {
        if (pool != address(0) && pool != pool_) revert AlreadyBoundToPool(pool);
        if (EXPECTED_FACTORY != address(0) && factory != EXPECTED_FACTORY) revert UnexpectedFactory(factory);
        if (tokenConfig.length != 2) revert UnexpectedTokenCount(tokenConfig.length);

        bool seniorFound;
        bool quoteFound;
        for (uint256 i = 0; i < tokenConfig.length; ++i) {
            address token = address(tokenConfig[i].token);
            if (token == EXPECTED_SENIOR) {
                seniorFound = true;
                if (tokenConfig[i].tokenType != TokenType.WITH_RATE) revert SeniorNotWithRate();
                if (address(tokenConfig[i].rateProvider) != address(KERNEL)) {
                    revert SeniorRateProviderMismatch(address(tokenConfig[i].rateProvider));
                }
            } else if (token == EXPECTED_QUOTE) {
                quoteFound = true;
            } else {
                revert UnexpectedToken(token);
            }
        }
        if (!seniorFound) revert SeniorTokenMissing();
        if (!quoteFound) revert QuoteTokenMissing();

        // Condition 1, enforced at registration: this hook must advertise all three before-operation flags, else the
        // Vault skips the post-hook rate reload for the un-advertised path and that operation consumes a stale rate.
        HookFlags memory f = _hookFlags();
        if (!(f.shouldCallBeforeSwap && f.shouldCallBeforeAddLiquidity && f.shouldCallBeforeRemoveLiquidity)) {
            revert MissingBeforeHookFlags();
        }

        pool = pool_;
        emit Registered(pool_, factory);
        return true;
    }

    /**
     * @inheritdoc IHooks
     * @dev Condition 1: advertise ALL THREE before-operation hooks so the Vault performs the post-hook rate reload on
     *      every rate-consuming path. Omitting any one leaves that path consuming the stale pre-hook rate.
     */
    function getHookFlags() external pure returns (HookFlags memory) {
        return _hookFlags();
    }

    /// @dev The advertised flags, shared by `getHookFlags` and the `onRegister` self-check.
    function _hookFlags() internal pure returns (HookFlags memory flags) {
        flags.shouldCallBeforeSwap = true;
        flags.shouldCallBeforeAddLiquidity = true;
        flags.shouldCallBeforeRemoveLiquidity = true;
    }

    // ============================================================ before-operation hooks (refresh, then proceed)

    /// @inheritdoc IHooks
    function onBeforeSwap(PoolSwapParams calldata, address) external onlyVault returns (bool) {
        _refresh();
        return true;
    }

    /// @inheritdoc IHooks
    function onBeforeAddLiquidity(
        address,
        address,
        AddLiquidityKind,
        uint256[] memory,
        uint256,
        uint256[] memory,
        bytes memory
    )
        external
        onlyVault
        returns (bool)
    {
        _refresh();
        return true;
    }

    /// @inheritdoc IHooks
    function onBeforeRemoveLiquidity(
        address,
        address,
        RemoveLiquidityKind,
        uint256,
        uint256[] memory,
        uint256[] memory,
        bytes memory
    )
        external
        onlyVault
        returns (bool)
    {
        _refresh();
        return true;
    }

    // ============================================================ unused IHooks callbacks (safe defaults)

    /// @inheritdoc IHooks
    function onBeforeInitialize(uint256[] memory, bytes memory) external pure returns (bool) {
        return false;
    }

    /// @inheritdoc IHooks
    function onAfterInitialize(uint256[] memory, uint256, bytes memory) external pure returns (bool) {
        return false;
    }

    /// @inheritdoc IHooks
    function onAfterAddLiquidity(
        address,
        address,
        AddLiquidityKind,
        uint256[] memory,
        uint256[] memory amountsInRaw,
        uint256,
        uint256[] memory,
        bytes memory
    )
        external
        pure
        returns (bool, uint256[] memory)
    {
        return (false, amountsInRaw);
    }

    /// @inheritdoc IHooks
    function onAfterRemoveLiquidity(
        address,
        address,
        RemoveLiquidityKind,
        uint256,
        uint256[] memory,
        uint256[] memory amountsOutRaw,
        uint256[] memory,
        bytes memory
    )
        external
        pure
        returns (bool, uint256[] memory)
    {
        return (false, amountsOutRaw);
    }

    /// @inheritdoc IHooks
    function onAfterSwap(AfterSwapParams calldata) external pure returns (bool, uint256) {
        return (false, 0);
    }

    /// @inheritdoc IHooks
    function onComputeDynamicSwapFeePercentage(PoolSwapParams calldata, address, uint256) external pure returns (bool, uint256) {
        return (false, 0);
    }
}
