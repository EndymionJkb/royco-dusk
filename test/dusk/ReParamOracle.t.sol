// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { DuskTestBase } from "./DuskTestBase.t.sol";
import { DuskEclpValuation } from "../../src/dusk/DuskEclpValuation.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";
import { GyroECLPMath } from "@balancer-labs/v3-pool-gyro/contracts/lib/GyroECLPMath.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice INDEPENDENT real-math oracle for the clamp-parameterization re-derivation (scratch; NOT a baseline test;
 *         exclude with `--no-match-contract ReParamOracle`). Emits primitive Gyro E-CLP quantities computed with the
 *         REAL GyroECLPMath / DuskEclpValuation, so the demand/phantom/anchor arithmetic can be done auditably in
 *         Python without re-porting the pool math.
 *
 *         For each fixture it writes three CSVs to ./output:
 *           reparam_<fix>_const.csv  one row of pool constants (alpha, beta, xHat(1), yHat(1), g1, yHatMax, b_q, b_s, N)
 *           reparam_<fix>_price.csv  p, xHat(p), yHat(p)         (per-unit-L fair reserves, in-range, WAD)
 *           reparam_<fix>_rate.csv   y, L_rs(y), spot(y), xHatSpot, yHatSpot, vS  (rate-scaling primitives)
 *
 *         xHat(p)/yHat(p) are computed exactly as DuskEclpValuation.computeEclpTvl's in-range branch:
 *           xHat(p) = removePrecision(mulAinv(tauBeta).x) - mulAinv(tau(p)).x
 *           yHat(p) = removePrecision(mulAinv(tauAlpha).y) - mulAinv(tau(p)).y
 *         L_rs(y) = invariantRoundDown([b_q, b_s*y]); spot(y) = calcSpotPrice0in1 of those balances.
 *
 *         Run: forge test --match-contract ReParamOracle -vv
 */
