// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IHoldfastSettlement} from "./interfaces/IHoldfastSettlement.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {BpsMath} from "./libraries/BpsMath.sol";
import {PositionValuation} from "./libraries/PositionValuation.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {PeriodRecord, RecordInput, SeedInput, SeedPlan, SettleInput} from "./types/HoldfastTypes.sol";

/// @title HoldfastSettlement
/// @notice Stateless computation engine for settlement (ADR-031, ADR-031a). It computes numbers and nothing else.
/// @dev No storage, no assets, no 6909 claims, no privileged caller, no external call. The vault passes values in,
///      applies what comes back, and re-checks the accounting identity itself. Tested like the libraries it wraps.
contract HoldfastSettlement is IHoldfastSettlement {
    /// @inheritdoc IHoldfastSettlement
    function planSeed(
        SeedInput calldata input
    ) external pure returns (SeedPlan memory plan) {
        uint256 deviation = PriceMath.deviationBps(input.spotSqrtPriceX96, input.oracleSqrtPriceX96);
        if (deviation > input.maxOracleDeviationBps) revert IHoldfastVault.SpotDeviationTooHigh(deviation);

        uint256 required = 100 * input.minRequestQuote;
        uint256 value = PriceMath.valueInQuote(input.amount0, input.amount1, input.oracleSqrtPriceX96);
        if (value < required) revert IHoldfastVault.SeedTooSmall(value, required);

        plan.amount0 = input.amount0;
        plan.amount1 = input.amount1;

        // Rounds down: the benchmark never receives more than `benchmarkBps` of a contribution.
        plan.benchAmount0 = BpsMath.mulBpsDown(input.amount0, input.benchmarkBps);
        plan.benchAmount1 = BpsMath.mulBpsDown(input.amount1, input.benchmarkBps);
        plan.strategyAmount0 = input.amount0 - plan.benchAmount0;
        plan.strategyAmount1 = input.amount1 - plan.benchAmount1;

        (plan.benchLower, plan.benchUpper) =
            RangeLib.centredRange(input.oracleSqrtPriceX96, input.tickSpacing, input.benchmarkHalfWidthTicks);
        (plan.vaultLower, plan.vaultUpper) =
            RangeLib.centredRange(input.oracleSqrtPriceX96, input.tickSpacing, input.keeperHalfWidthTicks);

        plan.benchLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            input.spotSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(plan.benchLower),
            TickMath.getSqrtPriceAtTick(plan.benchUpper),
            plan.benchAmount0,
            plan.benchAmount1
        );
        if (plan.benchLiquidity < input.minBenchmarkLiquidity) {
            revert IHoldfastVault.SeedTooSmall(plan.benchLiquidity, input.minBenchmarkLiquidity);
        }
        plan.vaultLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            input.spotSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(plan.vaultLower),
            TickMath.getSqrtPriceAtTick(plan.vaultUpper),
            plan.strategyAmount0,
            plan.strategyAmount1
        );
        // A zero `vaultLiquidity` needs a strategy range over 99x wider than the benchmark's at an extreme price. It
        // is not checked here: adding zero liquidity to a new position makes the PoolManager revert
        // `CannotUpdateEmptyPosition`, so the seed fails atomically either way.
    }

    /// @inheritdoc IHoldfastSettlement
    function planSettle(
        SettleInput calldata input
    ) external pure returns (int24 benchLower, int24 benchUpper) {
        // Every liquidity add of the settlement happens at spot, so spot must be near the settlement price (T-07).
        uint256 deviation = PriceMath.deviationBps(input.spotSqrtPriceX96, input.sqrtPriceX96);
        if (deviation > input.maxOracleDeviationBps) revert IHoldfastVault.SpotDeviationTooHigh(deviation);
        (benchLower, benchUpper) =
            RangeLib.centredRange(input.sqrtPriceX96, input.tickSpacing, input.benchmarkHalfWidthTicks);
    }

    /// @inheritdoc IHoldfastSettlement
    function buildRecord(
        RecordInput calldata input
    ) external pure returns (PeriodRecord memory record) {
        record = PeriodRecord({
            periodIndex: input.periodIndex,
            periodStart: input.periodStart,
            settledAt: input.settledAt,
            curatorLiable: input.curatorLiable,
            degraded: input.degraded,
            sqrtPriceX96: input.sqrtPriceX96,
            v0Quote: input.ledger.v0Quote,
            v1Quote: PositionValuation.valueOf(
                input.frozen.vault, input.frozen.strategyIdle0, input.frozen.strategyIdle1, input.sqrtPriceX96
            ),
            b0Quote: input.ledger.b0Quote,
            b1Quote: PositionValuation.valueOf(
                input.frozen.bench, input.frozen.benchIdle0, input.frozen.benchIdle1, input.sqrtPriceX96
            ),
            gradeQuote: 0,
            feeQuote: 0,
            coverEscrowQuote: 0,
            coverBondQuote: 0,
            stableQuote: input.ledger.stableQuote,
            activeQuote: input.ledger.activeQuote,
            escrowQuote: input.ledger.escrowQuote,
            inRangeSeconds: input.inRangeSeconds,
            rebalanceCount: input.rebalanceCount
        });
    }
}
