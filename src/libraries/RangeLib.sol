// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHoldfastVault} from "../interfaces/IHoldfastVault.sol";
import {RangeTracking} from "../types/HoldfastTypes.sol";

/// @title RangeLib
/// @notice Tick alignment, oracle-centred benchmark ranges, curator range validation, and the hook's
///         in-range tracking state machine.
/// @dev ACCOUNTING.md §2.2, §3.3, §7, §10; SPEC.md §7.2, §8.8. Pure functions; no storage access.
library RangeLib {
    /// @notice `tickSpacing` must be strictly positive.
    /// @param tickSpacing The offending spacing.
    error InvalidTickSpacing(int24 tickSpacing);

    /// @notice A benchmark half-width of zero would define an empty range.
    error ZeroHalfWidth();

    /// @notice Largest multiple of `tickSpacing` that is `<= tick` (floor towards negative infinity).
    /// @dev Solidity's `/` truncates towards zero, so negative non-multiples are decremented one step.
    ///      The result may fall below `TickMath.MIN_TICK` for ticks near it; callers needing a usable tick clamp
    ///      (see `centredRange`). Reverts `InvalidTickSpacing` for `tickSpacing <= 0`.
    /// @param tick Any tick.
    /// @param tickSpacing Pool tick spacing, `> 0`.
    /// @return The aligned tick, a multiple of `tickSpacing`.
    function alignDown(
        int24 tick,
        int24 tickSpacing
    ) internal pure returns (int24) {
        if (tickSpacing <= 0) revert InvalidTickSpacing(tickSpacing);
        int24 compressed = tick / tickSpacing; // truncates towards zero
        if (tick < 0 && tick % tickSpacing != 0) compressed -= 1; // floor for negative non-multiples
        // Divide-before-multiply is the point: quantise to a multiple of the spacing (floor), not a lossy ratio.
        // forge-lint: disable-next-line(divide-before-multiply)
        return compressed * tickSpacing;
    }

    /// @notice The benchmark range: `halfWidthTicks` either side of the oracle tick aligned down to spacing.
    /// @dev ACCOUNTING.md §3.3. `centre = alignDown(getTickAtSqrtPrice(sqrtP))`, clamped to the usable tick
    ///      range so settlement cannot revert at extreme prices (CLAUDE.md rule 3); then
    ///      `lower = max(centre - half, minUsable)`, `upper = min(centre + half, maxUsable)`. The range is always
    ///      non-empty and aligned. Reverts `ZeroHalfWidth` for a zero half-width.
    /// @param sqrtPriceX96 Oracle price.
    /// @param tickSpacing Pool tick spacing, `> 0`.
    /// @param halfWidthTicks Half-width in ticks (a multiple of `tickSpacing`, validated at construction).
    /// @return lower Lower tick (inclusive).
    /// @return upper Upper tick (exclusive).
    function centredRange(
        uint160 sqrtPriceX96,
        int24 tickSpacing,
        uint24 halfWidthTicks
    ) internal pure returns (int24 lower, int24 upper) {
        if (halfWidthTicks == 0) revert ZeroHalfWidth();
        int24 minUsable = TickMath.minUsableTick(tickSpacing);
        int24 maxUsable = TickMath.maxUsableTick(tickSpacing);

        // `alignDown(tick) <= tick <= MAX_TICK` is a multiple of spacing, hence `<= maxUsable`: only the lower
        // side can fall outside the usable range (e.g. tick -887272 aligns to -887280 at spacing 60).
        int24 centre = alignDown(TickMath.getTickAtSqrtPrice(sqrtPriceX96), tickSpacing);
        if (centre < minUsable) centre = minUsable;

        int256 lo = int256(centre) - int256(uint256(halfWidthTicks));
        int256 hi = int256(centre) + int256(uint256(halfWidthTicks));
        lower = SafeCast.toInt24(lo < minUsable ? int256(minUsable) : lo);
        upper = SafeCast.toInt24(hi > maxUsable ? int256(maxUsable) : hi);
    }

    /// @notice Validates a curator-chosen range (SPEC.md §7.2 rules 3 and 4).
    /// @dev Reverts `IHoldfastVault.InvalidTickRange` if `lower >= upper` or a tick is outside TickMath bounds,
    ///      `TickNotAligned` if a tick is not a multiple of `tickSpacing`, `RangeWidthOutOfBounds` if the width
    ///      is outside `[minWidthTicks, maxWidthTicks]`.
    /// @param lower Lower tick.
    /// @param upper Upper tick.
    /// @param tickSpacing Pool tick spacing, `> 0`.
    /// @param minWidthTicks Policy minimum width in ticks.
    /// @param maxWidthTicks Policy maximum width in ticks.
    function validateRange(
        int24 lower,
        int24 upper,
        int24 tickSpacing,
        uint24 minWidthTicks,
        uint24 maxWidthTicks
    ) internal pure {
        if (lower >= upper || lower < TickMath.MIN_TICK || upper > TickMath.MAX_TICK) {
            revert IHoldfastVault.InvalidTickRange(lower, upper);
        }
        // Exact remainder tests (no rounding): a tick is aligned iff it is a multiple of the spacing.
        if (lower % tickSpacing != 0) revert IHoldfastVault.TickNotAligned(lower, tickSpacing);
        if (upper % tickSpacing != 0) revert IHoldfastVault.TickNotAligned(upper, tickSpacing);
        // casting to 'uint256' is safe because `lower < upper` was checked above, so the difference is positive.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 widthTicks = uint256(int256(upper) - int256(lower));
        if (widthTicks < minWidthTicks || widthTicks > maxWidthTicks) {
            revert IHoldfastVault.RangeWidthOutOfBounds(widthTicks, minWidthTicks, maxWidthTicks);
        }
    }

    /// @notice Whether `tick` is inside the half-open range `[lower, upper)`.
    /// @param lower Lower tick (inclusive).
    /// @param upper Upper tick (exclusive).
    /// @param tick The tick to test.
    /// @return True if `lower <= tick < upper`.
    function containsTick(
        int24 lower,
        int24 upper,
        int24 tick
    ) internal pure returns (bool) {
        return lower <= tick && tick < upper;
    }

    /// @notice Advances the in-range tracking state to `nowTimestamp` at `tick` (ACCOUNTING.md §10).
    /// @dev Accrues in-range seconds for the interval since the last update if the previous state was in range,
    ///      then evaluates the new state. Departures from the spec text: a first update that finds the tick
    ///      already out of range starts the out-of-range clock (otherwise the zero-initialised state would look
    ///      out of range since the epoch and make a keeper eligible immediately). Reverts on a
    ///      `nowTimestamp` earlier than `lastUpdate` (checked subtraction).
    /// @param state Current tracking state.
    /// @param tick Current pool tick.
    /// @param nowTimestamp Current unix time in seconds.
    /// @param lower Active range lower tick (inclusive).
    /// @param upper Active range upper tick (exclusive).
    /// @return The updated tracking state.
    function track(
        RangeTracking memory state,
        int24 tick,
        uint64 nowTimestamp,
        int24 lower,
        int24 upper
    ) internal pure returns (RangeTracking memory) {
        uint64 cumulativeSeconds = state.cumulativeInRangeSeconds;
        if (state.inRange) cumulativeSeconds += nowTimestamp - state.lastUpdate;

        bool newInRange = containsTick(lower, upper, tick);
        uint64 outSince = state.outOfRangeSince;
        if (newInRange) {
            outSince = 0;
        } else if (state.inRange || outSince == 0) {
            outSince = nowTimestamp; // just left, or first observed out of range
        }
        return RangeTracking({
            inRange: newInRange,
            lastUpdate: nowTimestamp,
            outOfRangeSince: outSince,
            cumulativeInRangeSeconds: cumulativeSeconds
        });
    }

    /// @notice Read-only view of the tracking state accrued to `nowTimestamp`, without writing.
    /// @param state Stored tracking state.
    /// @param nowTimestamp Current unix time in seconds.
    /// @return inRange Whether the last observed tick was in range.
    /// @return outOfRangeSince Unix time since which the range has been out of range, 0 if in range.
    /// @return inRangeSeconds Cumulative in-range seconds including the open interval.
    function accrued(
        RangeTracking memory state,
        uint64 nowTimestamp
    ) internal pure returns (bool inRange, uint64 outOfRangeSince, uint64 inRangeSeconds) {
        inRange = state.inRange;
        outOfRangeSince = state.outOfRangeSince;
        inRangeSeconds = state.cumulativeInRangeSeconds;
        if (inRange) inRangeSeconds += nowTimestamp - state.lastUpdate;
    }
}
