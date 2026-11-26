// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {BpsMath} from "./BpsMath.sol";

/// @title EpochMath
/// @notice Epoch share pricing (ERC-4626-style virtual offset), partial fills under the minimum-junior rule,
///         and pro-rata outflow arithmetic.
/// @dev ACCOUNTING.md §8; ADR-022. `claim` and `supply` are a tranche's post-waterfall, post-outflow ledger claim
///      (quote units) and outstanding shares (18-decimal share-wei). Every function is total on its documented
///      domain: none reverts for `claim == 0` or `supply == 0`, so a wiped or empty tranche can never brick
///      settlement (CLAUDE.md rule 3).
library EpochMath {
    /// @notice Decimals of every tranche share token.
    uint8 internal constant SHARE_DECIMALS = 18;

    /// @notice Floor of the virtual-share decimal offset (ADR-022, ADR-026).
    uint8 internal constant MIN_SHARE_DECIMALS_OFFSET = 6;

    /// @notice The quote token has more than `SHARE_DECIMALS` decimals, which no supported token has.
    /// @param quoteDecimals The offending decimals.
    error QuoteDecimalsTooLarge(uint8 quoteDecimals);

    /// @notice Scale of `pps`: quote units per share-wei, times `1e18`.
    uint256 internal constant PPS_SCALE = 1e18;

    /// @notice Scale of fill ratios and outflow fractions: `1e18` is one whole.
    uint256 internal constant FRACTION_SCALE = 1e18;

    /// @notice `minJuniorBps` must lie in `[1, BPS]`.
    /// @param minJuniorBps The offending value.
    error InvalidMinJuniorBps(uint256 minJuniorBps);

    /// @notice A fraction above `FRACTION_SCALE` was supplied.
    /// @param fraction The offending value.
    error FractionAboveBase(uint256 fraction);

    /// @notice The decimal offset for a quote token: `max(MIN_SHARE_DECIMALS_OFFSET, 18 - quoteDecimals)` (ADR-026).
    /// @dev Chosen once, in the vault constructor. For a 6-decimal quote token the offset is 12, so one whole
    ///      quote token mints one whole share at launch. Reverts `QuoteDecimalsTooLarge` above 18 decimals.
    /// @param quoteDecimals Decimals of token1.
    /// @return offset The offset, in decimals.
    function offsetFor(
        uint8 quoteDecimals
    ) internal pure returns (uint8 offset) {
        if (quoteDecimals > SHARE_DECIMALS) revert QuoteDecimalsTooLarge(quoteDecimals);
        offset = SHARE_DECIMALS - quoteDecimals;
        if (offset < MIN_SHARE_DECIMALS_OFFSET) offset = MIN_SHARE_DECIMALS_OFFSET;
    }

    /// @notice Virtual share-wei for an offset: `10 ** offset`.
    /// @param offset Decimal offset from `offsetFor`.
    /// @return virtualShares The virtual share-wei added to every supply.
    function virtualSharesFor(
        uint8 offset
    ) internal pure returns (uint256 virtualShares) {
        virtualShares = 10 ** uint256(offset);
    }

    /// @notice Price per share-wei, `(claim + 1) * 1e18 / (supply + virtualShares)`. For display only.
    /// @dev Rounds DOWN. Can floor to 0 for a very large wiped supply, so minting and payouts use
    ///      `sharesFor` / `valueFor`, never this value (ADR-022).
    /// @param claimQuote Tranche claim, quote units.
    /// @param supplyShares Outstanding shares, share-wei.
    /// @param virtualShares Virtual share-wei (`virtualSharesFor(offset)`).
    /// @return ppsE18 Quote units per share-wei, scaled by `PPS_SCALE`.
    function pps(
        uint256 claimQuote,
        uint256 supplyShares,
        uint256 virtualShares
    ) internal pure returns (uint256 ppsE18) {
        // Rounds down: a displayed price is never overstated.
        ppsE18 = FullMath.mulDiv(claimQuote + 1, PPS_SCALE, supplyShares + virtualShares);
    }

    /// @notice Shares minted for `valueQuote` of deposits: `value * (supply + virtualShares) / (claim + 1)`.
    /// @dev ACCOUNTING.md §8.1. Rounds DOWN: depositors are never over-minted.
    /// @param valueQuote Deposit value, quote units.
    /// @param claimQuote Tranche claim before the deposit, quote units.
    /// @param supplyShares Shares outstanding before the deposit, share-wei.
    /// @param virtualShares Virtual share-wei (`virtualSharesFor(offset)`).
    /// @return shares Shares to mint, share-wei.
    function sharesFor(
        uint256 valueQuote,
        uint256 claimQuote,
        uint256 supplyShares,
        uint256 virtualShares
    ) internal pure returns (uint256 shares) {
        // Rounds down: never over-mint.
        shares = FullMath.mulDiv(valueQuote, supplyShares + virtualShares, claimQuote + 1);
    }

    /// @notice Value of `shares`: `shares * (claim + 1) / (supply + virtualShares)`.
    /// @dev ACCOUNTING.md §8.1, §8.3. Rounds DOWN: withdrawers are never overpaid. Over all outstanding shares
    ///      the result is `<= claim` (I-10).
    /// @param shares Shares to value, share-wei.
    /// @param claimQuote Tranche claim, quote units.
    /// @param supplyShares Shares outstanding, share-wei.
    /// @param virtualShares Virtual share-wei (`virtualSharesFor(offset)`).
    /// @return valueQuote Value in quote units.
    function valueFor(
        uint256 shares,
        uint256 claimQuote,
        uint256 supplyShares,
        uint256 virtualShares
    ) internal pure returns (uint256 valueQuote) {
        // Rounds down: never overpay.
        valueQuote = FullMath.mulDiv(shares, claimQuote + 1, supplyShares + virtualShares);
    }

    /// @notice How much of a StableLP deposit fits under the minimum-junior ratio, and the fill ratio.
    /// @dev ACCOUNTING.md §8.2. ActiveLP deposits fill first: `J' = J + depJ`,
    ///      `maxS' = J' * (BPS - minJuniorBps) / minJuniorBps` (rounds DOWN), `room = max(maxS' - S, 0)`,
    ///      `fillS = min(depS, room)`, `fillRatio = fillS * 1e18 / depS` (rounds DOWN). With no StableLP deposit
    ///      the ratio is `FRACTION_SCALE` (nothing to refund). Reverts `InvalidMinJuniorBps` outside `[1, BPS]`.
    /// @param depValueStableQuote Pending StableLP deposit value.
    /// @param stableQuote StableLP claim after the waterfall and outflows (`S`).
    /// @param activeQuote ActiveLP claim after the waterfall and outflows (`J`).
    /// @param depValueActiveQuote Pending ActiveLP deposit value (always filled).
    /// @param minJuniorBps Minimum ActiveLP share of `S + J`, in basis points.
    /// @return fillStableQuote Filled StableLP value.
    /// @return fillRatio Filled fraction of the StableLP deposit, `1e18` = all.
    function fillStable(
        uint256 depValueStableQuote,
        uint256 stableQuote,
        uint256 activeQuote,
        uint256 depValueActiveQuote,
        uint256 minJuniorBps
    ) internal pure returns (uint256 fillStableQuote, uint256 fillRatio) {
        if (minJuniorBps == 0 || minJuniorBps > BpsMath.BPS) revert InvalidMinJuniorBps(minJuniorBps);
        if (depValueStableQuote == 0) return (0, FRACTION_SCALE);

        uint256 activePost = activeQuote + depValueActiveQuote;
        // Rounds down: the cap on StableLP is never overstated.
        uint256 maxStable = FullMath.mulDiv(activePost, BpsMath.BPS - minJuniorBps, minJuniorBps);
        uint256 room = maxStable > stableQuote ? maxStable - stableQuote : 0;
        fillStableQuote = depValueStableQuote < room ? depValueStableQuote : room;
        // Rounds down: a user's filled value derived from this ratio never exceeds `fillStableQuote` in total.
        fillRatio = FullMath.mulDiv(fillStableQuote, FRACTION_SCALE, depValueStableQuote);
    }

    /// @notice The filled part of a user's deposit value: `value * fillRatio / 1e18`.
    /// @dev Rounds DOWN. Reverts `FractionAboveBase` if `fillRatio > FRACTION_SCALE`.
    /// @param userValueQuote The user's deposit value, quote units.
    /// @param fillRatio Epoch fill ratio.
    /// @return filledQuote Filled value, quote units.
    function userFilledValue(
        uint256 userValueQuote,
        uint256 fillRatio
    ) internal pure returns (uint256 filledQuote) {
        // Rounds down: a user is never filled for more than their pro-rata share.
        filledQuote = portion(userValueQuote, fillRatio);
    }

    /// @notice The refunded part of a user's per-token deposit: `amount * (1e18 - fillRatio) / 1e18`.
    /// @dev ACCOUNTING.md §8.2. Rounds DOWN, per token, in kind. `filled + refund <= amount`. Reverts
    ///      `FractionAboveBase` if `fillRatio > FRACTION_SCALE`.
    /// @param userAmount Raw token units the user deposited.
    /// @param fillRatio Epoch fill ratio.
    /// @return refund Raw token units refunded.
    function refundAmount(
        uint256 userAmount,
        uint256 fillRatio
    ) internal pure returns (uint256 refund) {
        if (fillRatio > FRACTION_SCALE) revert FractionAboveBase(fillRatio);
        // Rounds down: a refund never exceeds the unfilled share.
        refund = FullMath.mulDiv(userAmount, FRACTION_SCALE - fillRatio, FRACTION_SCALE);
    }

    /// @notice The fraction of the pool leaving as outflows: `O * 1e18 / A1'`, clamped to one.
    /// @dev ACCOUNTING.md §8.3. Rounds DOWN, so slightly less liquidity is removed than owed and the
    ///      remainder stays in the pool. Returns 0 for an empty pool and `FRACTION_SCALE` if `O >= A1'`.
    /// @param outflowQuote Total outflow value `O` (withdrawals plus vested escrow).
    /// @param poolQuote `A1' = A1 + coverBond`.
    /// @return f Outflow fraction, `1e18` = whole pool.
    function outflowFraction(
        uint256 outflowQuote,
        uint256 poolQuote
    ) internal pure returns (uint256 f) {
        if (poolQuote == 0) return 0;
        // Rounds down: never remove more than owed.
        f = FullMath.mulDiv(outflowQuote, FRACTION_SCALE, poolQuote);
        if (f > FRACTION_SCALE) f = FRACTION_SCALE;
    }

    /// @notice `amount * fraction / 1e18`, rounded DOWN: a fraction of liquidity, an idle bucket, or a value.
    /// @dev Reverts `FractionAboveBase` if `fraction > FRACTION_SCALE`.
    /// @param amount Any unit.
    /// @param fraction Fraction scaled by `FRACTION_SCALE`.
    /// @return The portion, same unit as `amount`.
    function portion(
        uint256 amount,
        uint256 fraction
    ) internal pure returns (uint256) {
        if (fraction > FRACTION_SCALE) revert FractionAboveBase(fraction);
        // Rounds down: leftover stays in the pool (ACCOUNTING.md §9.1).
        return FullMath.mulDiv(amount, fraction, FRACTION_SCALE);
    }

    /// @notice `amount * part / total`, rounded DOWN; zero if `total == 0`. Per-user shares of an epoch bucket.
    /// @dev ACCOUNTING.md §8.3: `out_i = epochOut_i * userShares / redeemShares_total`. Over all parts of a total
    ///      the results sum to `<= amount`.
    /// @param amount Epoch bucket amount.
    /// @param part A user's share count (or value).
    /// @param total The epoch total of the same unit.
    /// @return The user's pro-rata amount.
    function proRata(
        uint256 amount,
        uint256 part,
        uint256 total
    ) internal pure returns (uint256) {
        if (total == 0) return 0;
        // Rounds down: withdrawers are never overpaid; dust stays in the bucket.
        return FullMath.mulDiv(amount, part, total);
    }
}
