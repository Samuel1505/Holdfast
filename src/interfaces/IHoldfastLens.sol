// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {
    BondInfo,
    CuratorInfo,
    CuratorPolicy,
    FrozenQuantities,
    LedgerBuckets,
    Params,
    PeriodRecord
} from "../types/HoldfastTypes.sol";

/// @title IHoldfastLens
/// @notice The vault's struct views (SPEC.md §9), decoded from raw storage so the vault does not carry their ABI
///         encoders (ADR-031a).
/// @dev Stateless and view-only; not part of custody. Each function returns exactly what the vault's former public
///      getter of the same name returned.
interface IHoldfastLens {
    /// @notice The owner-tunable parameters in force.
    function params() external view returns (Params memory);

    /// @notice The curator policy in force.
    function policy() external view returns (CuratorPolicy memory);

    /// @notice The ERC-6909 bucket ledger (ARCHITECTURE.md §3).
    function buckets() external view returns (LedgerBuckets memory);

    /// @notice The sum of every ledger bucket denominated in `currency` (ARCHITECTURE.md §3, I-01).
    /// @dev Equals the vault's ERC-6909 balance of `currency` in the PoolManager outside an unlock. Returns 0 for a
    ///      currency that is not token0 or token1.
    /// @param currency token0 or token1 of the curated pool.
    /// @return amount Raw token units accounted to the vault.
    function accountedBalance(
        Currency currency
    ) external view returns (uint256 amount);

    /// @notice The quantities frozen at the latest boundary; valid for the running period only while its
    ///         `periodIndex` equals the vault's (ADR-023).
    function frozenQuantities() external view returns (FrozenQuantities memory);

    /// @notice Curator bond state: the bond, the pending withdrawal and the bond the curator must hold (SPEC.md §7.5).
    /// @dev `requiredBond1` is `ceil(minBondBps x A)` with `A = S + J + E` as of the last settlement.
    function bondInfo() external view returns (BondInfo memory);

    /// @notice Curator status, liability, vested fees and escrow (SPEC.md §7). `payable0`/`payable1` are the curator's own
    ///         vested balance (ADR-033).
    function curatorInfo() external view returns (CuratorInfo memory);

    /// @notice The configured reference pool, or an empty key if none (SPEC.md §7.3, ADR-032).
    function referencePoolKey() external view returns (PoolKey memory);

    /// @notice The immutable record of a settled period; all zero for a period that has not settled.
    /// @param index Period index.
    function periodRecord(
        uint64 index
    ) external view returns (PeriodRecord memory);

    /// @notice The claim ledger as of the last settlement (seed values until the first settlement).
    /// @return stableQuote S, quote units.
    /// @return activeQuote J, quote units.
    /// @return escrowQuote E (unvested), quote units.
    /// @return v0Quote V0, quote units.
    /// @return b0Quote B0, quote units.
    function ledger()
        external
        view
        returns (uint256 stableQuote, uint256 activeQuote, uint256 escrowQuote, uint256 v0Quote, uint256 b0Quote);

    /// @notice The running period.
    /// @return index Index of the running period.
    /// @return start Unix timestamp at which it opened.
    /// @return end Unix timestamp at which its boundary fires.
    function currentPeriod() external view returns (uint64 index, uint64 start, uint64 end);
}
