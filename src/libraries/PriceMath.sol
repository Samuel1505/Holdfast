// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "v4-core/src/libraries/FixedPoint96.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BpsMath} from "./BpsMath.sol";

/// @title PriceMath
/// @notice `sqrtPriceX96` arithmetic: valuation of an inventory in quote units, oracle-bounded swap limits,
///         and the spot/oracle deviation check.
/// @dev ACCOUNTING.md §2 and §7. Prices are `sqrtPriceX96 = sqrt(token1_raw / token0_raw) * 2^96`; "quote"
///      is raw token1 units (ADR-013). Valuation always uses the oracle price, never spot (ADR-004).
library PriceMath {
    /// @notice A `sqrtPriceX96` of zero was supplied where a positive price is required.
    error ZeroSqrtPrice();

    /// @notice A reference-pool fee of 100% or more leaves nothing to swap into.
    /// @param refFee The offending fee in hundredths of a bip.
    error InvalidRefFee(uint24 refFee);

    /// @notice Price of token0 in token1 as a Q96 fixed-point number: `sqrtPriceX96^2 / 2^96`.
    /// @dev Rounds DOWN. Floors to 0 near `MIN_SQRT_PRICE`; do not divide by it.
    /// @param sqrtPriceX96 Price as sqrtPriceX96.
    /// @return Token1 raw units per token0 raw unit, Q96.
    function priceX96(
        uint160 sqrtPriceX96
    ) internal pure returns (uint256) {
        // Rounds down: never overstates the price.
        return FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, FixedPoint96.Q96);
    }

    /// @notice Value of an inventory `(amount0, amount1)` at `sqrtPriceX96`, in quote units.
    /// @dev ACCOUNTING.md §2.1: `mulDiv(mulDiv(a0, sqrtP, 2^96), sqrtP, 2^96) + a1`. Rounds DOWN at both
    ///      stages so `V`, `B`, `A` never overstate what exists. Reverts on 256-bit overflow.
    /// @param amount0 Raw token0 units.
    /// @param amount1 Raw token1 units.
    /// @param sqrtPriceX96 Price (oracle price for valuation).
    /// @return valueQuote Value in raw token1 units.
    function valueInQuote(
        uint256 amount0,
        uint256 amount1,
        uint160 sqrtPriceX96
    ) internal pure returns (uint256 valueQuote) {
        // Rounds down (twice): value of existing assets is never overstated (ACCOUNTING.md §9.1).
        uint256 value0 =
            FullMath.mulDiv(FullMath.mulDiv(amount0, sqrtPriceX96, FixedPoint96.Q96), sqrtPriceX96, FixedPoint96.Q96);
        valueQuote = value0 + amount1;
    }

    /// @notice Value of a swap's input in quote units, for the `maxSwapBps` cap.
    /// @dev ACCOUNTING.md §7. Rounds UP so the size check is conservative. A token1 input is worth itself.
    /// @param amountIn Raw units of the input token.
    /// @param zeroForOne True if the input is token0.
    /// @param sqrtPriceX96 Oracle price.
    /// @return valueQuote Quote units, rounded up.
    function swapValue(
        uint256 amountIn,
        bool zeroForOne,
        uint160 sqrtPriceX96
    ) internal pure returns (uint256 valueQuote) {
        if (!zeroForOne) return amountIn;
        // Rounds up (twice): the swap's size is never understated against the cap.
        valueQuote = FullMath.mulDivRoundingUp(
            FullMath.mulDivRoundingUp(amountIn, sqrtPriceX96, FixedPoint96.Q96), sqrtPriceX96, FixedPoint96.Q96
        );
    }

    /// @notice Oracle quote for `amountIn`: how much of the other token it is worth at `sqrtPriceX96`.
    /// @dev ACCOUNTING.md §7: `zeroForOne ? value(amountIn, 0) : amountIn * 2^192 / sqrtP^2`. Rounds DOWN.
    ///      Reverts `ZeroSqrtPrice` for a zero price in the token1-input direction.
    /// @param amountIn Raw units of the input token.
    /// @param zeroForOne True if the input is token0.
    /// @param sqrtPriceX96 Oracle price.
    /// @return amountOut Raw units of the output token, rounded down.
    function oracleQuote(
        uint256 amountIn,
        bool zeroForOne,
        uint160 sqrtPriceX96
    ) internal pure returns (uint256 amountOut) {
        if (zeroForOne) return valueInQuote(amountIn, 0, sqrtPriceX96);
        if (sqrtPriceX96 == 0) revert ZeroSqrtPrice();
        // Rounds down (twice): the quoted output is never overstated.
        amountOut =
            FullMath.mulDiv(FullMath.mulDiv(amountIn, FixedPoint96.Q96, sqrtPriceX96), FixedPoint96.Q96, sqrtPriceX96);
    }

    /// @notice Minimum acceptable swap output: the oracle quote less `slippageBps`.
    /// @dev ACCOUNTING.md §7. Rounds UP so the bound is conservative (a swap must deliver at least this).
    ///      Reverts `BpsMath.BpsAboveBase` if `slippageBps > 10_000`.
    /// @param amountIn Raw units of the input token.
    /// @param zeroForOne True if the input is token0.
    /// @param sqrtPriceX96 Oracle price.
    /// @param slippageBps Allowed slippage in basis points.
    /// @return amountOutMin Raw units of the output token.
    function oracleMinOut(
        uint256 amountIn,
        bool zeroForOne,
        uint160 sqrtPriceX96,
        uint256 slippageBps
    ) internal pure returns (uint256 amountOutMin) {
        uint256 quote = oracleQuote(amountIn, zeroForOne, sqrtPriceX96);
        // Rounds up: the output requirement is never understated.
        amountOutMin = FullMath.mulDivRoundingUp(quote, BpsMath.complementBps(slippageBps), BpsMath.BPS);
    }

    /// @notice The reference-pool price limit that keeps a swap's output at or above the oracle-bounded minimum.
    /// @dev ACCOUNTING.md §3.3, §7; ADR-032. Let `R = (BPS - slippageBps) / BPS / ((1e6 - refFee) / 1e6)` (rounded UP).
    ///      Every unit executes at a marginal price no worse than the limit, after the pool's fee, so the average
    ///      output per input is at least `limitPrice * (1 - fee)`; requiring that to be `>= oraclePrice * (1 - slip)`
    ///      needs `sqrtLimit >= sqrtP * sqrt(R)` when selling token0 and `sqrtLimit <= sqrtP / sqrt(R)` when selling
    ///      token1. `sqrt(R) <= (1 + R) / 2` (AM-GM), so `sqrtP * (1 + R) / 2` (rounded up) is never less restrictive than
    ///      the exact limit for token0 sales, and `sqrtP * 2 / (1 + R)` (rounded down) never less restrictive for token1
    ///      sales. The result is clamped inside `(MIN_SQRT_PRICE, MAX_SQRT_PRICE)`. A limit on the wrong side of the
    ///      pool's price is not an error here; the caller compares and skips.
    ///      Reverts `BpsMath.BpsAboveBase` if `slippageBps > BPS` and `InvalidRefFee` if `refFee >= 1e6`.
    /// @param sqrtP The oracle price.
    /// @param zeroForOne True if token0 is sold.
    /// @param refFee The reference pool's LP fee in hundredths of a bip.
    /// @param slippageBps Allowed slippage versus the oracle quote, in bps.
    /// @return limit `sqrtPriceLimitX96` to pass to the swap.
    function swapPriceLimit(
        uint160 sqrtP,
        bool zeroForOne,
        uint24 refFee,
        uint256 slippageBps
    ) internal pure returns (uint160 limit) {
        if (refFee >= 1_000_000) revert InvalidRefFee(refFee);
        // Rounds up: R is never understated, which only makes the limit stricter.
        uint256 ratio = FullMath.mulDivRoundingUp(
            BpsMath.complementBps(slippageBps) * 1_000_000, 1e18, BpsMath.BPS * (1_000_000 - uint256(refFee))
        );
        if (zeroForOne) {
            // Rounds up: a higher limit for a token0 sale is stricter.
            uint256 l = FullMath.mulDivRoundingUp(sqrtP, 1e18 + ratio, 2e18);
            // Both bounds are strict inside the pool, and the limit may not be at or above the price it starts from.
            if (l <= TickMath.MIN_SQRT_PRICE) l = uint256(TickMath.MIN_SQRT_PRICE) + 1;
            if (l >= TickMath.MAX_SQRT_PRICE) l = uint256(TickMath.MAX_SQRT_PRICE) - 1;
            // forge-lint: disable-next-line(unsafe-typecast)
            return uint160(l);
        }
        // Rounds down: a lower limit for a token1 sale is stricter.
        uint256 m = FullMath.mulDiv(sqrtP, 2e18, 1e18 + ratio);
        if (m <= TickMath.MIN_SQRT_PRICE) m = uint256(TickMath.MIN_SQRT_PRICE) + 1;
        if (m >= TickMath.MAX_SQRT_PRICE) m = uint256(TickMath.MAX_SQRT_PRICE) - 1;
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(m);
    }

    /// @notice Whether an oracle reading may be used: non-zero, not from the future, and at most `maxAge` old.
    /// @dev ADR-018: the vault, not the oracle, owns staleness. A reading exactly `maxAge` old is fresh.
    /// @param sqrtPriceX96 The reported price.
    /// @param updatedAt Unix timestamp (seconds) the oracle reports for it.
    /// @param nowTimestamp Current unix time in seconds.
    /// @param maxAge Maximum accepted age in seconds.
    /// @return True if the reading is usable.
    function isFresh(
        uint160 sqrtPriceX96,
        uint64 updatedAt,
        uint64 nowTimestamp,
        uint32 maxAge
    ) internal pure returns (bool) {
        // forge-lint: disable-next-line(block-timestamp)
        return sqrtPriceX96 != 0 && updatedAt <= nowTimestamp && uint256(nowTimestamp) - updatedAt <= maxAge;
    }

    /// @notice Deviation of spot from the oracle, in basis points of the oracle price.
    /// @dev ACCOUNTING.md §2.3, evaluated on the square roots so it stays exact where `priceX96` floors to 0:
    ///      `(hi - lo)(hi + lo) * BPS / oracleSqrt^2`, rounded UP at each division (conservative). If spot is at
    ///      least `2^64` times the oracle's root the result saturates at `type(uint256).max`; any bound rejects
    ///      it. Spot far below the oracle yields at most `BPS`. Reverts `ZeroSqrtPrice` for a zero input.
    /// @param sqrtSpotX96 Spot price of the curated pool.
    /// @param sqrtOracleX96 Oracle price.
    /// @return deviation Basis points, rounded up.
    function deviationBps(
        uint160 sqrtSpotX96,
        uint160 sqrtOracleX96
    ) internal pure returns (uint256 deviation) {
        if (sqrtSpotX96 == 0 || sqrtOracleX96 == 0) revert ZeroSqrtPrice();
        if (sqrtSpotX96 == sqrtOracleX96) return 0;

        (uint256 hi, uint256 lo) = sqrtSpotX96 > sqrtOracleX96
            ? (uint256(sqrtSpotX96), uint256(sqrtOracleX96))
            : (uint256(sqrtOracleX96), uint256(sqrtSpotX96));
        // Spot above oracle by a root ratio of 2^64 or more means a price ratio of 2^128 or more: saturate so
        // the multiplication below stays inside 256 bits. Spot below oracle cannot overflow (result < 1).
        if (sqrtSpotX96 > sqrtOracleX96 && (hi >> 64) >= lo) return type(uint256).max;

        // Rounds up: (spot^2 - oracle^2) / oracle, in sqrt units.
        uint256 scaled = FullMath.mulDivRoundingUp(hi - lo, hi + lo, sqrtOracleX96);
        // Rounds up: divide by the oracle root again and express in bps.
        deviation = FullMath.mulDivRoundingUp(scaled, BpsMath.BPS, sqrtOracleX96);
    }
}
