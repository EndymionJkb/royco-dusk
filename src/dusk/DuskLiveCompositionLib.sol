// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title DuskLiveCompositionLib
 * @notice DIAGNOSTIC-ONLY realizability quantities for the junior BPT buffer. Read-only with respect to the NAV, the
 *         rate, and the solve: nothing here feeds into coverage, utilization, max-deposit, or max-withdraw.
 *
 * @dev Why this exists, and why it changes nothing. Fair valuation (`P_A`) is composition-blind on purpose; that
 *      blindness is its single-swap manipulation resistance. When seniors exit by selling shares into the pool, the
 *      live pool drains of stables and fills with senior shares, while the fair reconstruction still reports a
 *      balanced, stable-heavy split. The TOTAL value is correct (a swap conserves the invariant `L`, so
 *      `JT_live_raw == P_A`), so the accounting is right; what is overstated is the realizable UNCORRELATED
 *      (stablecoin) capital the buffer implies. The design rejects an instantaneous `min(fair, live)` cap: against a
 *      pure swap it is a near no-op (only the small `JT_live_ext` difference moves), and it reintroduces the
 *      swap-manipulability and griefing the fair value was chosen to avoid. The correct tool is `beta`, calibrated to
 *      the worst-case senior-share weight the junior BPT can reach. These numbers exist so a market can MEASURE the
 *      realizability gap (to set `beta`, or to feed an OPTIONAL time-weighted composition-health check that is itself
 *      out of scope for this reference).
 */
library DuskLiveCompositionLib {
    uint256 internal constant WAD = 1e18;

    struct Composition {
        uint256 jtRawFair; // P_A(y*): junior's fair BPT total. Equals JT_live_raw because a swap conserves L.
        uint256 fairSeniorReserve; // junior's fair senior-leg credit at external price 1 (f * seniorReserveNavFair)
        uint256 fairQuoteReserve; // junior's fair quote (stable) credit at external price 1 (jtRawFair - fairSenior)
        uint256 liveQuoteFloor; // REALIZABLE-STABLE FLOOR: junior's pro-rata claim on the LIVE quote (stable) leg
        uint256 jtLiveExt; // junior's LIVE total with in-pool senior shares marked at y_raw (the only min-cap comparand)
    }

    /**
     * @notice Build the diagnostic composition from the fair reserves and the live balances. Pure; affects nothing.
     * @param jtRawFair               `P_A(y*)`, the junior's fair BPT total (== JT_live_raw).
     * @param seniorReserveNavFairWhole Whole-pool fair senior leg at price 1 (`L * yHat(1)`).
     * @param liveQuoteWhole          Whole-pool LIVE quote (stable) leg, scaled (`bQuoteRaw * quoteRate / WAD`).
     * @param bSeniorRaw              In-pool senior-share count.
     * @param stRaw                   Senior raw NAV, so the raw backing rate is `y_raw = stRaw / N`.
     * @param totalSeniorShareSupply  `N`.
     * @param juniorBpt               Junior tranche's BPT holding.
     * @param bptTotalSupply          Pool BPT total supply.
     */
    function composition(
        uint256 jtRawFair,
        uint256 seniorReserveNavFairWhole,
        uint256 liveQuoteWhole,
        uint256 bSeniorRaw,
        uint256 stRaw,
        uint256 totalSeniorShareSupply,
        uint256 juniorBpt,
        uint256 bptTotalSupply
    )
        internal
        pure
        returns (Composition memory c)
    {
        c.jtRawFair = jtRawFair;

        // Junior's pro-rata claim factor f = juniorBpt / bptTotalSupply, applied to whole-pool quantities.
        c.fairSeniorReserve = Math.mulDiv(seniorReserveNavFairWhole, juniorBpt, bptTotalSupply, Math.Rounding.Floor);
        c.fairQuoteReserve = jtRawFair > c.fairSeniorReserve ? jtRawFair - c.fairSeniorReserve : 0;
        c.liveQuoteFloor = Math.mulDiv(liveQuoteWhole, juniorBpt, bptTotalSupply, Math.Rounding.Floor);

        // JT_live_ext: the live quote (at face) plus the in-pool senior shares marked at y_raw = stRaw / N (raw
        // backing), junior's pro-rata claim. This is what an instantaneous min-cap would compare to P_A; the design
        // doc shows the difference is a few percent (a near no-op) versus the ~100% realizable-stable gap above.
        uint256 seniorAtRawWhole = Math.mulDiv(bSeniorRaw, stRaw, totalSeniorShareSupply, Math.Rounding.Floor);
        uint256 liveExtWhole = liveQuoteWhole + seniorAtRawWhole;
        c.jtLiveExt = Math.mulDiv(liveExtWhole, juniorBpt, bptTotalSupply, Math.Rounding.Floor);
    }
}
