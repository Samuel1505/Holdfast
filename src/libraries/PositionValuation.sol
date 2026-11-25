// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {FrozenPosition} from "../types/HoldfastTypes.sol";
import {PriceMath} from "./PriceMath.sol";

/// @title PositionValuation
/// @notice Principal amounts of a concentrated position at a price, uncollected fees from fee growth, and the
///         quote value of a frozen position plus idle balances.
/// @dev ACCOUNTING.md §3.1, §3.2, §3.4. Valuation uses the oracle price, never spot (ADR-004). The state-reading
///      helper uses `StateLibrary` (`extsload`), which is read-only and safe inside another account's unlock.
library PositionValuation {
    using StateLibrary for IPoolManager;

    /// @notice Principal token amounts of `liquidity` over `[lower, upper)` at `sqrtPriceX96`.
    /// @dev Rounds DOWN (ACCOUNTING.md §9.1): valuation never overstates. Built on v4-core's `SqrtPriceMath`
    ///      with `roundUp = false` (v4-periphery's `LiquidityAmounts` has no amounts-for-liquidity function).
    ///      Below the range the position is all token0, above it all token1, inside it both.
    /// @param sqrtPriceX96 Price to value at.
    /// @param lower Lower tick (inclusive).
    /// @param upper Upper tick (exclusive).
    /// @param liquidity v4 liquidity units.
    /// @return amount0 Raw token0 units.
    /// @return amount1 Raw token1 units.
    function amountsAt(
        uint160 sqrtPriceX96,
        int24 lower,
        int24 upper,
        uint128 liquidity
    ) internal pure returns (uint256 amount0, uint256 amount1) {
        // Every SqrtPriceMath call below passes roundUp = false: amounts round DOWN.
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        if (sqrtPriceX96 <= sqrtLower) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtLower, sqrtUpper, liquidity, false);
        } else if (sqrtPriceX96 < sqrtUpper) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtUpper, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtPriceX96, liquidity, false);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtUpper, liquidity, false);
        }
    }

    /// @notice Fees owed to a position: `(feeGrowthInside - feeGrowthInsideLast) * liquidity / 2^128`.
    /// @dev Rounds DOWN, matching v4's own fee accounting. The subtraction is `unchecked` on purpose: fee growth
    ///      is a wrapping counter, and the wrapped difference is the correct delta (proof: both values are
    ///      residues mod 2^256 of a monotonically increasing true counter, and the true delta is < 2^256).
    /// @param feeGrowthInsideX128 Current fee growth inside the range, Q128 per unit liquidity.
    /// @param feeGrowthInsideLastX128 Position's last recorded fee growth inside, Q128.
    /// @param liquidity v4 liquidity units.
    /// @return fees Raw token units, rounded down.
    function uncollectedFee(
        uint256 feeGrowthInsideX128,
        uint256 feeGrowthInsideLastX128,
        uint128 liquidity
    ) internal pure returns (uint256 fees) {
        uint256 delta;
        unchecked {
            delta = feeGrowthInsideX128 - feeGrowthInsideLastX128;
        }
        // Rounds down: uncollected fees are never overstated. `liquidity < 2^128`, so the result fits 256 bits.
        fees = FullMath.mulDiv(delta, liquidity, FixedPoint128.Q128);
    }

    /// @notice Reads a position's liquidity and uncollected fees from the PoolManager, read-only.
    /// @dev ACCOUNTING.md §3.2. An empty position short-circuits to zero fees without reading fee growth.
    ///      Fees are cast to `uint128` (reverts on overflow, which v4 itself cannot reach).
    /// @param poolManager The v4 PoolManager.
    /// @param poolId The curated pool.
    /// @param owner Position owner (the vault).
    /// @param lower Lower tick (inclusive).
    /// @param upper Upper tick (exclusive).
    /// @param salt Position salt (`VAULT_SALT` or `BENCHMARK_SALT`).
    /// @return position The frozen position: ticks, liquidity, and uncollected fees.
    function freezePosition(
        IPoolManager poolManager,
        PoolId poolId,
        address owner,
        int24 lower,
        int24 upper,
        bytes32 salt
    ) internal view returns (FrozenPosition memory position) {
        position.lower = lower;
        position.upper = upper;
        (uint128 liquidity, uint256 last0, uint256 last1) =
            poolManager.getPositionInfo(poolId, owner, lower, upper, salt);
        position.liquidity = liquidity;
        if (liquidity == 0) return position;

        (uint256 growth0, uint256 growth1) = poolManager.getFeeGrowthInside(poolId, lower, upper);
        position.fees0 = SafeCast.toUint128(uncollectedFee(growth0, last0, liquidity));
        position.fees1 = SafeCast.toUint128(uncollectedFee(growth1, last1, liquidity));
    }

    /// @notice Quote value of a frozen position plus idle balances, at `sqrtPriceX96`.
    /// @dev ACCOUNTING.md §3.4: `value(principal + fees + idle, P)`. Rounds DOWN (via `PriceMath.valueInQuote`).
    /// @param position The frozen position.
    /// @param idle0 Idle raw token0 units attributed to this position's bucket.
    /// @param idle1 Idle raw token1 units attributed to this position's bucket.
    /// @param sqrtPriceX96 Oracle price.
    /// @return valueQuote Value in raw token1 units.
    function valueOf(
        FrozenPosition memory position,
        uint256 idle0,
        uint256 idle1,
        uint160 sqrtPriceX96
    ) internal pure returns (uint256 valueQuote) {
        (uint256 amount0, uint256 amount1) = amountsAt(sqrtPriceX96, position.lower, position.upper, position.liquidity);
        valueQuote =
            PriceMath.valueInQuote(amount0 + position.fees0 + idle0, amount1 + position.fees1 + idle1, sqrtPriceX96);
    }
}
