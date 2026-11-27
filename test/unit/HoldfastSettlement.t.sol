// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {HoldfastSettlement} from "src/HoldfastSettlement.sol";
import {BpsMath} from "src/libraries/BpsMath.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {Waterfall} from "src/libraries/Waterfall.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {EpochMath} from "src/libraries/EpochMath.sol";
import {
    BenchSwapInput,
    BenchSwapPlan,
    FrozenPosition,
    FrozenQuantities,
    GradeInput,
    GradeResult,
    LedgerState,
    PairAmounts,
    SeedInput,
    SeedPlan,
    SettleInput,
    SwapSkipReason
} from "src/types/HoldfastTypes.sol";

/// @notice `HoldfastSettlement`, the stateless engine (ADR-031a), against ACCOUNTING.md §11 Examples 1-3 with the
///         document's own numbers, and against its guards. Values are scaled by 1e6 so every figure is an exact integer.
/// @dev The frozen quantities carry all value as token1 idle, so `V1`/`B1` are exact whatever the price.
contract HoldfastSettlementTest is Test {
    HoldfastSettlement internal engine;

    uint256 internal constant U = 1e6;
    uint160 internal constant P = 2 ** 96; // price 1.0

    function setUp() public {
        engine = new HoldfastSettlement();
    }

    function _input(
        uint256 s0,
        uint256 j0,
        uint256 ePrev,
        uint256 v0,
        uint256 b0,
        uint256 v1,
        uint256 b1,
        uint256 bond
    ) internal pure returns (GradeInput memory i) {
        FrozenQuantities memory f;
        f.strategyIdle1 = uint128(v1);
        f.benchIdle1 = uint128(b1);
        i.frozen = f;
        i.sqrtPriceX96 = P;
        i.ledger = LedgerState({stableQuote: s0, activeQuote: j0, escrowQuote: ePrev, v0Quote: v0, b0Quote: b0});
        i.liable = true;
        i.feeEligible = true;
        i.bond1 = bond;
        i.performanceFeeBps = 2000;
        i.bondCoverCapBps = 10_000;
        i.periodIndex = 3;
        i.periodStart = 1000;
        i.settledAt = 4600;
        i.inRangeSeconds = 3000;
        i.rebalanceCount = 0;
    }

    // ─── ACCOUNTING.md §11, Examples 1-3 ─────────────────────────────────────────────────────────

    function test_example1_curatorLoses_bondCovers() public view {
        GradeResult memory r = engine.grade(_input(800 * U, 200 * U, 0, 999 * U, 1 * U, 1005 * U, 1_010_000, 30 * U));
        assertEq(r.record.v1Quote, 1005 * U);
        assertEq(r.record.b1Quote, 1_010_000);
        assertEq(r.record.gradeQuote, -3_990_000, "grade -3.99");
        assertEq(r.record.coverEscrowQuote, 0);
        assertEq(r.record.coverBondQuote, 3_990_000, "bond pays 3.99");
        assertEq(r.record.feeQuote, 0);
        assertEq(r.vestQuote, 0);
        assertEq(r.a1Quote, 1_006_010_000);
        assertEq(r.d1Quote, 1010 * U, "D1 = A1 + coverBond");
        assertEq(r.outflowFractionE18, 0);
    }

    function test_example2_curatorBeats_feeEscrowed() public view {
        GradeResult memory r = engine.grade(_input(800 * U, 200 * U, 0, 999 * U, 1 * U, 960 * U, 950_000, 30 * U));
        assertEq(r.record.gradeQuote, 10_950_000, "grade +10.95");
        assertEq(r.record.feeQuote, 2_190_000, "fee 2.19 to escrow");
        assertEq(r.record.coverBondQuote, 0);
        assertEq(r.a1Quote, 960_950_000);
        assertEq(r.d1Quote, 958_760_000, "D1 = A1 - E_new");
    }

    function test_example3_clawbackNextPeriod() public view {
        // Next period: flat benchmark, vault down 5.00: grade -5.00. E_prev = 2.19 from Example 2.
        GradeResult memory r =
            engine.grade(_input(800 * U, 158_760_000, 2_190_000, 999 * U, 1 * U, 994 * U, 1 * U, 30 * U));
        assertEq(r.record.gradeQuote, -5 * int256(U));
        assertEq(r.record.coverEscrowQuote, 2_190_000, "unvested fee pays first");
        assertEq(r.record.coverBondQuote, 2_810_000, "bond pays the rest");
        assertEq(r.vestQuote, 0, "nothing left to vest");
        assertEq(r.record.feeQuote, 0);
        assertEq(r.d1Quote, r.a1Quote + 2_810_000);
    }

    function test_unclawedEscrowVests() public view {
        // A good period with E_prev = 2.19 outstanding: nothing is clawed, all of it vests.
        GradeResult memory r =
            engine.grade(_input(800 * U, 200 * U, 2_190_000, 999 * U, 1 * U, 1100 * U, 1 * U, 30 * U));
        assertGt(r.record.gradeQuote, 0);
        assertEq(r.record.coverEscrowQuote, 0);
        assertEq(r.vestQuote, 2_190_000);
        assertEq(r.outflowFractionE18, (2_190_000 * 1e18) / (r.a1Quote), "f = E_vest / A1'");
        assertEq(r.d1Quote, r.a1Quote - r.record.feeQuote - 2_190_000);
    }

    // ─── liability, ownership, caps ──────────────────────────────────────────────────────────────

    function test_notLiable_noFeeNoCover_butEscrowStillVests() public view {
        GradeInput memory i = _input(800 * U, 200 * U, 1 * U, 999 * U, 1 * U, 1100 * U, 1 * U, 30 * U);
        i.liable = false;
        GradeResult memory r = engine.grade(i);
        assertGt(r.record.gradeQuote, 0, "the grade is computed either way");
        assertEq(r.record.feeQuote, 0, "passive mode earns no fee");
        i = _input(800 * U, 200 * U, 1 * U, 999 * U, 1 * U, 900 * U, 1 * U, 30 * U);
        i.liable = false;
        r = engine.grade(i);
        assertLt(r.record.gradeQuote, 0);
        assertEq(r.record.coverBondQuote, 0, "passive mode pays no cover");
        assertEq(r.record.coverEscrowQuote, 0);
        assertEq(r.vestQuote, 1 * U, "earned escrow still vests");
    }

    function test_curatorReplacedMidPeriod_earnsNoFee_butAStillLiableLossCounts() public view {
        GradeInput memory i = _input(800 * U, 200 * U, 0, 999 * U, 1 * U, 1100 * U, 1 * U, 30 * U);
        i.feeEligible = false;
        GradeResult memory r = engine.grade(i);
        assertGt(r.record.gradeQuote, 0);
        assertEq(r.record.feeQuote, 0, "no fee for a curator replaced during the period");
        i = _input(800 * U, 200 * U, 0, 999 * U, 1 * U, 994 * U, 1 * U, 30 * U);
        i.feeEligible = false;
        r = engine.grade(i);
        assertEq(r.record.coverBondQuote, 5 * U, "but the loss still falls on the bond");
    }

    function test_bondCoverCap_leavesTheRestToDepositors() public view {
        GradeInput memory i = _input(800 * U, 200 * U, 0, 999 * U, 1 * U, 900 * U, 1 * U, 30 * U);
        i.bondCoverCapBps = 1000; // at most 10% of the bond per period
        GradeResult memory r = engine.grade(i);
        assertEq(r.record.coverBondQuote, 3 * U);
        assertEq(r.d1Quote, r.a1Quote + 3 * U);
    }

    function test_emptyBenchmark_gradesZero() public view {
        GradeResult memory r = engine.grade(_input(0, 0, 0, 100 * U, 0, 100 * U, 0, 0));
        assertEq(r.record.gradeQuote, 0);
        assertEq(r.record.feeQuote, 0);
    }

    function test_feeIsCapped_soTheIdentityStaysSatisfiable_afterACrash() public view {
        // E_prev is almost the whole pool, and the grade is positive: the new fee cannot exceed what is left.
        GradeInput memory i = _input(1 * U, 1 * U, 100 * U, 10 * U, 1 * U, 100 * U, 1 * U, 0);
        GradeResult memory r = engine.grade(i);
        assertGt(r.record.gradeQuote, 0);
        uint256 pool = r.a1Quote + r.record.coverBondQuote;
        assertLe(r.record.feeQuote + r.vestQuote, pool + r.vestQuote, "fee never exceeds the pool less the vest");
        assertLe(r.record.feeQuote, pool > r.vestQuote ? pool - r.vestQuote : 0);
    }

    function test_d1_saturatesAtZero_neverReverts() public view {
        // Vesting escrow larger than the pool after a crash.
        GradeResult memory r = engine.grade(_input(1 * U, 1 * U, 500 * U, 10 * U, 1 * U, 1 * U, 1 * U, 0));
        assertEq(r.d1Quote, 0);
        assertEq(r.outflowFractionE18, 1e18, "the whole pool at most");
    }

    function testFuzz_grade_neverReverts_andHoldsItsBounds(
        uint96 v0,
        uint96 b0,
        uint96 v1,
        uint96 b1,
        uint96 ePrev,
        uint96 bond,
        bool liable,
        uint16 capBps
    ) public view {
        capBps = uint16(bound(capBps, 0, 10_000));
        GradeInput memory i = _input(uint256(v0) / 2, uint256(v0) / 2, ePrev, v0, b0, v1, b1, bond);
        i.liable = liable;
        i.bondCoverCapBps = capBps;
        GradeResult memory r = engine.grade(i);
        assertLe(r.record.coverEscrowQuote, ePrev, "cover from escrow <= E_prev");
        assertLe(r.record.coverBondQuote, bond, "cover from bond <= bond");
        assertEq(r.vestQuote + r.record.coverEscrowQuote, ePrev, "E_prev is clawed or vested, never lost");
        assertLe(r.outflowFractionE18, 1e18);
        if (!liable) {
            assertEq(r.record.feeQuote, 0);
            assertEq(r.record.coverBondQuote, 0);
        }
        // D1 + E_new + E_vest == A1 + coverBond whenever the pool covers the claims.
        uint256 pool = r.a1Quote + r.record.coverBondQuote;
        if (pool >= r.record.feeQuote + r.vestQuote) assertEq(r.d1Quote + r.record.feeQuote + r.vestQuote, pool);
    }

    // ─── reconcile and record ────────────────────────────────────────────────────────────────────

    function testFuzz_reconcile_equalsWaterfall_andConservesWhenItCan(
        uint96 a,
        uint96 s,
        uint96 e
    ) public view {
        (uint256 s1, uint256 j, uint256 shortfall) = engine.reconcile(a, s, e);
        (uint256 ws, uint256 wj, uint256 wShort) = Waterfall.reconcile(a, s, e);
        assertEq(s1, ws);
        assertEq(j, wj);
        assertEq(shortfall, wShort);
        if (uint256(a) >= uint256(s) + e) assertEq(s1 + j + e, a, "S + J + E == A");
    }

    function test_grade_buildsTheRecordOfThePeriod() public view {
        GradeResult memory r = engine.grade(_input(800 * U, 200 * U, 0, 999 * U, 1 * U, 960 * U, 950_000, 30 * U));
        assertEq(r.record.periodIndex, 3);
        assertEq(r.record.periodStart, 1000);
        assertEq(r.record.settledAt, 4600);
        assertTrue(r.record.curatorLiable);
        assertFalse(r.record.degraded);
        assertEq(r.record.sqrtPriceX96, P);
        assertEq(r.record.v0Quote, 999 * U);
        assertEq(r.record.v1Quote, 960 * U);
        assertEq(r.record.b0Quote, 1 * U);
        assertEq(r.record.b1Quote, 950_000);
        assertEq(r.record.gradeQuote, 10_950_000);
        assertEq(r.record.feeQuote, 2_190_000);
        assertEq(r.record.inRangeSeconds, 3000);
        assertEq(r.record.rebalanceCount, 0);
        assertEq(
            r.record.stableQuote + r.record.activeQuote + r.record.escrowQuote, 0, "the ledger after is the vault's"
        );
    }

    // ─── values, outflow plan, liquidity, seed and settle plans ──────────────────────────────────

    function test_values_matchesPositionValuationAndRoundsTheBondUp() public view {
        FrozenPosition memory a = FrozenPosition(-120, 120, 1e18, 0, 0);
        FrozenPosition memory b = FrozenPosition(-60, 60, 5e17, 3, 4);
        PairAmounts memory ai = PairAmounts(7, 11);
        PairAmounts memory bi = PairAmounts(13, 17);
        (uint256 av, uint256 bv, uint256 req) = engine.values(a, ai, b, bi, P, 200);
        assertEq(av, PositionValuation.valueOf(a, 7, 11, P));
        assertEq(bv, PositionValuation.valueOf(b, 13, 17, P));
        assertEq(req, BpsMath.mulBpsUp(av + bv, 200), "ceil(2% of A)");
    }

    function testFuzz_planOutflow_isTheFractionOfEachPiece(
        uint64 fraction,
        uint128 vl,
        uint128 bl,
        uint128 s0,
        uint128 s1,
        uint128 b0,
        uint128 b1
    ) public view {
        uint256 f = bound(uint256(fraction), 0, 1e18);
        (uint128 rv, uint128 rb, PairAmounts memory ts, PairAmounts memory tb) =
            engine.planOutflow(f, vl, bl, PairAmounts(s0, s1), PairAmounts(b0, b1));
        assertEq(rv, EpochMath.portion(vl, f));
        assertEq(rb, EpochMath.portion(bl, f));
        assertEq(ts.amount0, EpochMath.portion(s0, f));
        assertEq(ts.amount1, EpochMath.portion(s1, f));
        assertEq(tb.amount0, EpochMath.portion(b0, f));
        assertEq(tb.amount1, EpochMath.portion(b1, f));
        assertLe(rv, vl);
        assertLe(ts.amount0, s0);
    }

    function test_planOutflow_wholePool_takesEverything() public view {
        (uint128 rv, uint128 rb, PairAmounts memory ts, PairAmounts memory tb) =
            engine.planOutflow(1e18, 100, 50, PairAmounts(7, 8), PairAmounts(9, 10));
        assertEq(rv, 100);
        assertEq(rb, 50);
        assertEq(ts.amount0 + ts.amount1 + tb.amount0 + tb.amount1, 34);
    }

    function test_liquidityFor_equalsLiquidityAmounts() public view {
        assertEq(
            engine.liquidityFor(P, -120, 120, 1000e18, 1000e18),
            LiquidityAmounts.getLiquidityForAmounts(
                P, TickMath.getSqrtPriceAtTick(-120), TickMath.getSqrtPriceAtTick(120), 1000e18, 1000e18
            )
        );
    }

    function test_planSettle_guardsSpotAndCentresTheBenchmark() public {
        SettleInput memory i = SettleInput({
            sqrtPriceX96: P,
            spotSqrtPriceX96: P,
            tickSpacing: 60,
            benchmarkHalfWidthTicks: 120,
            maxOracleDeviationBps: 50
        });
        (int24 lo, int24 hi) = engine.planSettle(i);
        assertEq(lo, -120);
        assertEq(hi, 120);
        i.spotSqrtPriceX96 = uint160((uint256(P) * 10_100) / 10_000);
        vm.expectRevert();
        engine.planSettle(i);
    }

    function test_planSeed_splitsTheContributionAndSizesBothPositions() public view {
        SeedInput memory i = SeedInput({
            amount0: 1000e18,
            amount1: 1000e18,
            oracleSqrtPriceX96: P,
            spotSqrtPriceX96: P,
            tickSpacing: 60,
            benchmarkHalfWidthTicks: 120,
            keeperHalfWidthTicks: 600,
            benchmarkBps: 10,
            maxOracleDeviationBps: 50,
            minRequestQuote: 1e18,
            minBenchmarkLiquidity: 1
        });
        SeedPlan memory p = engine.planSeed(i);
        assertEq(p.benchAmount0, 1e18, "0.1% to the benchmark");
        assertEq(p.strategyAmount0, 999e18);
        assertEq(p.benchLower, -120);
        assertEq(p.vaultLower, -600);
        assertGt(p.vaultLiquidity, 0);
        assertGt(p.benchLiquidity, p.benchLiquidity / 2);
        assertEq(p.payer, address(0), "the vault fills the payer");
    }

    // ─── benchmark inventory swap (ADR-032) ──────────────────────────────────────────────────────

    int24 internal constant LO = -120;
    int24 internal constant HI = 120;

    function _swapInput(
        uint256 idle0,
        uint256 idle1
    ) internal pure returns (BenchSwapInput memory i) {
        i = BenchSwapInput({
            sqrtPriceX96: P,
            lower: LO,
            upper: HI,
            idle0: idle0,
            idle1: idle1,
            refSpotSqrtPriceX96: P,
            refFee: 500,
            maxOracleDeviationBps: 50,
            maxSwapSlippageBps: 30
        });
    }

    function test_swap_allToken1_afterARise_sellsAboutHalfForToken0() public view {
        BenchSwapPlan memory p = engine.planBenchmarkSwap(_swapInput(0, 1000e18));
        assertEq(uint8(p.skip), uint8(SwapSkipReason.None));
        assertFalse(p.zeroForOne, "sells token1");
        // The centred range needs about half its value in each token.
        assertApproxEqRel(p.amountIn, 500e18, 0.01e18);
        assertGt(p.sqrtPriceLimitX96, P, "buying token0 pushes the price up: the limit is above");
    }

    function test_swap_allToken0_afterAFall_sellsAboutHalfForToken1() public view {
        BenchSwapPlan memory p = engine.planBenchmarkSwap(_swapInput(1000e18, 0));
        assertEq(uint8(p.skip), uint8(SwapSkipReason.None));
        assertTrue(p.zeroForOne);
        assertApproxEqRel(p.amountIn, 500e18, 0.01e18);
        assertLt(p.sqrtPriceLimitX96, P);
    }

    function test_swap_alreadyBalanced_isNothingToSwap() public view {
        BenchSwapPlan memory p = engine.planBenchmarkSwap(_swapInput(500e18, 500e18));
        assertEq(uint8(p.skip), uint8(SwapSkipReason.NothingToSwap));
        assertEq(p.amountIn, 0);
    }

    function test_swap_noReferencePool_isSkipped() public view {
        BenchSwapInput memory i = _swapInput(0, 1000e18);
        i.refSpotSqrtPriceX96 = 0;
        assertEq(uint8(engine.planBenchmarkSwap(i).skip), uint8(SwapSkipReason.NoReferencePool));
    }

    function test_swap_referenceFarFromOracle_isSkipped() public view {
        BenchSwapInput memory i = _swapInput(0, 1000e18);
        i.refSpotSqrtPriceX96 = uint160((uint256(P) * 10_100) / 10_000); // +1% in the root, ~+2% in price
        assertEq(uint8(engine.planBenchmarkSwap(i).skip), uint8(SwapSkipReason.ReferenceDeviation));
    }

    function test_swap_referenceBeyondTheLimit_isSkipped() public view {
        // Selling token1 needs the reference price below the limit; a reference pool already above it cannot be used,
        // yet still inside the deviation bound.
        BenchSwapInput memory i = _swapInput(0, 1000e18);
        i.maxOracleDeviationBps = 500;
        i.refFee = 3000; // fee 0.3% = slippage 0.3%: the limit sits at the oracle price
        i.refSpotSqrtPriceX96 = uint160((uint256(P) * 10_010) / 10_000);
        assertEq(uint8(engine.planBenchmarkSwap(i).skip), uint8(SwapSkipReason.PriceLimitReached));
    }

    function test_swap_feeOfOneHundredPercent_isSkippedNotReverted() public view {
        BenchSwapInput memory i = _swapInput(0, 1000e18);
        i.refFee = 1_000_000;
        assertEq(uint8(engine.planBenchmarkSwap(i).skip), uint8(SwapSkipReason.NothingToSwap));
    }

    function test_swap_rangeWhollyAbovePrice_sellsAllToken1() public view {
        BenchSwapInput memory i = _swapInput(0, 1000e18);
        i.lower = 60;
        i.upper = 240; // price (tick 0) is below the range: only token0 is needed
        BenchSwapPlan memory p = engine.planBenchmarkSwap(i);
        assertFalse(p.zeroForOne);
        assertEq(p.amountIn, 1000e18);
    }

    /// @dev After the swap at the oracle price, the inventory fills the range: the liquidity it buys is at least all but
    ///      a sliver of what its whole value could buy, whatever the starting inventory.
    function testFuzz_swap_balancesInventoryForTheRange(
        uint96 idle0,
        uint96 idle1
    ) public view {
        idle0 = uint96(bound(idle0, 1e12, 1e24));
        idle1 = uint96(bound(idle1, 1e12, 1e24));
        BenchSwapPlan memory p = engine.planBenchmarkSwap(_swapInput(idle0, idle1));
        uint256 a0 = idle0;
        uint256 a1 = idle1;
        if (p.skip == SwapSkipReason.None) {
            // Execute at the oracle price with no fee, as the plan assumes.
            if (p.zeroForOne) {
                a0 -= p.amountIn;
                a1 += p.amountIn; // price 1.0
            } else {
                a1 -= p.amountIn;
                a0 += p.amountIn;
            }
        }
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            P, TickMath.getSqrtPriceAtTick(LO), TickMath.getSqrtPriceAtTick(HI), a0, a1
        );
        // The liquidity that the same total value could buy at the perfect ratio: value / (per-liquidity cost).
        uint128 perfect = LiquidityAmounts.getLiquidityForAmounts(
            P, TickMath.getSqrtPriceAtTick(LO), TickMath.getSqrtPriceAtTick(HI), (a0 + a1) / 2, (a0 + a1) / 2
        );
        // Symmetric range at price 1.0: the perfect split is half and half, so `perfect` is the ceiling.
        assertGe(uint256(liq) * 1e6, uint256(perfect) * (1e6 - 100), "within 0.01% of the best the value can buy");
    }
}
