// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IHoldfastCurator} from "./interfaces/IHoldfastCurator.sol";
import {IHoldfastHook} from "./interfaces/IHoldfastHook.sol";
import {IHoldfastSettlement} from "./interfaces/IHoldfastSettlement.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {BpsMath} from "./libraries/BpsMath.sol";
import {EpochMath} from "./libraries/EpochMath.sol";
import {Grading} from "./libraries/Grading.sol";
import {PoolReader} from "./libraries/PoolReader.sol";
import {PositionValuation} from "./libraries/PositionValuation.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {Waterfall} from "./libraries/Waterfall.sol";
import {
    BenchSwapInput,
    BenchSwapPlan,
    GradeInput,
    LedgerState,
    FrozenPosition,
    GradeResult,
    PairAmounts,
    PeriodRecord,
    SettleInput,
    SwapSkipReason
} from "./types/HoldfastTypes.sol";

/// @title HoldfastSettlement
/// @notice Stateless settlement calculation engine (ADR-031, ADR-031a, ADR-035). It computes plans and records, but moves no assets.
/// @dev No storage, assets, or 6909 claims. Pure entry points accept explicit inputs; `*FromVault` entry points read the
///      calling vault's fixed storage slots and, where needed, PoolManager state. The vault applies the results and re-checks
///      the accounting identity. Storage slots are pinned by `HoldfastSettlement.t.sol`.
/// @dev What `gradeFromVault` reads from the calling vault.
interface IVaultGradeReads {
    function extsload(
        bytes32 startSlot,
        uint256 nSlots
    ) external view returns (bytes32[] memory values);
    function hook() external view returns (address);
    function curatorBook() external view returns (address);
    function poolId() external view returns (bytes32);
    function tickSpacing() external view returns (int24);
    function benchmarkHalfWidthTicks() external view returns (uint24);
    function poolManager() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

contract HoldfastSettlement is IHoldfastSettlement {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    /// @dev Vault storage slots (storage layout of `HoldfastVault`).
    uint256 private constant SLOT_PERIOD = 1;
    uint256 private constant SLOT_STRATEGY_IDLE = 5;
    uint256 private constant SLOT_BENCH_IDLE = 6;
    uint256 private constant SLOT_BOND = 12;
    uint256 private constant SLOT_LEDGER = 13;
    uint256 private constant SLOT_PARAMS = 18;
    uint256 private constant SLOT_FROZEN = 21;
    uint256 private constant SLOT_REFERENCE = 30;

    /// @inheritdoc IHoldfastSettlement
    function centredRange(
        uint160 sqrtPriceX96,
        int24 tickSpacing,
        uint24 halfWidthTicks
    ) external pure returns (int24 lower, int24 upper) {
        return RangeLib.centredRange(sqrtPriceX96, tickSpacing, halfWidthTicks);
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
    /// @dev Reads both live positions from the PoolManager and the idle buckets, the ranges and `minBondBps` from the calling
    ///      vault, and values them at `sqrtPriceX96` exactly as `values` does (ADR-035).
    function valuesFromVault(
        uint160 sqrtPriceX96
    ) external view returns (uint256 vaultQuote, uint256 benchQuote, uint256 requiredBond1) {
        IVaultGradeReads v = IVaultGradeReads(msg.sender);
        bytes32 ticks = v.extsload(bytes32(uint256(2)), 1)[0];
        bytes32[] memory idle = v.extsload(bytes32(SLOT_STRATEGY_IDLE), 2);
        // forge-lint: disable-start(unsafe-typecast)
        (FrozenPosition memory a, FrozenPosition memory b) = PoolReader.readFreeze(
            IPoolManager(v.poolManager()),
            PoolId.wrap(v.poolId()),
            msg.sender,
            PoolReader.PositionKey(
                int24(uint24(_f(ticks, 9, 3))), int24(uint24(_f(ticks, 12, 3))), bytes32(uint256(1))
            ),
            PoolReader.PositionKey(
                    int24(uint24(_f(ticks, 15, 3))), int24(uint24(_f(ticks, 18, 3))), bytes32(uint256(2))
                )
        );
        vaultQuote = PositionValuation.valueOf(a, _f(idle[0], 0, 16), _f(idle[0], 16, 16), sqrtPriceX96);
        benchQuote = PositionValuation.valueOf(b, _f(idle[1], 0, 16), _f(idle[1], 16, 16), sqrtPriceX96);
        requiredBond1 = BpsMath.mulBpsUp(vaultQuote + benchQuote, _f(v.extsload(bytes32(SLOT_PARAMS), 1)[0], 12, 2));
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @inheritdoc IHoldfastSettlement
    function planSettleFromVault(
        uint160 sqrtPriceX96
    ) external view returns (int24 benchLower, int24 benchUpper) {
        return _benchRange(IVaultGradeReads(msg.sender), sqrtPriceX96);
    }

    /// @inheritdoc IHoldfastSettlement
    function planSeedFromVault(
        uint160 sqrtPriceX96
    ) external view returns (int24 benchLower, int24 benchUpper, int24 vaultLower, int24 vaultUpper) {
        IVaultGradeReads v = IVaultGradeReads(msg.sender);
        (benchLower, benchUpper) = _benchRange(v, sqrtPriceX96);
        (vaultLower, vaultUpper) = RangeLib.centredRange(
            sqrtPriceX96, v.tickSpacing(), IHoldfastCurator(v.curatorBook()).keeperHalfWidthTicks()
        );
    }

    /// @dev The spot guard (T-07) and the benchmark range centred on `sqrtPriceX96`, with the vault's own spot, tick spacing,
    ///      benchmark half-width and deviation bound.
    function _benchRange(
        IVaultGradeReads v,
        uint160 sqrtPriceX96
    ) private view returns (int24, int24) {
        (uint160 spot,,,) = IPoolManager(v.poolManager()).getSlot0(PoolId.wrap(v.poolId()));
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 maxDeviation = uint16(_f(v.extsload(bytes32(SLOT_PARAMS), 1)[0], 25, 2));
        uint256 deviation = PriceMath.deviationBps(spot, sqrtPriceX96);
        if (deviation > maxDeviation) revert IHoldfastVault.SpotDeviationTooHigh(deviation);
        return RangeLib.centredRange(sqrtPriceX96, v.tickSpacing(), v.benchmarkHalfWidthTicks());
    }

    /// @inheritdoc IHoldfastSettlement
    function grade(
        GradeInput calldata input
    ) external pure returns (GradeResult memory) {
        return _grade(input);
    }

    /// @inheritdoc IHoldfastSettlement
    /// @dev Reads the inputs from the calling vault's storage word for word, so the vault does not marshal them (ADR-035). The
    ///      slots are the vault's (`forge inspect HoldfastVault storage-layout`), pinned by `HoldfastSettlement.t.sol`.
    function gradeFromVault(
        uint160 sqrtPriceX96
    ) external view returns (GradeResult memory) {
        IVaultGradeReads v = IVaultGradeReads(msg.sender);
        GradeInput memory i;
        i.sqrtPriceX96 = sqrtPriceX96;

        bytes32[] memory w = v.extsload(bytes32(SLOT_FROZEN), 8);
        i.frozen.vault = _position(w[0], w[1]);
        i.frozen.bench = _position(w[2], w[3]);
        // forge-lint: disable-start(unsafe-typecast)
        i.frozen.strategyIdle0 = uint128(_f(w[4], 0, 16));
        i.frozen.strategyIdle1 = uint128(_f(w[4], 16, 16));
        i.frozen.benchIdle0 = uint128(_f(w[5], 0, 16));
        i.frozen.benchIdle1 = uint128(_f(w[5], 16, 16));
        i.frozen.frozenPrice = uint160(_f(w[6], 0, 20));
        i.frozen.frozenAt = uint64(_f(w[6], 20, 8));
        i.frozen.periodIndex = uint64(_f(w[7], 0, 8));

        w = v.extsload(bytes32(SLOT_LEDGER), 5);
        i.ledger = LedgerState(uint256(w[0]), uint256(w[1]), uint256(w[2]), uint256(w[3]), uint256(w[4]));
        w = v.extsload(bytes32(SLOT_PARAMS), 1);
        i.performanceFeeBps = uint16(_f(w[0], 4, 2));
        i.bondCoverCapBps = uint16(_f(w[0], 15, 2));
        i.bond1 = uint256(v.extsload(bytes32(SLOT_BOND), 1)[0]);
        w = v.extsload(bytes32(SLOT_PERIOD), 3);
        i.periodIndex = uint64(_f(w[0], 21, 8));
        i.periodStart = uint64(_f(w[1], 21, 8));
        uint64 inRangeAtOpen = uint64(_f(w[2], 0, 8));
        i.settledAt = uint64(block.timestamp);
        // forge-lint: disable-next-line(unused-return)
        (,, uint64 cumulativeInRange) = IHoldfastHook(v.hook()).rangeStats();
        i.inRangeSeconds = cumulativeInRange - inRangeAtOpen;
        // forge-lint: disable-end(unsafe-typecast)
        (i.liable, i.feeEligible) = IHoldfastCurator(v.curatorBook()).gradeFlags();
        return _grade(i);
    }

    function _f(
        bytes32 word,
        uint256 offset,
        uint256 size
    ) private pure returns (uint256) {
        return (uint256(word) >> (offset * 8)) & ((uint256(1) << (size * 8)) - 1);
    }

    function _position(
        bytes32 w0,
        bytes32 w1
    ) private pure returns (FrozenPosition memory p) {
        // forge-lint: disable-start(unsafe-typecast)
        p.lower = int24(uint24(_f(w0, 0, 3)));
        p.upper = int24(uint24(_f(w0, 3, 3)));
        p.liquidity = uint128(_f(w0, 6, 16));
        p.fees0 = uint128(_f(w1, 0, 16));
        p.fees1 = uint128(_f(w1, 16, 16));
        // forge-lint: disable-end(unsafe-typecast)
    }

    function _grade(
        GradeInput memory input
    ) private pure returns (GradeResult memory r) {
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
    ) external pure returns (BenchSwapPlan memory) {
        return _planBenchmarkSwap(input);
    }

    function _planBenchmarkSwap(
        BenchSwapInput memory input
    ) private pure returns (BenchSwapPlan memory plan) {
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
    /// @dev Reads the benchmark idle balance, the swap parameters and the reference pool from the calling vault, and the
    ///      reference pool's spot from the PoolManager, then plans exactly as `planBenchmarkSwap` (ADR-035).
    function planBenchmarkSwapFromVault(
        uint160 sqrtPriceX96,
        int24 lower,
        int24 upper,
        bool strategyIdle
    ) external view returns (BenchSwapPlan memory) {
        IVaultGradeReads v = IVaultGradeReads(msg.sender);
        bytes32 ref = v.extsload(bytes32(SLOT_REFERENCE), 1)[0];
        bytes32 params = v.extsload(bytes32(SLOT_PARAMS), 1)[0];
        bytes32 idle = v.extsload(bytes32(strategyIdle ? SLOT_STRATEGY_IDLE : SLOT_BENCH_IDLE), 1)[0];
        // forge-lint: disable-start(unsafe-typecast)
        int24 spacing = int24(uint24(_f(ref, 23, 3)));
        uint24 refFee = uint24(_f(ref, 20, 3));
        uint160 refSpot;
        if (spacing != 0) {
            IPoolManager pm = IPoolManager(v.poolManager());
            (refSpot,,,) = pm.getSlot0(
                PoolKey({
                    currency0: Currency.wrap(v.token0()),
                    currency1: Currency.wrap(v.token1()),
                    fee: refFee,
                    tickSpacing: spacing,
                    hooks: IHooks(address(uint160(_f(ref, 0, 20))))
                }).toId()
            );
        }
        return _planBenchmarkSwap(
            BenchSwapInput({
                sqrtPriceX96: sqrtPriceX96,
                lower: lower,
                upper: upper,
                idle0: _f(idle, 0, 16),
                idle1: _f(idle, 16, 16),
                // forge-lint: disable-next-line(uninitialized-local)
                refSpotSqrtPriceX96: refSpot,
                refFee: refFee,
                maxOracleDeviationBps: uint16(_f(params, 25, 2)),
                maxSwapSlippageBps: uint16(_f(params, 29, 2))
            })
        );
        // forge-lint: disable-end(unsafe-typecast)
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
    /// @dev `planOutflow` with both idle balances read from the calling vault (ADR-035).
    function planOutflowFromVault(
        uint256 fractionE18,
        uint128 vaultLiquidity,
        uint128 benchLiquidity
    )
        external
        view
        returns (
            uint128 removeVault,
            uint128 removeBench,
            PairAmounts memory takeStrategy,
            PairAmounts memory takeBench
        )
    {
        bytes32[] memory idle = IVaultGradeReads(msg.sender).extsload(bytes32(SLOT_STRATEGY_IDLE), 2);
        // forge-lint: disable-start(unsafe-typecast)
        return _planOutflow(
            fractionE18,
            vaultLiquidity,
            benchLiquidity,
            PairAmounts(uint128(_f(idle[0], 0, 16)), uint128(_f(idle[0], 16, 16))),
            PairAmounts(uint128(_f(idle[1], 0, 16)), uint128(_f(idle[1], 16, 16)))
        );
        // forge-lint: disable-end(unsafe-typecast)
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
        return _planOutflow(fractionE18, vaultLiquidity, benchLiquidity, strategyIdle, benchIdle);
    }

    function _planOutflow(
        uint256 fractionE18,
        uint128 vaultLiquidity,
        uint128 benchLiquidity,
        PairAmounts memory strategyIdle,
        PairAmounts memory benchIdle
    )
        private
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
