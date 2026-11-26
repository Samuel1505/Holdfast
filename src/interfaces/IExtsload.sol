// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IExtsload
/// @notice Raw storage reads, the same shape as the PoolManager's `IExtsload` (ADR-031a).
/// @dev Exposes nothing a view function could not already reveal: every vault slot is public chain state. It exists so
///      `HoldfastLens` can decode the vault's struct views without the vault carrying their ABI encoders.
interface IExtsload {
    /// @notice Reads one storage slot of the contract.
    /// @param slot The slot.
    /// @return value Its content.
    function extsload(
        bytes32 slot
    ) external view returns (bytes32 value);

    /// @notice Reads `nSlots` consecutive storage slots starting at `startSlot`.
    /// @param startSlot The first slot.
    /// @param nSlots How many slots.
    /// @return values Their content, in order.
    function extsload(
        bytes32 startSlot,
        uint256 nSlots
    ) external view returns (bytes32[] memory values);
}
