// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolId} from "v4-core/src/types/PoolId.sol";
import {RangeTracking} from "../types/HoldfastTypes.sol";

/// @title IHoldfastHook
/// @notice Uniswap v4 hook that makes a pool *curated* (only the vault may add liquidity), triggers the
///         period freeze on the first swap after the boundary, and tracks the vault range's time in range.
/// @dev SPEC.md §3.1, §4; ARCHITECTURE.md §2, §5.3; V4_INTEGRATION.md §2–§3, §7. The hook is thin by design
///      (CLAUDE.md rule 12): every callback does bounded, constant-time work and none can revert because of
///      vault or oracle state (CLAUDE.md rule 4). The hook's only non-callback state-changing functions are
///      `bindVault` (one-time, `initializer` only) and the two vault-only setters (ADR-017).
///      Permissions are exactly: beforeInitialize, beforeAddLiquidity, beforeSwap, afterSwap, beforeDonate.
interface IHoldfastHook {
    // ─── Events ───────────────────────────────────────────────────────────────────────────────────

    /// @notice The vault was bound to this hook. Emitted once.
    /// @param vault The bound vault.
    event VaultBound(address indexed vault);

    /// @notice The curated pool was registered during `beforeInitialize`.
    /// @param poolId The id of the one pool this hook serves.
    event PoolRegistered(PoolId indexed poolId);

    /// @notice The vault updated the period schedule (at pool seed and at every settlement).
    /// @param periodIndex Index of the period that is now running.
    /// @param periodEnd Unix timestamp (seconds) at which the boundary fires.
    event PeriodSet(uint64 indexed periodIndex, uint64 periodEnd);

    /// @notice The vault updated the mirrored range of its strategy position.
    /// @param lower Lower tick (inclusive), aligned to tickSpacing.
    /// @param upper Upper tick (exclusive), aligned to tickSpacing.
    event ActiveRangeSet(int24 lower, int24 upper);

    /// @notice The boundary callback into the vault failed; the swap continued (CLAUDE.md rule 4).
    /// @dev Emitted at most once per period because the fired flag is set before the external call.
    /// @param periodIndex The period whose boundary callback failed.
    /// @param reason Raw revert data from the vault (empty on out-of-gas).
    event BoundaryCallbackFailed(uint64 indexed periodIndex, bytes reason);

    // ─── Errors ───────────────────────────────────────────────────────────────────────────────────

    /// @notice Caller of `bindVault` is not the `initializer`.
    /// @param caller The offending caller.
    error OnlyInitializer(address caller);

    /// @notice Caller of a vault-only setter is not the bound vault.
    /// @param caller The offending caller.
    error OnlyVault(address caller);

    /// @notice `bindVault` was already called.
    error VaultAlreadyBound();

    /// @notice A required address argument was zero.
    error ZeroAddress();

    /// @notice A vault-gated callback ran before `bindVault`.
    error VaultNotBound();

    /// @notice `beforeInitialize` sender is not the bound vault (SPEC.md §4.2).
    /// @param sender The offending initializer.
    error InitializeSenderNotVault(address sender);

    /// @notice `key.hooks` is not this hook (SPEC.md §4.2).
    /// @param hooks The hook address in the pool key.
    error WrongHook(address hooks);

    /// @notice This hook already serves a pool (SPEC.md §4.2: one pool per hook).
    error PoolAlreadyInitialized();

    /// @notice A pool currency is the native currency; Holdfast is ERC-20 only (SPEC.md §4.2).
    error NativeCurrencyNotSupported();

    /// @notice The pool fee is the dynamic-fee flag; Holdfast requires a static fee (SPEC.md §4.2).
    error DynamicFeeNotSupported();

    /// @notice Liquidity was added by a sender other than the vault (SPEC.md §4.3, T-01).
    error OnlyVaultLiquidity();

    /// @notice `donate` is always disabled (SPEC.md §4.4, T-02).
    error DonationsDisabled();

    /// @notice The first swap past the boundary supplied too little gas for the boundary callback (T-20,
    ///         ADR-023). Depends only on the gas the swapper provided, never on vault or oracle state.
    error InsufficientGasForBoundary();

