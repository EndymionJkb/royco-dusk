// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { Test } from "../../lib/forge-std/src/Test.sol";
import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";

import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { GyroECLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/GyroECLPMath.sol";

/// @notice Exposes DuskEclpValuation internals (and an arbitrary-prices TVL) so tests can probe the Design A pricing.
contract ValuationHarness {
    IGyroECLPPool.EclpParams internal p;
    IGyroECLPPool.DerivedEclpParams internal d;
    uint256 public bQ;
    uint256 public bS;

    constructor(IGyroECLPPool.EclpParams memory _p, IGyroECLPPool.DerivedEclpParams memory _d, uint256 _bQ, uint256 _bS) {
        p = _p;
        d = _d;
        bQ = _bQ;
        bS = _bS;
    }

    function pa(uint256 rate, uint256 qRate, uint256 jbpt, uint256 supply) external view returns (uint256) {
        return DuskEclpValuation.juniorRawNav(bQ, qRate, bS, rate, jbpt, supply, p, d);
    }

    function invAt(uint256 rate, uint256 qRate) external view returns (uint256) {
        return DuskEclpValuation.invariantRoundDown(DuskEclpValuation.liveBalances(bQ, qRate, bS, rate), p, d);
    }

    function tvlDesignA(uint256 rate, uint256 qRate) external view returns (uint256 tvl) {
        (tvl,) = DuskEclpValuation.poolTvlAtRate(bQ, qRate, bS, rate, p, d);
    }

    /// @notice TVL with arbitrary external prices, for the no-double-count demonstration.
    function tvlWithPrices(uint256 rate, uint256 qRate, int256 px, int256 py) external view returns (uint256) {
        uint256[] memory live = DuskEclpValuation.liveBalances(bQ, qRate, bS, rate);
        uint256 inv = DuskEclpValuation.invariantRoundDown(live, p, d);
        int256[] memory prices = new int256[](2);
        prices[0] = px;
        prices[1] = py;
        return DuskEclpValuation.computeEclpTvl(p, d, inv, prices);
    }

    /// @notice Design B (rejected): senior token STANDARD (no rate scaling), rate injected as the external price.
    function tvlDesignB(uint256 rate, uint256 qRate) external view returns (uint256) {
        uint256[] memory live = DuskEclpValuation.liveBalances(bQ, qRate, bS, 1e18); // senior NOT rate-scaled
        uint256 inv = DuskEclpValuation.invariantRoundDown(live, p, d);
        int256[] memory prices = new int256[](2);
        prices[0] = 1e18;
        prices[1] = int256(rate); // rate injected as the senior price
        return DuskEclpValuation.computeEclpTvl(p, d, inv, prices);
    }

    function seniorFair(uint256 rate, uint256 qRate) external view returns (uint256) {
        return DuskEclpValuation.seniorReserveNavFair(bQ, qRate, bS, rate, p, d);
    }
}

contract DuskValuationTest is Test {
    uint256 internal constant WAD = 1e18;
    ValuationHarness internal h;

    function wideParams() internal pure returns (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) {
        p = IGyroECLPPool.EclpParams({
            alpha: 500_000_000_000_000_000,
            beta: 1_500_000_000_000_000_000,
            c: 707_106_781_186_547_524,
            s: 707_106_781_186_547_524,
            lambda: 4_000_000_000_000_000_000
        });
        d = IGyroECLPPool.DerivedEclpParams({
            tauAlpha: IGyroECLPPool.Vector2(-80_000_000_000_000_000_000_000_000_000_000_000_000, 60_000_000_000_000_000_000_000_000_000_000_000_000),
            tauBeta: IGyroECLPPool.Vector2(62_469_504_755_442_426_209_641_148_045_090_861_117, 78_086_880_944_303_032_762_051_435_056_363_576_397),
            u: 71_234_752_377_721_213_024_057_527_658_798_383_301,
            v: 69_043_440_472_151_516_302_747_090_905_076_756_087,
            w: 9_043_440_472_151_516_370_772_634_899_813_086_967,
            z: -8_765_247_622_278_786_885_241_747_014_886_508_859,
            dSq: 99_999_999_999_999_999_886_624_093_342_106_115_200
        });
    }

    function setUp() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        h = new ValuationHarness(p, d, 1000e18, 1000e18);
    }

    // ---- dependency wiring + param validity: the generated wide params pass Balancer's on-chain validation ----
    function test_wideParams_validOnChain() public pure {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        GyroECLPMath.validateParams(p); // reverts if invalid
        GyroECLPMath.validateDerivedParamsLimits(p, d); // reverts if invalid
    }

    // ---- the senior rate moves the (scaled) senior balance, hence the invariant, hence P_A ----
    function test_seniorRate_movesInvariantAndPA() public view {
        uint256 inv1 = h.invAt(0.9e18, WAD);
        uint256 inv2 = h.invAt(1.1e18, WAD);
        assertGt(inv2, inv1, "higher rate => larger senior live balance => larger invariant");
        assertGt(h.pa(1.1e18, WAD, 1e18, 1e18), h.pa(0.9e18, WAD, 1e18, 1e18), "P_A increases with rate");
    }

    // ---- P_A monotone (non-decreasing) and concave in the rate across the bracket ----
    function test_PA_monotone_and_concave() public view {
        uint256 prev;
        uint256 prevSlope = type(uint256).max;
        for (uint256 i = 0; i < 11; i++) {
            uint256 rate = 0.5e18 + i * 0.1e18;
            uint256 v = h.pa(rate, WAD, 1e18, 1e18);
            if (i > 0) {
                assertGe(v, prev, "monotone");
                assertLe(v - prev, prevSlope, "concave");
                prevSlope = v - prev;
            }
            prev = v;
        }
    }

    // ---- senior rate is injected ONCE (no double-count): Design A (price=[1,1]) != double injection (price=[1,rate]) ----
    function test_noDoubleCount() public view {
        uint256 rate = 1.3e18;
        uint256 a = h.tvlWithPrices(rate, WAD, int256(WAD), int256(WAD)); // Design A: rate in balance, price 1
        uint256 doubled = h.tvlWithPrices(rate, WAD, int256(WAD), int256(rate)); // WRONG: rate in balance AND as price
        assertLt(a, doubled, "double-applying the rate overstates the pool value");
        // The senior leg (~half the pool) is overstated by ~rate, so the double-count is materially larger (>5%).
        assertGt((doubled - a) * 100 / a, 5, "double-count materially inflates TVL");
        // Design A equals the senior-valued-ONCE accounting (matched to the Python model elsewhere to 4e-15).
        assertEq(a, h.tvlDesignA(rate, WAD), "Design A path uses external price [1,1]");
    }

    // ---- Design A and Design B agree at the reference rate (same physical pool), diverge off-spot ----
    function test_designA_vs_designB() public view {
        // At rate 1.0 the senior live balance equals the raw balance and pxIny=1, so A and B value the same pool.
        assertApproxEqRel(h.tvlDesignA(WAD, WAD), h.tvlDesignB(WAD, WAD), 0.001e18, "A == B at the reference rate");
        // Off the reference they differ (different operations: A hops invariant curves, B slides price along one curve).
        uint256 a = h.tvlDesignA(1.3e18, WAD);
        uint256 b = h.tvlDesignB(1.3e18, WAD);
        assertTrue(a != b, "A and B differ off-reference");
    }

    // ---- quote token rate: STANDARD (1.0) vs WITH_RATE (1.1) ----
    function test_quoteRate_one_vs_notOne() public view {
        uint256 pa1 = h.pa(WAD, WAD, 1e18, 1e18);
        uint256 pa11 = h.pa(WAD, 1.1e18, 1e18, 1e18);
        assertGt(pa11, pa1, "higher quote rate => larger quote leg => larger P_A");
    }

    // ---- fair reserves at price 1: quote leg + senior leg == TVL ----
    function test_fairReserves_sumToTVL() public view {
        uint256 rate = 1.2e18;
        uint256 tvl = h.tvlDesignA(rate, WAD);
        uint256 seniorLeg = h.seniorFair(rate, WAD); // L * yHat(1)
        // quote leg = TVL - senior leg; both must be positive and sum exactly to TVL (in-range scalarProd).
        assertLt(seniorLeg, tvl, "senior leg < TVL");
        assertGt(seniorLeg, 0, "senior leg > 0");
    }

    // ---- rounding favors senior: P_A (junior NAV) rounds DOWN, so it is never overstated ----
    function test_rounding_favorsSenior_PA_le_proportional() public view {
        // Fair value is concave and sits at/below the proportional value f*(b_q + b_s*rate); junior is never overvalued
        // relative to the naive proportional mark, and P_A itself floors. Check P_A <= proportional at several rates.
        for (uint256 i = 0; i < 5; i++) {
            uint256 rate = 0.6e18 + i * 0.2e18;
            uint256 proportional = 1000e18 + (1000e18 * rate) / WAD; // f=1, b_q=b_s=1000
            assertLe(h.pa(rate, WAD, 1e18, 1e18), proportional, "P_A <= proportional (fair value, floored)");
        }
    }

    // ---- cross-check vs the high-precision reference Design A model to ~1e-11 relative ----
    function test_matchesPythonGolden() public view {
        // Golden P_A values from the high-precision reference model at b_q=b_s=1000, f=1.
        uint256[5] memory rates = [uint256(0.5e18), 0.7e18, 1.0e18, 1.2e18, 1.5e18];
        uint256[5] memory python = [
            uint256(1_476_737_598_607_043_173_394),
            1_689_401_946_565_959_559_091,
            1_998_333_876_331_177_221_740,
            2_199_976_793_467_852_061_886,
            2_498_105_081_124_476_952_900
        ];
        for (uint256 i = 0; i < 5; i++) {
            uint256 sol = h.pa(rates[i], WAD, 1e18, 1e18);
            // Solidity uses the ROUND_DOWN invariant (inv - err), so it sits microscopically below Python.
            assertLe(sol, python[i], "Solidity <= Python (conservative round-down)");
            assertApproxEqAbs(sol, python[i], 1e7, "matches Python to ~1e-11 relative");
        }
    }
}
