// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PeriodRecord, RecordInput, SeedInput, SeedPlan, SettleInput} from "../types/HoldfastTypes.sol";

/// @title IHoldfastSettlement
/// @notice The vault's stateless computation engine (ADR-031, ADR-031a): pure functions over values the vault passes in.
/// @dev The engine has no storage, holds no assets or claims, and has no privileged caller. Its address is an
///      immutable of the vault. Every function is `pure`, so the vault reaches it with a `STATICCALL` and a wrong
///      answer can only be a wrong number, which the vault re-checks against the accounting identity before it
///      commits anything (`SettlementIdentityViolated`).
interface IHoldfastSettlement {
    /// @notice Prices and sizes both seed positions (SPEC.md §5.2, ADR-004): spot guard, minimum value, the benchmark's
    ///         share, both ranges and the liquidity each allotment buys at spot.
    /// @dev Reverts `SpotDeviationTooHigh`, `SeedTooSmall`. Leaves `payer` zero for the vault to fill.
    /// @param input The seed's inputs.
    /// @return plan The plan the seed unlock executes.
    function planSeed(
        SeedInput calldata input
    ) external pure returns (SeedPlan memory plan);

    /// @notice The spot guard and the new benchmark range for a settlement (SPEC.md §8.2, §8.8).
    /// @dev Reverts `SpotDeviationTooHigh` if the curated pool's spot is more than `maxOracleDeviationBps` from `P`.
    /// @param input The settlement's inputs.
    /// @return benchLower New benchmark lower tick.
    /// @return benchUpper New benchmark upper tick.
    function planSettle(
        SettleInput calldata input
    ) external pure returns (int24 benchLower, int24 benchUpper);

    /// @notice Assembles the record of a period: values `V1` and `B1` from the frozen quantities at the settlement price
    ///         and copies the rest of the inputs (SPEC.md §9.1).
    /// @param input The period's inputs.
    /// @return record The record to store.
    function buildRecord(
        RecordInput calldata input
    ) external pure returns (PeriodRecord memory record);
}