    /// @notice The mirrored range is not a valid half-open interval.
    /// @param lower Offending lower tick.
    /// @param upper Offending upper tick.
    error InvalidActiveRange(int24 lower, int24 upper);

    /// @notice `setPeriod` arguments do not advance the schedule.
    /// @param periodIndex Offending period index.
    /// @param periodEnd Offending period end.
    error InvalidPeriod(uint64 periodIndex, uint64 periodEnd);

    // ─── State-changing (non-callback) ────────────────────────────────────────────────────────────

    /// @notice Binds the vault, once (SPEC.md §4.1, ARCHITECTURE.md §2.2).
    /// @dev Reverts `OnlyInitializer` unless `msg.sender == initializer`, `VaultAlreadyBound` if already
    ///      bound, `ZeroAddress` for the zero address. After this the `initializer` has no power.
    /// @custom:access `initializer` only, once
    /// @custom:emits VaultBound
    /// @param vault_ The vault that will own all liquidity and receive boundary callbacks.
    function bindVault(
        address vault_
    ) external;

    /// @notice Mirrors the vault's strategy range and re-evaluates `inRange` at the current tick
    ///         (SPEC.md §4.7, ACCOUNTING.md §10).
    /// @dev Accrues in-range seconds up to now before switching ranges. O(1), no external calls except a
    ///      `getSlot0` read.
    /// @custom:access Vault only
    /// @custom:emits ActiveRangeSet
    /// @param lower Lower tick (inclusive), aligned to tickSpacing, `< upper`.
    /// @param upper Upper tick (exclusive).
    function setActiveRange(
        int24 lower,
        int24 upper
    ) external;

    /// @notice Sets the running period and clears the boundary-fired flag (SPEC.md §4.7, §8.9, ADR-017).
    /// @dev Called at seed (period 0) and at every settlement. `newPeriodEnd` must be in the future and
    ///      greater than the current end, and `newPeriodIndex` must be strictly greater than the current index except at the first call.
    /// @custom:access Vault only
    /// @custom:emits PeriodSet
    /// @param newPeriodIndex Index of the period that is now running.
    /// @param newPeriodEnd Unix timestamp (seconds) at which this period's boundary fires.
    function setPeriod(
        uint64 newPeriodIndex,
        uint64 newPeriodEnd
    ) external;

    // ─── Views ────────────────────────────────────────────────────────────────────────────────────

    /// @notice The vault bound to this hook, or the zero address before `bindVault`.
    function vault() external view returns (address);

    /// @notice The one address allowed to call `bindVault`.
    function initializer() external view returns (address);

    /// @notice The id of the curated pool, or the zero id before `beforeInitialize`.
    function poolId() external view returns (PoolId);

    /// @notice Index of the period the hook believes is running.
    function periodIndex() external view returns (uint64);

    /// @notice Unix timestamp (seconds) at which the running period's boundary fires; 0 before the first
    ///         `setPeriod`, in which case the boundary never fires.
    function periodEnd() external view returns (uint64);

    /// @notice Whether the boundary callback already fired (or failed) for the running period.
    function boundaryFired() external view returns (bool);

    /// @notice The mirrored strategy range.
    /// @return lower Lower tick (inclusive).
    /// @return upper Upper tick (exclusive).
    function activeRange() external view returns (int24 lower, int24 upper);

    /// @notice Raw stored range-tracking state (not accrued to now).
    function rangeTracking() external view returns (RangeTracking memory);

    /// @notice Range stats accrued to the current timestamp, without writing state (SPEC.md §9).
    /// @return inRange Whether the last observed tick is inside the active range.
    /// @return outOfRangeSince Unix timestamp since which the range has been continuously out of range,
    ///         0 if in range.
    /// @return inRangeSeconds Cumulative seconds in range since deployment, including the open interval.
    function rangeStats() external view returns (bool inRange, uint64 outOfRangeSince, uint64 inRangeSeconds);

    /// @notice Gas forwarded to `vault.onBoundary()` from `beforeSwap` (SPEC.md §4.5).
    function BOUNDARY_GAS_LIMIT() external view returns (uint256);

    /// @notice Gas that must remain after the boundary call's forwarded gas, for the rest of the swap
    ///         (ADR-023).
    function BOUNDARY_GAS_RESERVE() external view returns (uint256);
}
