// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHoldfastVault} from "../interfaces/IHoldfastVault.sol";
import {CuratorPolicy, ParamId, Params} from "../types/HoldfastTypes.sol";

/// @title ParamBounds
/// @notice The bounds of every owner-tunable parameter and of the curator policy, in one place.
/// @dev PARAMETERS.md §2 and SPEC.md §7.1. Used at construction and (from M8) by `queueParam`, so a value can
///      never be accepted by one path and refused by the other. Reverts with `IHoldfastVault.ParamOutOfBounds` and
///      `IHoldfastVault.PolicyOutOfBounds`. Pure; no storage access.
library ParamBounds {
    /// @notice Widest possible range in ticks, `MAX_TICK - MIN_TICK = 2 * 887_272` (PARAMETERS.md: "TickMath span");
    ///         a unit test pins it to `TickMath`.
    uint256 internal constant TICK_SPAN = 1_774_544;

    /// @notice Checks one parameter against its bounds.
    /// @dev `minRangeWidthTicks` is bounded above by the current `maxRangeWidthTicks` in `current` and vice
    ///      versa, so a change cannot cross the other bound.
    /// @param id The parameter.
    /// @param value The proposed value.
    /// @param current Parameters supplying the other side of the cross-field range-width bounds.
    /// @param tickSpacing Pool tick spacing, the floor of `minRangeWidthTicks`.
    function check(
        ParamId id,
        uint256 value,
        Params memory current,
        int24 tickSpacing
    ) internal pure {
        (uint256 min, uint256 max) = bounds(id, current, tickSpacing);
        if (value < min || value > max) revert IHoldfastVault.ParamOutOfBounds(id, value, min, max);
    }

    /// @notice Inclusive `[min, max]` bounds of a parameter.
    /// @param id The parameter.
    /// @param current Parameters supplying the other side of the cross-field range-width bounds.
    /// @param tickSpacing Pool tick spacing.
    /// @return min Smallest allowed value.
    /// @return max Largest allowed value.
    function bounds(
        ParamId id,
        Params memory current,
        int24 tickSpacing
    ) internal pure returns (uint256 min, uint256 max) {
        if (id == ParamId.PeriodLength) return (600, 30 days);
        if (id == ParamId.PerformanceFeeBps) return (0, 3000);
        if (id == ParamId.SeniorTargetBps) return (0, 2000);
        if (id == ParamId.MinJuniorBps) return (1000, 5000);
        if (id == ParamId.BenchmarkBps) return (1, 100);
        if (id == ParamId.MinBondBps) return (50, 2000);
        if (id == ParamId.BondUnlockPeriods) return (1, 10);
        if (id == ParamId.BondCoverCapBps) return (1000, 10_000);
        if (id == ParamId.MaxOracleAge) return (60, 86_400);
        if (id == ParamId.MaxOracleOutage) return (3600, 3 days);
        if (id == ParamId.MaxOracleDeviationBps) return (5, 500);
        if (id == ParamId.MaxSwapBps) return (0, 10_000);
        if (id == ParamId.MaxSwapSlippageBps) return (1, 300);
        if (id == ParamId.RebalanceCooldown) return (0, 1 days);
        if (id == ParamId.MinRangeWidthTicks) {
            return (SafeCast.toUint256(int256(tickSpacing)), current.maxRangeWidthTicks);
        }
        if (id == ParamId.MaxRangeWidthTicks) return (current.minRangeWidthTicks, TICK_SPAN);
        if (id == ParamId.MaxTvlQuote) return (0, 2 ** 255);
        // ParamId.ParamDelay is the last member.
        return (0, 14 days);
    }

    /// @notice Checks every field of `p`.
    /// @param p The parameters.
    /// @param tickSpacing Pool tick spacing.
    function validate(
        Params memory p,
        int24 tickSpacing
    ) internal pure {
        check(ParamId.PeriodLength, p.periodLength, p, tickSpacing);
        check(ParamId.PerformanceFeeBps, p.performanceFeeBps, p, tickSpacing);
        check(ParamId.SeniorTargetBps, p.seniorTargetBps, p, tickSpacing);
        check(ParamId.MinJuniorBps, p.minJuniorBps, p, tickSpacing);
        check(ParamId.BenchmarkBps, p.benchmarkBps, p, tickSpacing);
        check(ParamId.MinBondBps, p.minBondBps, p, tickSpacing);
        check(ParamId.BondUnlockPeriods, p.bondUnlockPeriods, p, tickSpacing);
        check(ParamId.BondCoverCapBps, p.bondCoverCapBps, p, tickSpacing);
        check(ParamId.MaxOracleAge, p.maxOracleAge, p, tickSpacing);
        check(ParamId.MaxOracleOutage, p.maxOracleOutage, p, tickSpacing);
        check(ParamId.MaxOracleDeviationBps, p.maxOracleDeviationBps, p, tickSpacing);
        check(ParamId.MaxSwapBps, p.maxSwapBps, p, tickSpacing);
        check(ParamId.MaxSwapSlippageBps, p.maxSwapSlippageBps, p, tickSpacing);
        check(ParamId.RebalanceCooldown, p.rebalanceCooldown, p, tickSpacing);
        check(ParamId.MinRangeWidthTicks, p.minRangeWidthTicks, p, tickSpacing);
        check(ParamId.MaxRangeWidthTicks, p.maxRangeWidthTicks, p, tickSpacing);
        check(ParamId.MaxTvlQuote, p.maxTvlQuote, p, tickSpacing);
        check(ParamId.ParamDelay, p.paramDelay, p, tickSpacing);
    }

    /// @notice Checks a curator policy against the global parameters (SPEC.md §7.1).
    /// @dev Requires `params.minRangeWidthTicks <= minWidthTicks <= maxWidthTicks <= params.maxRangeWidthTicks`,
    ///      and the keeper's re-centred range (`2 * keeperHalfWidthTicks`, a non-zero multiple of `tickSpacing`)
    ///      inside `[minWidthTicks, maxWidthTicks]`. Reverts `PolicyOutOfBounds` otherwise.
    /// @param policy The policy.
    /// @param p The global parameters.
    /// @param tickSpacing Pool tick spacing.
    function validatePolicy(
        CuratorPolicy memory policy,
        Params memory p,
        int24 tickSpacing
    ) internal pure {
        uint256 keeperWidth = 2 * uint256(policy.keeperHalfWidthTicks);
        bool ok = policy.minWidthTicks >= p.minRangeWidthTicks && policy.maxWidthTicks <= p.maxRangeWidthTicks
            && policy.minWidthTicks <= policy.maxWidthTicks && policy.keeperHalfWidthTicks != 0
            && policy.keeperHalfWidthTicks % SafeCast.toUint256(int256(tickSpacing)) == 0
            && keeperWidth >= policy.minWidthTicks && keeperWidth <= policy.maxWidthTicks;
        if (!ok) revert IHoldfastVault.PolicyOutOfBounds(policy.minWidthTicks, policy.maxWidthTicks);
    }
}
