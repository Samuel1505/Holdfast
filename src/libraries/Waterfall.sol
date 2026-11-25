// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {BpsMath} from "./BpsMath.sol";

/// @title Waterfall
/// @notice Allocation of the depositors' period PnL between StableLP (senior) and ActiveLP (junior), and the
///         post-settlement reconciliation that makes ActiveLP the residual claimant.
/// @dev ACCOUNTING.md §6, §9.2; ADR-009. StableLP's coupon is paid only from gains. `J = D1 - S1` is always
///      derived, never computed independently, so `S1 + J1 == D1` holds with zero dust and every rounding error
///      lands on ActiveLP.
library Waterfall {
    /// @notice Seconds in the year over which `seniorTargetBps` is annualised.
    uint256 internal constant YEAR = 365 days;

    /// @notice StableLP's coupon for `elapsedSeconds`: `S0 * seniorTargetBps * elapsed / (BPS * YEAR)`.
    /// @dev Rounds DOWN: StableLP is never overpaid (ACCOUNTING.md §9.1).
    /// @param s0Quote StableLP claim at period start.
    /// @param seniorTargetBps Annualised target return in basis points.
    /// @param elapsedSeconds Seconds from period start to settlement.
    /// @return couponQuote The target coupon in quote units.
    function coupon(
        uint256 s0Quote,
        uint256 seniorTargetBps,
        uint256 elapsedSeconds
    ) internal pure returns (uint256 couponQuote) {
        // Rounds down: the senior coupon is never overpaid.
        couponQuote = FullMath.mulDiv(s0Quote, seniorTargetBps * elapsedSeconds, BpsMath.BPS * YEAR);
    }

    /// @notice Allocates the depositor pool `d1Quote` between the tranches.
    /// @dev ACCOUNTING.md §6.2. With `G = D1 - (S0 + J0)`:
    ///      gain (`G >= 0`): `toS = min(G, coupon)`, `S1 = S0 + toS`;
    ///      loss (`G < 0`): `toJ = min(loss, J0)`, `S1 = S0 - (loss - toJ)`;
    ///      always `J1 = D1 - S1`. Never reverts for any inputs with `d1Quote >= 0`: in a loss
    ///      `loss - toJ <= S0` because `loss <= S0 + J0`.
    /// @param d1Quote Depositor pool value after skill adjustments (`D1`).
    /// @param s0Quote StableLP claim at period start.
    /// @param j0Quote ActiveLP claim at period start.
    /// @param seniorTargetBps Annualised StableLP target in basis points.
    /// @param elapsedSeconds Seconds from period start to settlement.
    /// @return s1Quote StableLP claim after allocation.
    /// @return j1Quote ActiveLP claim after allocation (residual).
    function allocate(
        uint256 d1Quote,
        uint256 s0Quote,
        uint256 j0Quote,
        uint256 seniorTargetBps,
        uint256 elapsedSeconds
    ) internal pure returns (uint256 s1Quote, uint256 j1Quote) {
        uint256 start = s0Quote + j0Quote;
        if (d1Quote >= start) {
            uint256 gain = d1Quote - start;
            uint256 couponQuote = coupon(s0Quote, seniorTargetBps, elapsedSeconds);
            s1Quote = s0Quote + (gain < couponQuote ? gain : couponQuote);
        } else {
            uint256 loss = start - d1Quote;
            uint256 toActive = loss < j0Quote ? loss : j0Quote; // ActiveLP absorbs first
            s1Quote = s0Quote - (loss - toActive); // StableLP absorbs only what ActiveLP cannot
        }
        j1Quote = d1Quote - s1Quote; // residual claimant: all rounding lands here
    }

    /// @notice Reconciles the ledger to live assets after settlement (ACCOUNTING.md §9.2).
    /// @dev `J = aLive - S - eNew`. If that would underflow, ActiveLP is set to zero and StableLP is reduced by
    ///      the shortfall (clamped at `S`); the amount deducted is returned so the vault can emit
    ///      `RoundingShortfall`. `eNew <= grade * feeBps <= aLive` in practice, so the clamp is a backstop.
    /// @param aLiveQuote Live value of all managed assets at the settlement price.
    /// @param sQuote StableLP claim.
    /// @param eNewQuote Escrow claim after settlement.
    /// @return s1Quote StableLP claim after reconciliation.
    /// @return jQuote ActiveLP claim (residual).
    /// @return shortfallQuote Quote units deducted from StableLP, 0 in the normal case.
    function reconcile(
        uint256 aLiveQuote,
        uint256 sQuote,
        uint256 eNewQuote
    ) internal pure returns (uint256 s1Quote, uint256 jQuote, uint256 shortfallQuote) {
        uint256 claims = sQuote + eNewQuote;
        if (aLiveQuote >= claims) return (sQuote, aLiveQuote - claims, 0);
        uint256 missing = claims - aLiveQuote;
        shortfallQuote = missing < sQuote ? missing : sQuote;
        s1Quote = sQuote - shortfallQuote;
        jQuote = 0;
    }
}
