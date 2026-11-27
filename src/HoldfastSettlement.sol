// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IHoldfastSettlement} from "./interfaces/IHoldfastSettlement.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {BpsMath} from "./libraries/BpsMath.sol";
import {EpochMath} from "./libraries/EpochMath.sol";
import {Grading} from "./libraries/Grading.sol";
import {PositionValuation} from "./libraries/PositionValuation.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {Waterfall} from "./libraries/Waterfall.sol";
import {
    BenchSwapInput,
    BenchSwapPlan,
    GradeInput,
    FrozenPosition,
    GradeResult,
    PairAmounts,
    PeriodRecord,
    SeedInput,
    SeedPlan,
    SettleInput,
    SwapSkipReason
} from "./types/HoldfastTypes.sol";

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
    function grade(
        GradeInput calldata input
    ) external pure returns (GradeResult memory r) {
        uint160 price = input.sqrtPriceX96;
        PeriodRecord memory rec = r.record;
        rec.periodIndex = input.periodIndex;
        rec.periodStart = input.periodStart;
        rec.settledAt = input.settledAt;
        rec.curatorLiable = input.liable;
        rec.sqrtPriceX96 = price;
        rec.inRangeSeconds = input.inRangeSeconds;
        rec.rebalanceCount = input.rebalanceCount;
        rec.v0Quote = input.ledger.v0Quote;
        rec.b0Quote = input.ledger.b0Quote;
        rec.v1Quote = PositionValuation.valueOf(
            input.frozen.vault, input.frozen.strategyIdle0, input.frozen.strategyIdle1, price
        );
        rec.b1Quote =
            PositionValuation.valueOf(input.frozen.bench, input.frozen.benchIdle0, input.frozen.benchIdle1, price);
        r.a1Quote = rec.v1Quote + rec.b1Quote;

        rec.gradeQuote = Grading.grade(rec.v0Quote, rec.v1Quote, rec.b0Quote, rec.b1Quote);
        uint256 fee = Grading.performanceFee(rec.gradeQuote, input.liable && input.feeEligible, input.performanceFeeBps);
        (rec.coverEscrowQuote, rec.coverBondQuote,) = Grading.skillCover(
            rec.gradeQuote, input.ledger.escrowQuote, input.bond1, input.liable, input.bondCoverCapBps
        );

        // ACCOUNTING.md §6.1: whatever the loss did not claw vests now.
        r.vestQuote = input.ledger.escrowQuote - rec.coverEscrowQuote;
        uint256 pool = r.a1Quote + rec.coverBondQuote; // A1' = A1 + coverBond
        // The new escrow can never exceed what is left once the vesting escrow has been paid out, so the settlement
        // identity stays satisfiable after any crash (the fee is capped, never the vest: E_prev is already a claim).
        uint256 afterVest = pool > r.vestQuote ? pool - r.vestQuote : 0;
        rec.feeQuote = fee < afterVest ? fee : afterVest;
        uint256 claimsOnPool = rec.feeQuote + r.vestQuote;
        r.d1Quote = pool > claimsOnPool ? pool - claimsOnPool : 0;
        r.outflowFractionE18 = EpochMath.outflowFraction(r.vestQuote, pool);
    }

    /// @inheritdoc IHoldfastSettlement
    function planBenchmarkSwap(
        BenchSwapInput calldata input
    ) external pure returns (BenchSwapPlan memory plan) {
        if (input.refSpotSqrtPriceX96 == 0) return _skip(SwapSkipReason.NoReferencePool);
        if (input.refFee >= 1_000_000) return _skip(SwapSkipReason.NothingToSwap);
        if (PriceMath.deviationBps(input.refSpotSqrtPriceX96, input.sqrtPriceX96) > input.maxOracleDeviationBps) {
            return _skip(SwapSkipReason.ReferenceDeviation);
        }

        (plan.zeroForOne, plan.amountIn) =
            RangeLib.balancingSwap(input.sqrtPriceX96, input.lower, input.upper, input.idle0, input.idle1);
        if (plan.amountIn == 0) return _skip(SwapSkipReason.NothingToSwap);

        plan.sqrtPriceLimitX96 =
            PriceMath.swapPriceLimit(input.sqrtPriceX96, plan.zeroForOne, input.refFee, input.maxSwapSlippageBps);
        // A token0 sale pushes the price down, so the pool must sit above the limit; a token1 sale the reverse.
        bool limitPassed = plan.zeroForOne
            ? input.refSpotSqrtPriceX96 <= plan.sqrtPriceLimitX96
            : input.refSpotSqrtPriceX96 >= plan.sqrtPriceLimitX96;
        if (limitPassed) return _skip(SwapSkipReason.PriceLimitReached);
        plan.skip = SwapSkipReason.None;
    }

    /// @inheritdoc IHoldfastSettlement
    function reconcile(
        uint256 aLiveQuote,
        uint256 stableQuote,
        uint256 escrowQuote
    ) external pure returns (uint256 stableAfterQuote, uint256 activeQuote, uint256 shortfallQuote) {
        return Waterfall.reconcile(aLiveQuote, stableQuote, escrowQuote);
    }

    /// @inheritdoc IHoldfastSettlement
    function liquidityFor(
        uint160 spot,
        int24 lower,
        int24 upper,
        uint256 amount0,
        uint256 amount1
    ) external pure returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), amount0, amount1
        );
    }

    /// @inheritdoc IHoldfastSettlement
    function values(
        FrozenPosition calldata a,
        PairAmounts calldata aIdle,
        FrozenPosition calldata b,
        PairAmounts calldata bIdle,
        uint160 price,
        uint256 minBondBps
    ) external pure returns (uint256 aQuote, uint256 bQuote, uint256 requiredBond1) {
        aQuote = PositionValuation.valueOf(a, aIdle.amount0, aIdle.amount1, price);
        bQuote = PositionValuation.valueOf(b, bIdle.amount0, bIdle.amount1, price);
        requiredBond1 = BpsMath.mulBpsUp(aQuote + bQuote, minBondBps);
    }

    /// @inheritdoc IHoldfastSettlement
    function planOutflow(
        uint256 fractionE18,
        uint128 vaultLiquidity,
        uint128 benchLiquidity,
        PairAmounts calldata strategyIdle,
        PairAmounts calldata benchIdle
    )
        external
        pure
        returns (
            uint128 removeVault,
            uint128 removeBench,
            PairAmounts memory takeStrategy,
            PairAmounts memory takeBench
        )
    {
        // Each portion is at most its amount (the fraction is at most one), so every narrowing below is exact.
        // forge-lint: disable-start(unsafe-typecast)
        removeVault = uint128(EpochMath.portion(vaultLiquidity, fractionE18));
        removeBench = uint128(EpochMath.portion(benchLiquidity, fractionE18));
        takeStrategy = PairAmounts(
            uint128(EpochMath.portion(strategyIdle.amount0, fractionE18)),
            uint128(EpochMath.portion(strategyIdle.amount1, fractionE18))
        );
        takeBench = PairAmounts(
            uint128(EpochMath.portion(benchIdle.amount0, fractionE18)),
            uint128(EpochMath.portion(benchIdle.amount1, fractionE18))
        );
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @dev A plan that makes no swap, and says why.
    function _skip(
        SwapSkipReason reason
    ) private pure returns (BenchSwapPlan memory plan) {
        plan.skip = reason;
    }
}
