// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { Test } from "../../lib/forge-std/src/Test.sol";
import { AccessManager } from "../../lib/openzeppelin-contracts/contracts/access/manager/AccessManager.sol";
import { ERC1967Proxy } from "../../lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { RoycoAccountant } from "../../src/accountant/RoycoAccountant.sol";

import { DuskKernel } from "../../src/dusk/DuskKernel.sol";
import { IRoycoAccountant } from "../../src/interfaces/IRoycoAccountant.sol";
import { MarketState, Operation, SyncedAccountingState } from "../../src/libraries/Types.sol";
import { NAV_UNIT, toNAVUnits, toUint256 } from "../../src/libraries/Units.sol";
import { AdaptiveCurveYDM_V1 } from "../../src/ydm/AdaptiveCurveYDM_V1.sol";
import { IGyroECLPPool } from "@balancer-labs/v3-interfaces/contracts/pool-gyro/IGyroECLPPool.sol";

/**
 * @notice Self-contained base for the Dusk prototype tests: deploys the REAL RoycoAccountant + AdaptiveCurveYDM and
 *         exposes helpers to establish an accounting checkpoint and build pool configs. The test contract itself is the
 *         accountant's KERNEL, so it can drive postOp deposits to seed a checkpoint.
 */
abstract contract DuskTestBase is Test {
    uint256 internal constant WAD = 1e18;

    AccessManager internal accessManager;
    AdaptiveCurveYDM_V1 internal ydm;
    IRoycoAccountant internal accountant;

    // Default market config (no fees -> clean waterfall).
    uint64 internal coverageWAD = 0.2e18;
    uint96 internal betaWAD = 0;
    uint64 internal liquidationUtilWAD = 6.4667e18; // matches BaseTest; high so the solve scenarios stay perpetual
    uint24 internal fixedTermDuration = 0; // permanently perpetual: avoids fixed-term state transitions in F

    function _deployAccountant(
        uint64 _coverageWAD,
        uint96 _betaWAD,
        uint64 _stFeeWAD,
        uint64 _jtFeeWAD,
        uint64 _yieldShareFeeWAD
    )
        internal
        returns (IRoycoAccountant)
    {
        coverageWAD = _coverageWAD;
        betaWAD = _betaWAD;
        accessManager = new AccessManager(address(this));
        ydm = new AdaptiveCurveYDM_V1();
        RoycoAccountant impl = new RoycoAccountant(address(this)); // KERNEL == this test contract

        IRoycoAccountant.RoycoAccountantInitParams memory params = IRoycoAccountant.RoycoAccountantInitParams({
            stProtocolFeeWAD: _stFeeWAD,
            jtProtocolFeeWAD: _jtFeeWAD,
            yieldShareProtocolFeeWAD: _yieldShareFeeWAD,
            coverageWAD: _coverageWAD,
            betaWAD: _betaWAD,
            ydm: address(ydm),
            ydmInitializationData: abi.encodeCall(AdaptiveCurveYDM_V1.initializeYDMForMarket, (0.3e18, 0.9e18)),
            fixedTermDurationSeconds: fixedTermDuration,
            liquidationUtilizationWAD: liquidationUtilWAD,
            stNAVDustTolerance: toNAVUnits(uint256(1)),
            jtNAVDustTolerance: toNAVUnits(uint256(1))
        });
        bytes memory initData = abi.encodeCall(RoycoAccountant.initialize, (params, address(accessManager)));
        accountant = IRoycoAccountant(address(new ERC1967Proxy(address(impl), initData)));
        return accountant;
    }

    function _deployAccountantNoFee() internal returns (IRoycoAccountant) {
        return _deployAccountant(0.2e18, 0, 0, 0, 0);
    }

    /**
     * @notice Seed a clean checkpoint (last = (stEq, jtEq, stEff=stEq, jtEff=jtEq), no IL) via postOp deposits.
     *         Must be called as the KERNEL (this contract is the kernel).
     */
    function _seedCheckpoint(uint256 stEq, uint256 jtEq) internal {
        // JT deposit first (stRaw stays 0), then ST deposit.
        accountant.postOpSyncTrancheAccounting(Operation.JT_DEPOSIT, toNAVUnits(uint256(0)), toNAVUnits(jtEq), toNAVUnits(uint256(0)));
        accountant.postOpSyncTrancheAccounting(Operation.ST_DEPOSIT, toNAVUnits(stEq), toNAVUnits(jtEq), toNAVUnits(uint256(0)));
    }

    // ---- ECLP fixtures ----

    /// @notice WIDE pool (alpha=0.5, beta=1.5, phi=pi/4, lambda=4); derived params from derive_eclp_params.py.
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

    /// @notice TIGHT mainnet fixture (pool 0x2191df...): a near-par stablecoin pool (alpha=0.9985, beta=1.0002).
    function tightParams() internal pure returns (IGyroECLPPool.EclpParams memory p, IGyroECLPPool.DerivedEclpParams memory d) {
        p = IGyroECLPPool.EclpParams({
            alpha: 998_502_246_630_054_917,
            beta: 1_000_200_040_008_001_600,
            c: 707_106_781_186_547_524,
            s: 707_106_781_186_547_524,
            lambda: 4_000_000_000_000_000_000_000
        });
        d = IGyroECLPPool.DerivedEclpParams({
            tauAlpha: IGyroECLPPool.Vector2(-94_861_212_813_096_057_289_512_505_574_275_160_547, 31_644_119_574_235_279_926_451_292_677_567_331_630),
            tauBeta: IGyroECLPPool.Vector2(37_142_269_533_113_549_537_591_131_345_643_981_951, 92_846_388_265_400_743_995_957_747_409_218_517_601),
            u: 66_001_741_173_104_803_338_721_745_994_955_553_010,
            v: 62_245_253_919_818_011_890_633_399_060_291_020_887,
            w: 30_601_134_345_582_732_000_058_913_853_921_008_022,
            z: -28_859_471_639_991_253_843_240_999_485_797_747_790,
            dSq: 99_999_999_999_999_999_886_624_093_342_106_115_200
        });
    }

    function makeConfig(
        uint256 bQuoteRaw,
        uint256 quoteRateWAD,
        uint256 bSeniorRaw,
        uint256 juniorBpt,
        uint256 bptTotalSupply,
        uint256 totalSeniorShareSupply
    )
        internal
        pure
        returns (DuskKernel.PoolConfig memory)
    {
        return DuskKernel.PoolConfig({
            bQuoteRaw: bQuoteRaw,
            quoteRateWAD: quoteRateWAD,
            bSeniorRaw: bSeniorRaw,
            juniorBpt: juniorBpt,
            bptTotalSupply: bptTotalSupply,
            totalSeniorShareSupply: totalSeniorShareSupply
        });
    }

    /**
     * @notice Deploy a kernel wired to the test's `AccessManager` as authority (this test contract is its admin, so it
     *         can call the kernel's `restricted` / `onlyRateUpdater` paths). Centralizes the constructor so signature
     *         changes touch one place.
     */
    function _deployKernel(
        address accountant_,
        DuskKernel.PoolConfig memory cfg,
        IGyroECLPPool.EclpParams memory p,
        IGyroECLPPool.DerivedEclpParams memory d
    )
        internal
        returns (DuskKernel)
    {
        return new DuskKernel(accountant_, cfg, p, d, address(accessManager));
    }
}
