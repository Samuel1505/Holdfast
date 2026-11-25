// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {BpsMath} from "./BpsMath.sol";

/// @title Grading
/// @notice The curator's grade against the benchmark, the performance fee on positive grades, and the
///         skill-loss cover waterfall (escrow, then bond, then depositors).
/// @dev ACCOUNTING.md §4–§5. `grade = V1 - V0 * B1 / B0`. All values are quote units (raw token1).
library Grading {
    /// @notice What `V1` would be had the vault's starting capital earned the benchmark's return.
    /// @dev ACCOUNTING.md §4: `ceil(V0 * B1 / B0)`. Rounds UP so the grade errs against the curator.
    ///      Reverts (division by zero) if `b0Quote == 0`; `grade` guards that case first.
    /// @param v0Quote Vault value at period start.
    /// @param b0Quote Benchmark value at period start, non-zero.
    /// @param b1Quote Benchmark value at period end.
    /// @return impliedV1Quote The benchmark-implied end value.
    function impliedValueEnd(
        uint256 v0Quote,
        uint256 b0Quote,
        uint256 b1Quote
    ) internal pure returns (uint256) {
        // Rounds up: the benchmark-implied value is never understated, so the grade is never overstated.
        return FullMath.mulDivRoundingUp(v0Quote, b1Quote, b0Quote);
    }

    /// @notice The period grade `V1 - impliedV1`, signed.
    /// @dev Returns 0 when `b0Quote == 0` (benchmark empty; only possible before the first deposit). Reverts
    ///      if a value exceeds `int256` (SafeCast).
    /// @param v0Quote Vault value at period start.
    /// @param v1Quote Vault value at period end.
    /// @param b0Quote Benchmark value at period start.
    /// @param b1Quote Benchmark value at period end.
    /// @return gradeQuote The curator's value added over doing nothing, in quote units.
    function grade(
        uint256 v0Quote,
        uint256 v1Quote,
        uint256 b0Quote,
        uint256 b1Quote
    ) internal pure returns (int256 gradeQuote) {
        if (b0Quote == 0) return 0;
        gradeQuote = SafeCast.toInt256(v1Quote) - SafeCast.toInt256(impliedValueEnd(v0Quote, b0Quote, b1Quote));
    }

    /// @notice Performance fee on the excess: `grade * performanceFeeBps / BPS` when the grade is positive and
    ///         the curator is liable for the period.
    /// @dev ACCOUNTING.md §4.1. Rounds DOWN: the curator is never overpaid.
    /// @param gradeQuote The period grade.
    /// @param liable `curatorLiable` captured at period open.
    /// @param performanceFeeBps Fee in basis points of the positive grade.
    /// @return feeQuote Fee in quote units, accrued to escrow.
    function performanceFee(
        int256 gradeQuote,
        bool liable,
        uint256 performanceFeeBps
    ) internal pure returns (uint256 feeQuote) {
        if (gradeQuote <= 0 || !liable) return 0;
        // Rounds down: the curator is never overpaid.
        // casting to 'uint256' is safe because `gradeQuote > 0` was checked above.
        // forge-lint: disable-next-line(unsafe-typecast)
        feeQuote = BpsMath.mulBpsDown(uint256(gradeQuote), performanceFeeBps);
    }

    /// @notice Splits a skill loss across previous escrow, bond, and depositors.
    /// @dev ACCOUNTING.md §5. `coverEscrow = min(ePrev, loss)`; `coverBond = min(bond, cap, loss - coverEscrow)`
    ///      where `cap = ceil(bond * capBps / BPS)` (rounds UP: the per-period cap is never understated against
    ///      depositors, and `capBps <= BPS` keeps it `<= bond`); `uncovered = loss - coverEscrow - coverBond`
    ///      is borne by depositors through the waterfall. All three are zero unless `gradeQuote < 0` and the
    ///      curator is liable.
    /// @param gradeQuote The period grade.
    /// @param escrowPrevQuote Unvested escrow from the previous period (`E_prev`).
    /// @param bond1 Bond in raw token1 units (1 quote unit per token unit).
    /// @param liable `curatorLiable` captured at period open.
    /// @param bondCoverCapBps Per-period cap on the bond draw, in bps of the bond (10_000 = uncapped).
    /// @return coverEscrowQuote Covered from escrow.
    /// @return coverBondQuote Covered from the bond.
    /// @return uncoveredQuote Left for depositors.
    function skillCover(
        int256 gradeQuote,
        uint256 escrowPrevQuote,
        uint256 bond1,
        bool liable,
        uint256 bondCoverCapBps
    ) internal pure returns (uint256 coverEscrowQuote, uint256 coverBondQuote, uint256 uncoveredQuote) {
        if (gradeQuote >= 0 || !liable) return (0, 0, 0);
        // casting to 'uint256' is safe because `gradeQuote < 0` was checked above (negation of int256.min reverts).
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 loss = uint256(-gradeQuote);

        coverEscrowQuote = loss < escrowPrevQuote ? loss : escrowPrevQuote;
        uint256 remaining = loss - coverEscrowQuote;

        // Rounds up, then bounded by the bond itself (capBps above BPS cannot draw more than exists).
        uint256 maxDraw = BpsMath.mulBpsUp(bond1, bondCoverCapBps);
        if (maxDraw > bond1) maxDraw = bond1;
        coverBondQuote = remaining < maxDraw ? remaining : maxDraw;
        uncoveredQuote = remaining - coverBondQuote;
    }
}
