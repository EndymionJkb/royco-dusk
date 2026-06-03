// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

/**
 * @title IRateProvider
 * @notice Rate provider interface consumed by the Balancer V3 Vault during `reloadBalancesAndRates(...)` to scale a
 *         WITH_RATE token's raw balance into its live balance: `liveBalance = rawBalance * getRate() / 1e18`.
 * @dev ABI-identical to Balancer's `@balancer-labs/v3-interfaces/contracts/solidity-utils/helpers/IRateProvider.sol`
 *      (`getRate()` has the same selector), so a contract declaring this interface is a valid Balancer rate provider.
 *      Dusk owns a local copy so that `src/dusk` does not depend on the Balancer interfaces package for its own
 *      public surface.
 */
interface IRateProvider {
    /// @return rate The current 18-decimal rate.
    function getRate() external view returns (uint256 rate);
}
