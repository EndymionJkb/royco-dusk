// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

/**
 * @title IDuskPoolStateSource
 * @notice The CURRENT raw pool state the kernel solves against, read inside the rate-refresh hook before each
 *         rate-consuming operation. Production must NOT solve from statically configured balances: a senior loss or any
 *         add/remove changes the raw balances and the BPT supply, and a stale snapshot reintroduces the same drain the
 *         rate-refresh hook exists to close.
 * @dev RECURSION SAFETY (the load-bearing constraint). The kernel is the senior token's Balancer rate provider, so its
 *      solve runs while the Vault is mid-operation. A production adapter MUST assemble this snapshot from RAW,
 *      NON-rate-recursive reads, never from a getter that re-invokes a rate provider:
 *
 *        SAFE (raw storage reads, no `getRate()`):
 *          - `getPoolTokenInfo(pool)` -> `balancesRaw` (the raw token balances).
 *          - `totalSupply(pool)`      -> the BPT total supply.
 *          - `IERC20(pool).balanceOf(juniorTranche)` -> the junior tranche's BPT holding.
 *          - the senior share token's `totalSupply()` plus protocol-fee shares minted on the sync -> `N`.
 *
 *        UNSAFE (each calls `getTokenRate()` -> the senior token's `getRate()`, recursing into the kernel mid-solve):
 *          - `getCurrentLiveBalances`, `getPoolData`, `getPoolTokenRates`, `getBptRate`.
 *
 *      Reading any UNSAFE getter from inside the solve trips the kernel's `_solving` re-entrancy sentinel (or worse,
 *      consumes a half-updated rate). `getPoolTokenInfo` returns the raw balance with no rate call; the live-balance
 *      getters route through the rate providers.
 *
 *      The E-CLP params (`alpha`, `beta`, `c`, `s`, `lambda`, derived) are immutable on a Gyro pool, so the kernel
 *      reads them once at construction; only the quantities below change per operation and are read fresh here.
 */
interface IDuskPoolStateSource {
    /**
     * @notice The dynamic solve inputs, all RAW (no rate scaling applied). Mirrors the dynamic fields of
     *         `DuskKernel.PoolConfig`; the kernel copies these into its working config before each solve.
     */
    struct DuskPoolState {
        uint256 bQuoteRaw; // raw quote balance (token0), share/asset-wei
        uint256 quoteRateWAD; // quote token rate (WAD); 1e18 if STANDARD
        uint256 bSeniorRaw; // raw senior-share balance (token1), share-wei
        uint256 juniorBpt; // junior tranche's BPT holding
        uint256 bptTotalSupply; // pool BPT total supply
        uint256 totalSeniorShareSupply; // N: total senior share supply incl. protocol-fee shares
    }

    /// @return state The current raw pool state. MUST be assembled from raw, non-rate-recursive reads (see contract doc).
    function getDuskPoolState() external view returns (DuskPoolState memory state);
}
