// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

/**
 * @title ISeniorNavSource
 * @notice The LIVE senior tranche RAW (underlying) NAV, read inside the rate-refresh hook before each rate-consuming
 *         operation. This is condition 3 of the rate-freshness fix: the Balancer plumbing guarantees the hook runs
 *         before the consumed rate, but it does NOT make the senior NAV the hook reads current. The residual freshness
 *         limit once the plumbing is correct is the quality and manipulation-resistance of THIS source (a Chainlink
 *         feed, an ERC4626 `convertToAssets`, a virtual price, and so on), which is a per-market kernel concern.
 * @dev RAW, not effective. This returns the senior tranche's RAW underlying NAV (the senior's own PnL). The kernel
 *      derives the senior EFFECTIVE NAV from it through the Royco waterfall during the solve; the source must NOT
 *      pre-apply coverage. The required guarantee the hook enforces: the hook must solve from the CURRENT senior raw
 *      NAV, or the operation must revert.
 *
 *      Validity and staleness. `valid` lets the source signal that it cannot currently produce a trustworthy NAV (feed
 *      down, sequencer outage, circuit breaker, uninitialized), and `asOfTimestamp` lets the hook bound staleness. The
 *      hook reverts the whole operation when `valid == false` or when `block.timestamp - asOfTimestamp` exceeds the
 *      hook's configured `maxNavStalenessSeconds`, rather than letting the operation consume the previously cached rate.
 *      A source that has no meaningful timestamp (e.g. an on-chain `convertToAssets` that is fresh by construction)
 *      should return `asOfTimestamp = block.timestamp` and a market should set a generous staleness bound.
 */
interface ISeniorNavSource {
    /**
     * @notice A senior raw NAV reading with explicit validity and as-of semantics.
     * @param rawNAV The senior tranche RAW (underlying) NAV, in NAV-wei. Meaningful only when `valid` is true.
     * @param asOfTimestamp The block timestamp the reading is current as of (for the hook's staleness bound).
     * @param valid False when the source cannot currently produce a trustworthy NAV; the hook MUST revert.
     */
    struct SeniorNav {
        uint256 rawNAV;
        uint256 asOfTimestamp;
        bool valid;
    }

    /// @return nav The current senior raw NAV reading (raw underlying value, with validity and as-of timestamp).
    function currentSeniorNav() external view returns (SeniorNav memory nav);
}
