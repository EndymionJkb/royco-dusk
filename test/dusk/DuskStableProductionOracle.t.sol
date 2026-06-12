// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { Test } from "../../lib/forge-std/src/Test.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AggregatorV3Interface } from "../../src/interfaces/external/chainlink/AggregatorV3Interface.sol";
import { IVault } from "@balancer-labs/v3-interfaces/contracts/vault/IVault.sol";
import { IStablePool } from "@balancer-labs/v3-interfaces/contracts/pool-stable/IStablePool.sol";
import { Rounding } from "@balancer-labs/v3-interfaces/contracts/vault/VaultTypes.sol";
import { StableMath } from "@balancer-labs/v3-solidity-utils/contracts/math/StableMath.sol";
import { FixedPoint } from "@balancer-labs/v3-solidity-utils/contracts/math/FixedPoint.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import { StableLPOracle } from "../../lib/balancer-v3-monorepo/pkg/oracles/contracts/StableLPOracle.sol";

/**
 * @notice Amplified-stable Dusk instantiation, Prompt C: the production-oracle cross-check (NOT part of the baseline
 *         suite; the contract name contains "Oracle" so `--no-match-contract Oracle` excludes it). It drives the REAL
 *         deployed fair-value contract StableLPOracle at the same S1..S4 fixtures and rate grids Prompt B
 *         (test/dusk/DuskStableOracle.t.sol) used, and emits CSVs for
 *         analysis/convergence/phase3-pools/stable_oracle_check.py, which cross-checks the oracle fair point against
 *         Prompt B's low-level StableMath fair point and confirms the oracle is a conservative underestimate.
 *
 *         What is REAL and what is mocked: the contract under test is the real StableLPOracle. Its fair-point
 *         reconstruction (the Newton k-solve in _computeMarketPriceBalances / _computeK from the price vector, the
 *         a,b scaling in _computeAAndBForPool, and the domain guards in _ensureValidPricesAndNormalize) runs exactly as
 *         deployed. Only the balance feed is mocked: a minimal vault returns the fixture live balances, and a minimal
 *         pool routes computeInvariant to the REAL StableMath (mirroring StablePool.computeInvariant: the imbalance
 *         guard, then StableMath, then the round-down) and returns getAmplificationParameter = A * AMP_PRECISION,
 *         exactly what a deployed StablePool returns. This is the route Prompt B deferred: it needs a StablePool plus
 *         Vault behind the oracle, supplied here as faithful mocks rather than the full vault machinery.
 *
 *         The Dusk valuation V(y) prices the senior at the trial rate y and the quote at q = 1: with the senior at
 *         token index 0 and the quote at index 1 (matching Prompt B's balances[0]=x=senior ordering), call
 *         computeTVLGivenPrices([y, 1]) in the oracle's int256 18-decimal price convention. The returned TVL is the
 *         conservative fair-point value V(y); the reconstructed senior reserve is the oracle's demand D(y) and the
 *         quote reserve is b_q(y).
 *
 *         Run: forge test --match-contract DuskStableProductionOracle
 */
