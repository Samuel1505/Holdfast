// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {BaseHook} from "uniswap-hooks/src/base/BaseHook.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {IHoldfastHook} from "./interfaces/IHoldfastHook.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {RangeTracking} from "./types/HoldfastTypes.sol";

/// @title HoldfastHook
/// @notice Makes one Uniswap v4 pool *curated*: only the vault may add liquidity, donations are impossible, and
///         the time the vault's range spends in range is tracked in O(1) per swap.
/// @dev SPEC.md §3.1, §4; ARCHITECTURE.md §2; V4_INTEGRATION.md §2–§4. Thin by design (CLAUDE.md rule 12): the
///      hook holds only what its O(1) callbacks need. Permissions are exactly beforeInitialize,
///      beforeAddLiquidity, beforeSwap, afterSwap, beforeDonate; the address must be mined to match
///      (`Hooks.validateHookPermissions` in the `BaseHook` constructor). `beforeSwap` currently only returns the
///      period-boundary trigger (SPEC.md §4.5, ADR-006, ADR-023) fires `vault.onBoundary()` on the first swap at or
///      after `periodEnd`, under a gas cap and a gas guard.
contract HoldfastHook is BaseHook, IHoldfastHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @inheritdoc IHoldfastHook
    address public immutable initializer;

    /// @inheritdoc IHoldfastHook
    uint256 public constant BOUNDARY_GAS_LIMIT = 450_000;

    /// @inheritdoc IHoldfastHook
    uint256 public constant BOUNDARY_GAS_RESERVE = 100_000;

    /// @dev Gas that must be available when the boundary is due: the forwarded limit grossed up for the 63/64 rule
    ///      (rounded up) plus the reserve for the rest of the swap.
    uint256 private constant _GAS_REQUIRED = (BOUNDARY_GAS_LIMIT * 64 + 62) / 63 + BOUNDARY_GAS_RESERVE;

    /// @inheritdoc IHoldfastHook
    address public vault;

    /// @inheritdoc IHoldfastHook
    PoolId public poolId;

    /// @inheritdoc IHoldfastHook
    uint64 public periodIndex;

    /// @inheritdoc IHoldfastHook
    uint64 public periodEnd;

    /// @inheritdoc IHoldfastHook
    bool public boundaryFired;

    /// @dev Mirror of the vault's strategy range, `[_activeLower, _activeUpper)`.
    int24 private _activeLower;
    int24 private _activeUpper;

    /// @dev In-range tracking (ACCOUNTING.md §10).
    RangeTracking private _tracking;

    /// @notice Restricts a function to the bound vault.
    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault(msg.sender);
        _;
    }

    /// @param poolManager_ The v4 PoolManager.
    /// @param initializer_ The one address allowed to call `bindVault`. Reverts `ZeroAddress` if zero.
    constructor(
        IPoolManager poolManager_,
        address initializer_
    ) BaseHook(poolManager_) {
        if (initializer_ == address(0)) revert ZeroAddress();
        initializer = initializer_;
    }

    // ─── Permissions ──────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
        permissions.beforeSwap = true;
        permissions.afterSwap = true;
        permissions.beforeDonate = true;
    }

    // ─── Binding and vault-only setters ───────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastHook
    function bindVault(
        address vault_
    ) external {
        if (msg.sender != initializer) revert OnlyInitializer(msg.sender);
        if (vault != address(0)) revert VaultAlreadyBound();
        if (vault_ == address(0)) revert ZeroAddress();
        vault = vault_;
        emit VaultBound(vault_);
    }

    /// @inheritdoc IHoldfastHook
    function setActiveRange(
        int24 lower,
        int24 upper
    ) external onlyVault {
        if (lower >= upper) revert InvalidActiveRange(lower, upper);
        // Accrue against the old range up to now, then switch ranges and re-evaluate at the current tick.
        _track();
        _activeLower = lower;
        _activeUpper = upper;
        _track();
        emit ActiveRangeSet(lower, upper);
    }

    /// @inheritdoc IHoldfastHook
    function setPeriod(
        uint64 newPeriodIndex,
        uint64 newPeriodEnd
    ) external onlyVault {
        // The first call (no period set yet) may use any index; later calls must advance both values.
        bool first = periodEnd == 0;
        // Periods are defined in wall-clock seconds (CONVENTIONS.md); the vault supplies `now + periodLength`.
        // forge-lint: disable-next-line(block-timestamp)
        if (newPeriodEnd <= block.timestamp || (!first && (newPeriodIndex <= periodIndex || newPeriodEnd <= periodEnd)))
        {
            revert InvalidPeriod(newPeriodIndex, newPeriodEnd);
        }
        periodIndex = newPeriodIndex;
        periodEnd = newPeriodEnd;
        boundaryFired = false;
        emit PeriodSet(newPeriodIndex, newPeriodEnd);
    }

    // ─── Views ────────────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastHook
    function activeRange() external view returns (int24 lower, int24 upper) {
        return (_activeLower, _activeUpper);
    }

    /// @inheritdoc IHoldfastHook
    function rangeTracking() external view returns (RangeTracking memory) {
        return _tracking;
    }

    /// @inheritdoc IHoldfastHook
    function rangeStats() external view returns (bool inRange, uint64 outOfRangeSince, uint64 inRangeSeconds) {
        return RangeLib.accrued(_tracking, SafeCast.toUint64(block.timestamp));
    }

    // ─── Callbacks (internal forms, called through BaseHook's onlyPoolManager entrypoints) ────────

    /// @dev SPEC.md §4.2. Reverts unless the sender is the bound vault, the key names this hook, no pool is
    ///      registered yet, both currencies are ERC-20, and the fee is static.
    function _beforeInitialize(
        address sender,
        PoolKey calldata key,
        uint160
    ) internal override returns (bytes4) {
        if (vault == address(0)) revert VaultNotBound();
        if (sender != vault) revert InitializeSenderNotVault(sender);
        if (address(key.hooks) != address(this)) revert WrongHook(address(key.hooks));
        if (PoolId.unwrap(poolId) != bytes32(0)) revert PoolAlreadyInitialized();
        if (key.currency0.isAddressZero() || key.currency1.isAddressZero()) revert NativeCurrencyNotSupported();
        if (LPFeeLibrary.isDynamicFee(key.fee)) revert DynamicFeeNotSupported();

        poolId = key.toId();
        emit PoolRegistered(poolId);
        return this.beforeInitialize.selector;
    }

    /// @dev SPEC.md §4.3, T-01. Only the vault may add liquidity.
    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) internal view override returns (bytes4) {
        if (sender != vault) revert OnlyVaultLiquidity();
        return this.beforeAddLiquidity.selector;
    }

    /// @dev SPEC.md §4.4, T-02. A donation would credit the benchmark or vault position and distort grading.
    function _beforeDonate(
        address,
        PoolKey calldata,
        uint256,
        uint256,
        bytes calldata
    ) internal pure override returns (bytes4) {
        revert DonationsDisabled();
    }

    /// @dev SPEC.md §4.5, ADR-006, ADR-017, ADR-023. On the first swap at or after `periodEnd` the hook asks the vault to
    ///      freeze the period. The one revert on the swap path is `InsufficientGasForBoundary`, which depends only on the
    ///      gas the swapper supplied (T-20): the check guarantees the vault really receives `BOUNDARY_GAS_LIMIT` after
    ///      EIP-150's 63/64 rule, so a swapper cannot starve the freeze after the fired flag is set. Everything else about
    ///      the callback is non-reverting (T-12): the flag is set before the call, the call is capped, and a failure is
    ///      only logged.
    function _beforeSwap(
        address,
        PoolKey calldata,
        SwapParams calldata,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        uint64 end = periodEnd;
        // Periods are wall-clock intervals (CONVENTIONS.md); a miner's few seconds of skew only moves the freeze.
        // forge-lint: disable-next-line(block-timestamp)
        if (end != 0 && !boundaryFired && block.timestamp >= end) {
            if (gasleft() < _GAS_REQUIRED) revert InsufficientGasForBoundary();
            boundaryFired = true;
            // The vault is trusted code bound once; the revert data is bounded by the gas cap.
            try IHoldfastVault(vault).onBoundary{gas: BOUNDARY_GAS_LIMIT}() {}
            catch (bytes memory reason) {
                // The vault is trusted and the flag is already set, so a re-entrant call cannot repeat this log.
                // forge-lint: disable-next-line(reentrancy-events)
                emit BoundaryCallbackFailed(periodIndex, reason);
            }
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @dev SPEC.md §4.6. O(1): one `slot0` read and one storage write; no external calls into Holdfast.
    function _afterSwap(
        address,
        PoolKey calldata,
        SwapParams calldata,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        _track();
        return (this.afterSwap.selector, 0);
    }

    // ─── Internal ─────────────────────────────────────────────────────────────────────────────────

    /// @dev Advances range tracking to now at the pool's current tick. A no-op until a range is mirrored.
    function _track() private {
        if (_activeLower >= _activeUpper) return;
        (, int24 tick,,) = poolManager.getSlot0(poolId);
        _tracking = RangeLib.track(_tracking, tick, SafeCast.toUint64(block.timestamp), _activeLower, _activeUpper);
    }
}