contract ReParamOracleTest is DuskTestBase {
    int256 internal constant ONE = 1e18;
    uint256 internal constant N_SUPPLY = 1e18; // N: total senior share supply (WAD share unit)
    uint256 internal constant B_SENIOR = 99e16; // b_s: in-pool senior shares => phi = b_s/N = 0.99
    uint256 internal constant NP = 2000; // price-grid points across (alpha, beta)
    uint256 internal constant NY = 1200; // rate-grid points across [1/beta, 1/alpha]

    function _removePrec(int256 v) internal pure returns (int256) {
        return v / 1e20;
    }

    /// @notice Per-unit-L fair reserves (token0=quote xHat, token1=senior yHat) at price ratio p, in-range branch.
    function _xyHat(
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived,
        int256 p
    ) internal pure returns (int256 xHat, int256 yHat) {
        IGyroECLPPool.Vector2 memory v = GyroECLPMath.mulAinv(params, GyroECLPMath.tau(params, p));
        int256 xBeta = _removePrec(GyroECLPMath.mulAinv(params, derived.tauBeta).x);
        int256 yAlpha = _removePrec(GyroECLPMath.mulAinv(params, derived.tauAlpha).y);
        xHat = xBeta - v.x;
        yHat = yAlpha - v.y;
    }

    function _yHatMax(
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    ) internal pure returns (int256) {
        // out-of-range (p > beta) branch: senior reserve per unit L when the pool is entirely senior.
        return _removePrec(GyroECLPMath.mulAinv(params, derived.tauAlpha).y - GyroECLPMath.mulAinv(params, derived.tauBeta).y);
    }

    /// @notice Emit composition-independent geometry: constants + the per-unit-L fair-reserve price grid.
    function _emitConstPrice(
        string memory fix,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    ) internal {
        (int256 xHat1, int256 yHat1) = _xyHat(params, derived, ONE);
        int256 g1 = xHat1 + yHat1;

        string memory cpath = string.concat("output/reparam_", fix, "_const.csv");
        vm.writeFile(cpath, "alpha,beta,xHat1,yHat1,g1,yHatMax,bSenior,N\n");
        vm.writeLine(
            cpath,
            string.concat(
                vm.toString(params.alpha), ",", vm.toString(params.beta), ",",
                vm.toString(xHat1), ",", vm.toString(yHat1), ",", vm.toString(g1), ",",
                vm.toString(_yHatMax(params, derived)), ",",
                vm.toString(B_SENIOR), ",", vm.toString(N_SUPPLY)
            )
        );

        string memory ppath = string.concat("output/reparam_", fix, "_price.csv");
        vm.writeFile(ppath, "p,xHat,yHat\n");
        int256 span = params.beta - params.alpha;
        for (uint256 i = 1; i < NP; i++) {
            int256 p = params.alpha + (span * int256(i)) / int256(NP);
            (int256 xh, int256 yh) = _xyHat(params, derived, p);
            vm.writeLine(ppath, string.concat(vm.toString(p), ",", vm.toString(xh), ",", vm.toString(yh)));
        }
    }

    function _bQuote(string memory comp, IGyroECLPPool.EclpParams memory params, IGyroECLPPool.DerivedEclpParams memory derived)
        internal
        pure
        returns (uint256)
    {
        (int256 xHat1, int256 yHat1) = _xyHat(params, derived, ONE);
        if (keccak256(bytes(comp)) == keccak256("peg")) {
            return Math.mulDiv(B_SENIOR, uint256(xHat1), uint256(yHat1), Math.Rounding.Floor); // spot==1 at par
        } else if (keccak256(bytes(comp)) == keccak256("eq")) {
            return B_SENIOR; // b_q = b_s
        }
        return 2 * B_SENIOR; // q2: b_q = 2*b_s
    }

    function _tvlAt(
        uint256 invariant,
        uint256 px,
        uint256 py,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    ) internal pure returns (uint256) {
        int256[] memory prices = new int256[](2);
        prices[0] = int256(px);
        prices[1] = int256(py);
        return DuskEclpValuation.computeEclpTvl(params, derived, invariant, prices);
    }

    function _emitRate(
        string memory fix,
        string memory comp,
        IGyroECLPPool.EclpParams memory params,
        IGyroECLPPool.DerivedEclpParams memory derived
    ) internal {
        uint256 bQuote = _bQuote(comp, params, derived);
        (, int256 yHat1) = _xyHat(params, derived, ONE);
        string memory rpath = string.concat("output/reparam_", fix, "_rate_", comp, ".csv");
        vm.writeFile(rpath, "bQuote,y,L_rs,spot,xHatSpot,yHatSpot,vS,vRs,vFz\n");
        uint256 yLo = Math.mulDiv(WAD, WAD, uint256(params.beta), Math.Rounding.Floor); // 1/beta
        uint256 yHi = Math.mulDiv(WAD, WAD, uint256(params.alpha), Math.Rounding.Ceil); // 1/alpha
        // L0 frozen at the par anchor y0 = WAD, for the EXACT frozen valuation V_fz(y) = TVL(L0, [1, y/y0]).
        uint256[] memory live0 = DuskEclpValuation.liveBalances(bQuote, WAD, B_SENIOR, WAD);
        uint256 L0par = DuskEclpValuation.invariantRoundDown(live0, params, derived);
        for (uint256 i = 0; i <= NY; i++) {
            uint256 y = yLo + ((yHi - yLo) * i) / NY;
            uint256[] memory live = DuskEclpValuation.liveBalances(bQuote, WAD, B_SENIOR, y);
            uint256 L = DuskEclpValuation.invariantRoundDown(live, params, derived);
            uint256 spot = GyroECLPMath.calcSpotPrice0in1(live, params, derived, int256(L));
            (int256 xhs, int256 yhs) = _xyHat(params, derived, int256(spot));
            uint256 vS = Math.mulDiv(uint256(yHat1), L, WAD, Math.Rounding.Floor);
            (uint256 vRs,) = DuskEclpValuation.poolTvlAtRate(bQuote, WAD, B_SENIOR, y, params, derived); // exact V_rs(y)
            uint256 vFz = _tvlAt(L0par, WAD, y, params, derived); // exact V_fz(y) at anchor y0=WAD (py = y/y0 = y)
            vm.writeLine(
                rpath,
                string.concat(
                    string.concat(vm.toString(bQuote), ",", vm.toString(y), ",", vm.toString(L), ",", vm.toString(spot), ","),
                    string.concat(vm.toString(xhs), ",", vm.toString(yhs), ",", vm.toString(vS), ",", vm.toString(vRs), ",", vm.toString(vFz))
                )
            );
        }
    }

    // One test per (fixture, composition) so each emission runs in fresh EVM memory (avoids MemoryOOG).
    function test_tight_constprice() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams(); _emitConstPrice("tight", p, d); }
    function test_tight_peg() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams(); _emitRate("tight", "peg", p, d); }
    function test_tight_eq() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams(); _emitRate("tight", "eq", p, d); }
    function test_tight_q2() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = tightParams(); _emitRate("tight", "q2", p, d); }

    function test_wide_constprice() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams(); _emitConstPrice("wide", p, d); }
    function test_wide_peg() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams(); _emitRate("wide", "peg", p, d); }
    function test_wide_eq() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams(); _emitRate("wide", "eq", p, d); }
    function test_wide_q2() public { (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) = wideParams(); _emitRate("wide", "q2", p, d); }
}
