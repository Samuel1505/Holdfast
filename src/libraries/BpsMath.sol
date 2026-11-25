// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @title BpsMath
/// @notice Basis-point helpers with an explicit rounding direction on every division.
/// @dev ACCOUNTING.md §1 and §9. `1 bps = 1 / 10_000`. All products use `FullMath` so they cannot overflow
///      256 bits before the division.
library BpsMath {
    /// @notice Basis points in one whole, `BPS = 10_000`.
    uint256 internal constant BPS = 10_000;

    /// @notice A denominator was zero.
    error ZeroDenominator();

    /// @notice A basis-point value above `BPS` was used where only `<= BPS` is meaningful.
    /// @param bps The offending value.
    error BpsAboveBase(uint256 bps);

    /// @notice `amount * bps / BPS`, rounded DOWN.
    /// @dev Round down: fees, coupons and payouts never overpay the party being paid (ACCOUNTING.md §9.1).
    /// @param amount Amount in any unit.
    /// @param bps Basis points; values above `BPS` are allowed (a multiplier above one).
    /// @return The scaled amount, same unit as `amount`.
    function mulBpsDown(
        uint256 amount,
        uint256 bps
    ) internal pure returns (uint256) {
        // Rounds down: callers use this for amounts paid out.
        return FullMath.mulDiv(amount, bps, BPS);
    }

    /// @notice `amount * bps / BPS`, rounded UP.
    /// @dev Round up: bounds and requirements are conservative (ACCOUNTING.md §9.1).
    /// @param amount Amount in any unit.
    /// @param bps Basis points; values above `BPS` are allowed.
    /// @return The scaled amount, same unit as `amount`.
    function mulBpsUp(
        uint256 amount,
        uint256 bps
    ) internal pure returns (uint256) {
        // Rounds up: callers use this for bounds that must not be understated.
        return FullMath.mulDivRoundingUp(amount, bps, BPS);
    }

    /// @notice `numerator * BPS / denominator`, rounded UP: the ratio of two like-unit quantities in bps.
    /// @dev Reverts `ZeroDenominator` for a zero denominator. Round up so a deviation check is conservative.
    /// @param numerator Numerator in any unit.
    /// @param denominator Denominator in the same unit, non-zero.
    /// @return The ratio in basis points.
    function ratioBpsUp(
        uint256 numerator,
        uint256 denominator
    ) internal pure returns (uint256) {
        if (denominator == 0) revert ZeroDenominator();
        // Rounds up: the measured ratio is never understated.
        return FullMath.mulDivRoundingUp(numerator, BPS, denominator);
    }

    /// @notice `BPS - bps`.
    /// @dev Reverts `BpsAboveBase` if `bps > BPS`.
    /// @param bps Basis points in `[0, BPS]`.
    /// @return `BPS - bps`.
    function complementBps(
        uint256 bps
    ) internal pure returns (uint256) {
        if (bps > BPS) revert BpsAboveBase(bps);
        return BPS - bps;
    }
}