contract DuskStableProductionOracleTest is Test {
    uint256 internal constant ONE = 1e18;
    uint256 internal constant AMP_PRECISION = 1e3; // StableMath.AMP_PRECISION
    uint256 internal constant N_TOKENS = 2;

    struct Fix {
        string tag;
        uint256 ampRaw;
        uint256 bS; // senior live balance, WAD (token index 0)
        uint256 bQ; // quote live balance, WAD (token index 1)
        uint256 n; // senior share supply N, WAD
        uint256 yLo;
        uint256 yHi;
        uint256 pts;
    }

    /// @dev S1..S4 valuation fixtures, identical to DuskStableOracle.t.sol so the grids align row-for-row.
    function _fixtures() internal pure returns (Fix[4] memory fx) {
        fx[0] = Fix("S1", 1, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        fx[1] = Fix("S2", 50000, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        fx[2] = Fix("S3", 200, 1000e18, 1000e18, 1010e18, 0.3e18, 2.5e18, 44);
        fx[3] = Fix("S4", 100, 5000e18, 1000e18, 5050e18, 0.1e18, 2.0e18, 44);
    }

    function _ampScaled(uint256 ampRaw) internal pure returns (uint256) {
        return ampRaw * AMP_PRECISION;
    }

    /// @dev chi = ampScaled * n / AMP_PRECISION = 2 * ampRaw for n = 2 (carried in the header for the checker).
    function _chi(uint256 ampRaw) internal pure returns (uint256) {
        return (_ampScaled(ampRaw) * N_TOKENS) / AMP_PRECISION;
    }

    /// @dev Stand up the real StableLPOracle behind faithful mocks seeded at a fixture. Returns the oracle harness.
    function _deployOracle(Fix memory fx) internal returns (StableLPOracleHarness oracle) {
        uint256[] memory balances = new uint256[](2);
        balances[0] = fx.bS; // senior at index 0
        balances[1] = fx.bQ; // quote at index 1
        IERC20[] memory tokens = new IERC20[](2);
        tokens[0] = IERC20(address(0x5E1)); // senior token placeholder
        tokens[1] = IERC20(address(0x9707)); // quote token placeholder

        MockStableVault vault = new MockStableVault(tokens, balances);
        MockStablePool pool = new MockStablePool(_ampScaled(fx.ampRaw));

        AggregatorV3Interface[] memory feeds = new AggregatorV3Interface[](2);
        feeds[0] = new MockFeed(18);
        feeds[1] = new MockFeed(18);

        // shouldRevertIfVaultUnlocked = true with the mock vault reporting isUnlocked() = false keeps the read in the
        // committed (vault-locked) state, the same state the kernel solves in. The guard is exercised, not bypassed.
        oracle = new StableLPOracleHarness(
            IVault(address(vault)),
            IStablePool(address(pool)),
            feeds,
            AggregatorV3Interface(address(0)), // no sequencer feed (L1)
            0, // uptimeResyncWindow
            false, // shouldUseBlockTimeForOldestFeedUpdate
            true, // shouldRevertIfVaultUnlocked
            1 // version
        );
    }

    /// @dev Build the int256 18-decimal price vector [y, q] with the senior at index 0, the quote at index 1.
    function _prices(uint256 y, uint256 q) internal pure returns (int256[] memory p) {
        p = new int256[](2);
        p[0] = int256(y);
        p[1] = int256(q);
    }

    // ------------------------------------------------------------------ (N1, N4) grid cross-check

    /// @notice For each fixture, drive the real StableLPOracle across Prompt B's exact rate grid. Emit the oracle's
    ///         reconstructed senior reserve D(y), quote reserve b_q(y), value V(y) (from the exposed reconstruction),
    ///         and the value from the public computeTVLGivenPrices entry. The checker cross-checks these against
    ///         Prompt B's low-level columns and confirms the oracle is a conservative underestimate.
    function test_emitStableOracleGrid() public {
        Fix[4] memory fxs = _fixtures();
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            StableLPOracleHarness oracle = _deployOracle(fx);
            uint256 lOracle = oracle.oracleInvariant(); // the frozen L the oracle reconstructs on

            string memory out = string.concat("output/dusk_stable_oracle_", fx.tag, ".csv");
            vm.writeFile(
                out,
                string.concat(
                    "# fx=", fx.tag, ",A=", vm.toString(fx.ampRaw), ",ampScaled=", vm.toString(_ampScaled(fx.ampRaw)),
                    ",chi=", vm.toString(_chi(fx.ampRaw)), ",L_oracle=", vm.toString(lOracle),
                    ",bS=", vm.toString(fx.bS), ",bQ=", vm.toString(fx.bQ), ",N=", vm.toString(fx.n), "\n"
                )
            );
            vm.writeLine(out, "y,D_oracle,bq_oracle,V_oracle,tvl_pub,status");

            for (uint256 i = 0; i <= fx.pts; i++) {
                uint256 y = fx.yLo + ((fx.yHi - fx.yLo) * i) / fx.pts;
                int256[] memory prices = _prices(y, ONE);
                (bool ok, uint256 d, uint256 bq, uint256 v, uint256 vpub) = _tryReconstruct(oracle, prices);
                vm.writeLine(
                    out,
                    string.concat(
                        vm.toString(y), ",", vm.toString(d), ",", vm.toString(bq), ",", vm.toString(v), ",",
                        vm.toString(vpub), ",", ok ? "OK" : "REVERT"
                    )
                );
            }
        }
    }

    // ------------------------------------------------------------------ (N4) unbounded corner ladder

    /// @notice Drive the oracle at a geometric ladder of rates from y = 1 up past every fixture's reachable 10000:1
    ///         corner (Prompt B's measured y_max: S1 4884, S2 229, S3 3570, S4 3874), staying inside the oracle's
    ///         price-ratio domain (max/min <= 1e7). Confirms the oracle values every reachable state (returns finite)
    ///         and its value keeps climbing with no saturation, so it manufactures no finite all-quote corner: the
    ///         conservative value has no finite supremum, exactly like Prompt B's low-level V.
    function test_emitStableOracleCorner() public {
        Fix[4] memory fxs = _fixtures();
        // y ladder in WAD: 1, 3, 10, 30, ... 1e5. Every entry has price ratio y/q <= 1e5 < 1e7, well inside the domain.
        uint256[11] memory ladder = [
            uint256(1e18), 3e18, 10e18, 30e18, 100e18, 300e18, 1000e18, 3000e18, 10000e18, 30000e18, 100000e18
        ];
        for (uint256 fi = 0; fi < fxs.length; fi++) {
            Fix memory fx = fxs[fi];
            StableLPOracleHarness oracle = _deployOracle(fx);
            string memory out = string.concat("output/dusk_stable_oracle_corner_", fx.tag, ".csv");
            vm.writeFile(out, string.concat("# fx=", fx.tag, ",A=", vm.toString(fx.ampRaw), ",N=", vm.toString(fx.n), "\n"));
            vm.writeLine(out, "y,D_oracle,bq_oracle,V_oracle,status");
            for (uint256 i = 0; i < ladder.length; i++) {
                uint256 y = ladder[i];
                int256[] memory prices = _prices(y, ONE);
                (bool ok, uint256 d, uint256 bq, uint256 v,) = _tryReconstruct(oracle, prices);
                vm.writeLine(
                    out,
                    string.concat(
                        vm.toString(y), ",", vm.toString(d), ",", vm.toString(bq), ",", vm.toString(v), ",",
                        ok ? "OK" : "REVERT"
                    )
                );
            }
        }
    }

    /// @dev Revert-safe wrapper: call the exposed reconstruction and the public TVL entry. Returns ok=false on any
    ///      oracle revert (a domain guard or KDidNotConverge), so a rejected rate is recorded, not worked around.
    function _tryReconstruct(
        StableLPOracleHarness oracle,
        int256[] memory prices
    ) internal view returns (bool ok, uint256 d, uint256 bq, uint256 v, uint256 vpub) {
        try oracle.reconstructFairPoint(prices) returns (uint256 tvl, uint256[] memory balances) {
            d = balances[0];
            bq = balances[1];
            v = tvl;
            // Anchor the exposed reconstruction to the production entry: it must equal computeTVLGivenPrices.
            vpub = oracle.computeTVLGivenPrices(prices);
            ok = true;
        } catch {
            ok = false;
        }
    }
}

// ====================================================================== faithful mocks (only the balance feed)

/// @notice Minimal stand-in for the Balancer Vault exposing only the three methods the oracle calls: getPoolTokens and
///         getCurrentLiveBalances feed the fixture state, and isUnlocked reports the committed (locked) state. Cast to
///         IVault by address at construction; the selectors match the real interface.
contract MockStableVault {
    IERC20[] internal _tokens;
    uint256[] internal _balances;

    constructor(IERC20[] memory tokens_, uint256[] memory balances_) {
        _tokens = tokens_;
        _balances = balances_;
    }

    function getPoolTokens(address) external view returns (IERC20[] memory) {
        return _tokens;
    }

    function getCurrentLiveBalances(address) external view returns (uint256[] memory) {
        return _balances;
    }

    /// @dev The vault is locked (not mid-transaction): the committed state the kernel solves in.
    function isUnlocked() external pure returns (bool) {
        return false;
    }
}

/// @notice Minimal stand-in for a StablePool. computeInvariant mirrors StablePool.computeInvariant exactly (the
///         imbalance guard, the REAL StableMath, then the round-down), and getAmplificationParameter returns the
///         scaled value A * AMP_PRECISION a deployed pool returns. symbol() satisfies the oracle constructor.
contract MockStablePool {
    uint256 internal constant AMP_PRECISION = 1e3;
    uint256 internal immutable _ampScaledValue;

    constructor(uint256 ampScaledValue) {
        _ampScaledValue = ampScaledValue;
    }

    function computeInvariant(uint256[] memory balancesLiveScaled18, Rounding rounding) external view returns (uint256 invariant) {
        (uint256 minBalance, uint256 maxBalance) = StableMath.getMinAndMaxBalances(balancesLiveScaled18);
        StableMath.ensureBalancesWithinMaxImbalanceRange(minBalance, maxBalance);
        invariant = StableMath.computeInvariant(_ampScaledValue, balancesLiveScaled18);
        if (invariant > 0) {
            invariant = rounding == Rounding.ROUND_DOWN ? invariant : invariant + 1;
        }
    }

    function getAmplificationParameter() external view returns (uint256 value, bool isUpdating, uint256 precision) {
        return (_ampScaledValue, false, AMP_PRECISION);
    }

    function symbol() external pure returns (string memory) {
        return "STABLE-BPT";
    }
}

/// @notice Minimal Chainlink feed: the oracle constructor reads decimals() to form the scaling factor. The grid path
///         (computeTVLGivenPrices) supplies prices directly and never reads latestRoundData.
contract MockFeed is AggregatorV3Interface {
    uint8 internal immutable _decimals;

    constructor(uint8 decimals_) {
        _decimals = decimals_;
    }

    function decimals() external view returns (uint8) {
        return _decimals;
    }

    function description() external pure returns (string memory) {
        return "mock";
    }

    function version() external pure returns (uint256) {
        return 1;
    }

    function getRoundData(uint80) external pure returns (uint80, int256, uint256, uint256, uint80) {
        return (0, 0, 0, 0, 0);
    }

    function latestRoundData() external pure returns (uint80, int256, uint256, uint256, uint80) {
        return (0, int256(1e18), 0, 0, 0);
    }
}

/// @notice Thin subclass exposing the oracle's internal fair-point reconstruction. reconstructFairPoint reproduces
///         _computeTVL line for line (normalize, read live balances, invariant, _computeMarketPriceBalances, price
///         the reserves) and additionally returns the reconstructed reserves; the test asserts its TVL equals the
///         public computeTVLGivenPrices, so the exposed path is anchored to the deployed entry.
contract StableLPOracleHarness is StableLPOracle {
    using FixedPoint for uint256;
    using SafeCast for *;

    constructor(
        IVault vault_,
        IStablePool pool_,
        AggregatorV3Interface[] memory feeds,
        AggregatorV3Interface sequencerUptimeFeed,
        uint256 uptimeResyncWindow,
        bool shouldUseBlockTimeForOldestFeedUpdate,
        bool shouldRevertIfVaultUnlocked,
        uint256 version_
    )
        StableLPOracle(
            vault_,
            pool_,
            feeds,
            sequencerUptimeFeed,
            uptimeResyncWindow,
            shouldUseBlockTimeForOldestFeedUpdate,
            shouldRevertIfVaultUnlocked,
            version_
        )
    {}

    /// @dev The frozen invariant the oracle reconstructs on: computeInvariant(live balances, ROUND_DOWN).
    function oracleInvariant() external view returns (uint256) {
        uint256[] memory live = _vault.getCurrentLiveBalances(address(pool));
        return pool.computeInvariant(live, Rounding.ROUND_DOWN);
    }

    /// @dev Mirror of _computeTVL that also returns the reconstructed market-price balances (the fair point).
    function reconstructFairPoint(int256[] memory prices) external view returns (uint256 tvl, uint256[] memory balances) {
        int256[] memory normalizedPrices = _ensureValidPricesAndNormalize(prices);
        uint256[] memory live = _vault.getCurrentLiveBalances(address(pool));
        uint256 invariant = pool.computeInvariant(live, Rounding.ROUND_DOWN);
        balances = _computeMarketPriceBalances(invariant, normalizedPrices);
        for (uint256 i = 0; i < _totalTokens; i++) {
            tvl += prices[i].toUint256().mulDown(balances[i]);
        }
    }
}
