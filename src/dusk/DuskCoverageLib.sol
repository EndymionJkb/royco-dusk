// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title DuskCoverageLib
 * @notice DIAGNOSTIC self-support ("phantom") value `V_S` for a Balancer-backed junior BPT.
 *
 * @dev IMPORTANT: `V_S` is NOT used to adjust any coverage / utilization / max-deposit / max-withdraw check. An earlier
 *      version of this library subtracted `V_S` from the junior loss-absorption buffer `JT_EFFECTIVE_NAV`. That was a
 *      double-count. The accountant enforces NAV conservation (`stRaw + jtRaw == stEff + jtEff`,
 *      `RoycoAccountant._previewSyncTrancheAccounting`), and the internal self-supported coverage already cancels
 *      inside `JT_EFFECTIVE_NAV`:
 *
 *        jtEff = stRaw + jtRaw - stEff
 *              = (in-pool senior shares at the RAW rate y_raw) + (junior stables) - (coverage owed to EXTERNAL holders)
 *
 *      So `JT_EFFECTIVE_NAV` already marks the junior's in-pool senior shares at `y_raw`, which is the conservative
 *      mark that subtracting `V_S` was meant to impose. Solvency checks must use the accountant's post-waterfall
 *      `JT_EFFECTIVE_NAV` directly.
 *
 *      `V_S` remains only as an explanatory quantity: it measures how much of the FULL junior BPT raw value `P_A(y*)`
 *      is senior-share coverage the junior provides to shares it holds itself. It is zero unless the junior is
 *      covering a senior loss (`y* > y_raw`); whenever `y* <= y_raw`, which includes the normal regime where senior
 *      yield accrues to junior, it is zero:
 *
 *        V_S = ceil( f * seniorReserveNAV_fair(y*) * max(solvedStEff - stRaw, 0) / solvedStEff )
 *            = f * seniorReserveNAV_fair(y*) * max(0, 1 - y_raw / y*)
 */
library DuskCoverageLib {
    /**
     * @notice DIAGNOSTIC ONLY. The self-supported (phantom) junior value `V_S`, rounded up; zero unless the junior is
     *         covering a senior loss.
     * @dev Zero when the junior is not covering a senior loss (`solvedStEff <= stRaw`, i.e. `y* <= y_raw`). This value
     *      is for reporting and explanation only. It must NOT be subtracted from any coverage or max-limit buffer: doing
     *      so double-counts the internal coverage that NAV conservation already removes from `JT_EFFECTIVE_NAV`.
     */
    function phantomVS(
        uint256 seniorReserveNavFairWhole,
        uint256 juniorBpt,
        uint256 bptTotalSupply,
        uint256 solvedStEff,
        uint256 stRaw
    )
        internal
        pure
        returns (uint256)
    {
        // Zero when the junior is not covering a senior loss (solvedStEff <= stRaw).
        if (solvedStEff == 0 || solvedStEff <= stRaw) return 0;
        uint256 fSenior = Math.mulDiv(seniorReserveNavFairWhole, juniorBpt, bptTotalSupply, Math.Rounding.Ceil);
        return Math.mulDiv(fSenior, solvedStEff - stRaw, solvedStEff, Math.Rounding.Ceil);
    }
}
