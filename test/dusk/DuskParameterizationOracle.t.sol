// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";
import { DuskTestBase } from "./DuskTestBase.t.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { GyroECLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/GyroECLPMath.sol";

/**
 * @notice Pre-implementation CHARACTERIZATION harness for the clamp session (NOT part of the baseline suite; this is a
 *         diagnostic, exclude with `--no-match-contract Oracle`). It emits real-Gyro-E-CLP outputs over a rate sweep so
 *         a Python checker can answer, before any clamp is implemented or any design is chosen:
 *
 *           (a) Do the two value functions coincide as functions of the candidate rate y, and where do they diverge?
 *                 V_code(y)  = reference impl: senior balance rate-scaled into the invariant, external ECLP price
 *                              pinned [1,1] (DuskEclpValuation.poolTvlAtRate, what the solve loop uses).
 *                 V_paper(y) = paper Section 3.3 frozen curve: invariant L0 frozen at the cached rate y0, candidate
 *                              rate y re-prices the senior leg on that frozen curve (external [1, y/y0]).
 *
 *           (b) Does clamping the demand D(y)=dV/dy at N hold the loop-gain factor (f/N)*min(D,N) at or below f, in
 *                 EACH parameterization?
 *
 *           (c) Which demand is cleanly computable from the GyroECLPMath API (frozen-L demand is the direct tau-based
 *                 fair senior reserve; rate-scaling demand needs the internal spot price), and which is the
 *                 better-conditioned gain (lower amplification away from the balanced point).
 *
 *         Two fixtures: the WIDE near-degenerate pool (the stress case 01-convergence-theorem.md flagged) and the TIGHT
 *         near-par mainnet stablecoin pool (the realistic case). All numbers are real production-library outputs; the
 *         Python checker (parameterization_check.py) does the finite differences, ratios, and pass/fail. No clamp is
 *         implemented here; nothing is re-architected.
 *
 *         Run: forge test --match-contract DuskParameterizationOracle -vv
 */
contract DuskParameterizationOracleTest is DuskTestBase {
    uint256 internal constant F_WAD = 1e18; // f = juniorBpt/bptTotalSupply = 1 (junior owns all BPT)
    uint256 internal constant Y0 = 1e18; // frozen/cached rate y0 (par): the anchor for V_paper

    function _tvlAt(
        uint256 invariant,
        uint256 px,
        uint256 py,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
        pure
        returns (uint256)
    {
        int256[] memory prices = new int256[](2);
        prices[0] = int256(px);
        prices[1] = int256(py);
        return DuskEclpValuation.computeEclpTvl(p, d, invariant, prices);
    }

    /// @notice Frozen-L direct demand: the fair senior-share reserve at external price [1,y], one tau call (this is
    ///         DuskEclpValuation.seniorReserveNavFair generalized from price 1 to price y; at y0=WAD scaled==raw shares).
    function _seniorReserveAtPrice(
        uint256 L0,
        uint256 py,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
        pure
        returns (uint256)
    {
        int256 pxIny = int256((WAD * WAD) / py); // px.divDownMag(py) for [px,py]=[WAD,py]
        IGyroECLPPool.Vector2 memory mv = GyroECLPMath.mulAinv(p, GyroECLPMath.tau(p, pxIny));
        int256 vecY = (GyroECLPMath.mulAinv(p, d.tauAlpha).y / 1e20) - mv.y; // per-unit-L senior reserve (18-dec)
        return (uint256(vecY) * L0) / WAD; // mulDown(vec.y, L0): scaled senior reserve == raw shares at y0=WAD
    }

    struct Fix {
        string out;
        uint256 bQ;
        uint256 bS;
        uint256 n;
        uint256 yLo;
        uint256 yHi;
        uint256 h;
        uint256 pts;
    }

    function _run(Fix memory fx, IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) internal {
        uint256[] memory live0 = DuskEclpValuation.liveBalances(fx.bQ, WAD, fx.bS, Y0);
        uint256 L0 = DuskEclpValuation.invariantRoundDown(live0, p, d);

        vm.writeFile(
            fx.out,
            string.concat(
                "# b_q=", vm.toString(fx.bQ), ",b_s=", vm.toString(fx.bS), ",N=", vm.toString(fx.n),
                ",f=", vm.toString(F_WAD), ",y0=", vm.toString(Y0), ",h=", vm.toString(fx.h),
                ",alpha=", vm.toString(uint256(int256(p.alpha))), ",beta=", vm.toString(uint256(int256(p.beta))), "\n"
            )
        );
        vm.writeLine(fx.out, "y,Vcode,Vpaper,VcodePlus,VcodeMinus,VpaperPlus,VpaperMinus,spot,tvlAtSpot,DpaperDirect,balValAtSpot");

        for (uint256 i = 0; i <= fx.pts; i++) {
            uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / fx.pts;
            uint256 py = (y * WAD) / Y0;

            (uint256 vcode, uint256 Ly) = DuskEclpValuation.poolTvlAtRate(fx.bQ, WAD, fx.bS, y, p, d);
            (uint256 vcodeP,) = DuskEclpValuation.poolTvlAtRate(fx.bQ, WAD, fx.bS, y + fx.h, p, d);
            (uint256 vcodeM,) = DuskEclpValuation.poolTvlAtRate(fx.bQ, WAD, fx.bS, y - fx.h, p, d);

            uint256 vpaper = _tvlAt(L0, WAD, py, p, d);
            uint256 vpaperP = _tvlAt(L0, WAD, ((y + fx.h) * WAD) / Y0, p, d);
            uint256 vpaperM = _tvlAt(L0, WAD, ((y - fx.h) * WAD) / Y0, p, d);

            uint256[] memory liveY = DuskEclpValuation.liveBalances(fx.bQ, WAD, fx.bS, y);
            uint256 spot = GyroECLPMath.calcSpotPrice0in1(liveY, p, d, int256(Ly));
            uint256 tvlAtSpot = _tvlAt(Ly, spot, WAD, p, d);
            uint256 balValAtSpot = (spot * liveY[0]) / WAD + liveY[1];

            uint256 dPaperDirect = _seniorReserveAtPrice(L0, py, p, d);

            vm.writeLine(
                fx.out,
                string.concat(
                    string.concat(vm.toString(y), ",", vm.toString(vcode), ",", vm.toString(vpaper), ","),
                    string.concat(vm.toString(vcodeP), ",", vm.toString(vcodeM), ","),
                    string.concat(vm.toString(vpaperP), ",", vm.toString(vpaperM), ","),
                    string.concat(vm.toString(spot), ",", vm.toString(tvlAtSpot), ",", vm.toString(dPaperDirect), ",", vm.toString(balValAtSpot))
                )
            );
        }
    }

    // WIDE near-degenerate pool (alpha=0.5, beta=1.5): f=1, phi=0.99. Bracket rate ~[0.667, 2.0]; sweep the low end.
    function test_emitParameterization_wide() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams();
        _run(Fix("output/dusk_parameterization_wide.csv", 1000e18, 990e18, 1000e18, 670e15, 1200e15, 1e15, 32), p, d);
    }

    // TIGHT near-par mainnet stablecoin pool (alpha=0.9985, beta=1.0002): f=1, phi~0.99. Bracket rate ~[0.9998, 1.0015].
    function test_emitParameterization_tight() public {
        (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams();
        _run(Fix("output/dusk_parameterization_tight.csv", 1000e18, 1000e18, 1010e18, 9998e14, 100120e13, 1e13, 32), p, d);
    }
}
