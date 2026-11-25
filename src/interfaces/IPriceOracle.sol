// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IPriceOracle
/// @notice Price source for Holdfast valuation and safety bounds (SPEC.md §5.1, §8.2; ARCHITECTURE.md §7).
/// @dev Implementations: `ChainlinkOracleAdapter` (production) and `MockPriceOracle` (testnet/demo only).
///      Division of labour (ADR-018): the oracle reports the latest price and *when it was last updated*
///      and reverts if it has no valid price (non-positive answer, sequencer down or inside its grace
///      period, unsupported decimals). The vault owns the staleness policy (`maxOracleAge`), because that
///      bound is an owner-tunable vault parameter. The vault always calls `latestSqrtPrice()` inside
///      `try/catch` with a gas cap on paths that must not revert (SPEC.md §5.1).
interface IPriceOracle {
    /// @notice Latest oracle price of token0 in token1, as `sqrtPriceX96` in raw token units.
    /// @dev Reverts if no valid price is available. MUST NOT return a zero price. The price is
    ///      `sqrt(token1_raw / token0_raw) * 2^96` (ACCOUNTING.md §1), with any feed inversion and decimal
    ///      normalisation already applied by the implementation.
    /// @custom:access Anyone (view)
    /// @return sqrtPriceX96 The oracle price, Q64.96, strictly positive.
    /// @return updatedAt Unix timestamp (seconds) at which the underlying source last updated.
    function latestSqrtPrice() external view returns (uint160 sqrtPriceX96, uint64 updatedAt);
}
