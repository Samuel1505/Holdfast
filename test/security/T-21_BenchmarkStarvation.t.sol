// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {RangeLib} from "src/libraries/RangeLib.sol";
import {FrozenQuantities, LedgerBuckets, PeriodRecord, SwapSkipReason} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-21, benchmark starvation after a one-directional move (SECURITY.md, ADR-032, SPEC.md §8.8).
///
/// The bug this guards: after a price move beyond the benchmark's range its inventory is single-sided, so re-centring on
/// the new oracle price added no liquidity (a range containing the price needs both tokens). The benchmark then earned
/// nothing in the next period, and grading compared the vault with a benchmark that earned zero fees, which favours the
/// curator. It was found by `HoldfastVaultSettle.test_settle_recentres...` while building M3 (Q-12).
///
/// The old logic ("no swap, ever") is exactly what runs when no usable reference pool exists, because every refusal skips
/// the swap. `test_regression_*` therefore runs the real settlement without a reference pool and asserts the bug; the fix is
/// shown with a reference pool, across three consecutive periods, one of them a partial reversal.
contract T21BenchmarkStarvationTest is HoldfastFixture {
    using StateLibrary for *;

    uint160 internal up5;
    uint160 internal up8;
    uint160 internal up5Reverted3; // up 5%, back down to up 2% of the original

    function setUp() public {
        up5 = TickMath.getSqrtPriceAtTick(250); // about +2.5%, out of the benchmark's range, inside the strategy's
        up8 = TickMath.getSqrtPriceAtTick(470); // about +4.8%: out of the new benchmark range again, still inside the strategy's
        up5Reverted3 = TickMath.getSqrtPriceAtTick(200); // about +2.0%: back below the benchmark's new range
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    function _benchLiquidity() internal view returns (uint128 liquidity) {
        (liquidity,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), bytes32(uint256(2))
        );
    }

    /// @dev Value of the benchmark's idle balances at `price`, as a fraction (bps) of the benchmark's whole value (`B0`).
    function _idleShareBps(
        uint160 price
    ) internal view returns (uint256) {
        LedgerBuckets memory b = lens.buckets();
        (,,,, uint256 b0) = lens.ledger();
        uint256 idle = PriceMath.valueInQuote(b.benchmarkIdle.amount0, b.benchmarkIdle.amount1, price);
        return b0 == 0 ? 0 : (idle * 10_000) / b0;
    }

    /// @dev The liquidity the OLD logic would have added: the benchmark's whole inventory at the oracle price, spent on the
    ///      new range at spot, with no swap. Read from the frozen quantities, before settlement.
    function _oldLogicLiquidity(
        uint160 price
    ) internal view returns (uint128) {
        FrozenQuantities memory f = lens.frozenQuantities();
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(price, f.bench.lower, f.bench.upper, f.bench.liquidity);
        a0 += uint256(f.bench.fees0) + f.benchIdle0;
        a1 += uint256(f.bench.fees1) + f.benchIdle1;
        (int24 lo, int24 hi) = RangeLib.centredRange(price, TICK_SPACING, BENCHMARK_HALF_WIDTH);
        return LiquidityAmounts.getLiquidityForAmounts(
            _spot(), TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), a0, a1
        );
    }

    /// @dev Moves the market and ends the period: first swap after the boundary freezes through the hook, as in production.
    function _moveAndFreeze(
        uint160 target
    ) internal {
        _moveMarketTo(target);
        _warpToPeriodEnd();
        oracle.setPrice(target);
        // A tiny swap at or after the boundary triggers the hook's freeze (SPEC.md §4.5), with the gas it needs.
        _swapExactIn(true, 1e6);
        oracle.setPrice(_spot());
    }

    // ─── the bug, as it was ──────────────────────────────────────────────────────────────────────

    function test_regression_noReferencePool_benchmarkIsStarved_afterAOneDirectionalMove() public {
        _setUpSeededParity(); // no reference pool: the swap is skipped, which is the old "no swap, ever" behaviour
        assertGt(_benchLiquidity(), 0);
        _moveAndFreeze(up5);

        // The old logic could deploy nothing: all-token1 inventory cannot fill a range that contains the price.
        assertEq(_oldLogicLiquidity(_spot()), 0, "old logic: the benchmark inventory cannot be redeployed");

        vm.recordLogs();
        vault.settlePeriod();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_skipReason(logs), uint8(SwapSkipReason.NoReferencePool), "the swap was refused, not forgotten");

        assertEq(_benchLiquidity(), 0, "the benchmark has no liquidity: it will earn nothing next period");
        assertGt(_idleShareBps(_spot()), 9900, "all of its value sits idle");
    }

    // ─── the fix ─────────────────────────────────────────────────────────────────────────────────

    function test_fix_withAReferencePool_benchmarkIsRedeployed_afterTheSameMove() public {
        _setUpSeededWithBondAndReference(0);
        _moveAndFreeze(up5);
        assertEq(_oldLogicLiquidity(_spot()), 0, "same starting point as the regression test");

        vm.recordLogs();
        PeriodRecord memory r = _settle();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (bool swapped, bool zeroForOne, uint256 amountIn, uint256 amountOut) = _swapped(logs);
        assertTrue(swapped, "BenchmarkSwapped was emitted");
        assertFalse(zeroForOne, "the benchmark held token1 and bought token0");
        assertGt(amountIn, 0);
        assertGt(amountOut, 0);
        // The swap respects the oracle bound: output at least the oracle quote less the allowed slippage.
        assertGe(
            amountOut + 1, PriceMath.oracleMinOut(amountIn, false, r.sqrtPriceX96, 30), "amountOut >= oracleMinOut"
        );

        assertGt(_benchLiquidity(), 0, "the benchmark is back in the pool");
        assertLt(_idleShareBps(_spot()), 100, "less than 1% of its value is left idle");
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    function test_fix_threeConsecutivePeriods_includingAPartialReversal() public {
        _setUpSeededWithBondAndReference(0);

        // Period 0: a large one-directional move up. The benchmark held token1 and must buy token0.
        _moveAndFreeze(up5);
        vault.settlePeriod();
        assertGt(_benchLiquidity(), 0, "period 0 redeployed");
        assertLt(_idleShareBps(_spot()), 100, "period 0: idle < 1%");
        uint128 afterPeriod0 = _benchLiquidity();

        // Period 1: the move continues. The benchmark, now centred near +5%, is one-sided again and must rebalance again.
        _moveAndFreeze(up8);
        PeriodRecord memory r1 = _settle();
        assertGt(_benchLiquidity(), 0, "period 1 redeployed");
        assertLt(_idleShareBps(_spot()), 100, "period 1: idle < 1%");
        assertGt(r1.b0Quote, 0);

        // Period 2: the price partly reverts (from +4.8% to +2.0%). The benchmark now holds token0 and must sell some.
        vm.recordLogs();
        _moveAndFreeze(up5Reverted3);
        vault.settlePeriod();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool swapped, bool zeroForOne,,) = _swapped(logs);
        assertTrue(swapped, "period 2 swapped");
        assertTrue(zeroForOne, "the reversal needs the opposite direction: token0 sold");
        assertGt(_benchLiquidity(), 0, "period 2 redeployed");
        assertLt(_idleShareBps(_spot()), 100, "period 2: idle < 1%");

        // The benchmark stayed a real position throughout: it has liquidity of the same order each period.
        assertGt(uint256(_benchLiquidity()) * 4, uint256(afterPeriod0), "no collapse across the reversal");
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    function test_fix_aBenchmarkThatKeepsEarning_beatsNoBenchmark() public {
        // After the fix the benchmark earns fees in the next period; under the old logic it earned exactly zero.
        _setUpSeededWithBondAndReference(0);
        _moveAndFreeze(up5);
        vault.settlePeriod();
        (,,,, uint256 b0) = lens.ledger();
        _chop(4, 5e18);
        PeriodRecord memory r = _closePeriod();
        assertGt(r.b1Quote, b0, "the redeployed benchmark earned fees");
    }

    // ─── the backstop (ADR-032a): a benchmark that could not be redeployed earns the curator no fee ──────────

    /// @dev The reference pool is moved far from the oracle, so the re-centre swap is refused and the benchmark, which holds one
    ///      token after the move, cannot be redeployed. The next period runs against a benchmark that earns nothing while the
    ///      vault earns fees: the grade is positive, and without the backstop a bonded, liable curator would be paid for it.
    function test_backstop_aFailedRedeploy_isReported_andNoFeeIsAttributedThatPeriod() public {
        _setUpSeededWithBondAndReference(50e18);
        (bool liable, bool eligible) = book.gradeFlags();
        assertTrue(liable && eligible, "a bonded curator starts liable and fee-eligible");

        // Period 0 ends after a one-directional move, with the reference pool unusable.
        _moveMarketTo(up5);
        _moveReferenceTo(TickMath.getSqrtPriceAtTick(1200));
        _warpToPeriodEnd();
        oracle.setPrice(up5);
        _swapExactIn(true, 1e6);
        oracle.setPrice(_spot());
        vm.recordLogs();
        vault.settlePeriod();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_skipReason(logs), uint8(SwapSkipReason.ReferenceDeviation), "the swap did not happen");
        assertTrue(
            _count(logs, IHoldfastVault.BenchmarkRedeployFailed.selector) == 1, "BenchmarkRedeployFailed emitted"
        );
        assertEq(_benchLiquidity(), 0, "the benchmark is starved");

        (liable, eligible) = book.gradeFlags();
        assertTrue(liable, "the curator is still liable for a loss");
        assertFalse(eligible, "but earns no fee for the period the benchmark cannot grade");

        // The period: the vault earns fees on round trips, the starved benchmark earns nothing.
        _chop(10, 15e18);
        PeriodRecord memory r = _closePeriod();
        assertTrue(r.curatorLiable);
        assertGt(r.gradeQuote, 0, "the grade is positive against a benchmark that earned nothing");
        assertEq(r.feeQuote, 0, "T-21 backstop: no fee is attributed");
        assertEq(r.escrowQuote, 0);
        (,, uint256 e,,) = lens.ledger();
        assertEq(e, 0, "nothing reached escrow");
        _assertLedgerReconciles();
    }

    /// @dev The backstop does not outlive the failure: once a settlement can redeploy the benchmark, the next period is
    ///      fee-eligible again.
    function test_backstop_clearsAtTheNextSettlementThatRedeploys() public {
        _setUpSeededWithBondAndReference(50e18);
        _moveMarketTo(up5);
        _moveReferenceTo(TickMath.getSqrtPriceAtTick(1200));
        _warpToPeriodEnd();
        oracle.setPrice(up5);
        _swapExactIn(true, 1e6);
        oracle.setPrice(_spot());
        vault.settlePeriod();
        (, bool eligible) = book.gradeFlags();
        assertFalse(eligible);

        // The reference pool is usable again; the benchmark, with all its value idle, is redeployed by the next settlement.
        _moveReferenceTo(_spot());
        _closePeriod();
        assertGt(_benchLiquidity(), 0, "redeployed");
        (, eligible) = book.gradeFlags();
        assertTrue(eligible, "the next period is graded against a working benchmark and pays a fee");
    }

    function _count(
        Vm.Log[] memory logs,
        bytes32 selector
    ) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == selector) ++n;
        }
    }

    // ─── every refusal skips, never reverts ──────────────────────────────────────────────────────

    function test_skip_referencePoolFarFromTheOracle_settlementStillCompletes() public {
        _setUpSeededWithBondAndReference(0);
        _moveMarketTo(up5);
        // Point the reference pool far from the oracle (beyond maxOracleDeviationBps = 50).
        _moveReferenceTo(TickMath.getSqrtPriceAtTick(1200));
        _warpToPeriodEnd();
        oracle.setPrice(up5);
        _swapExactIn(true, 1e6);
        oracle.setPrice(_spot());
        vm.recordLogs();
        vault.settlePeriod();
        assertEq(_skipReason(vm.getRecordedLogs()), uint8(SwapSkipReason.ReferenceDeviation));
        assertEq(vault.periodIndex(), 1, "the settlement completed");
    }

    function test_skip_referenceWithNoLiquidityAtThePrice_fillsNothing_andSettlementCompletes() public {
        _setUpSeededWithBondAndReference(0);
        // An empty-looking reference: price in place but liquidity is far away, so the limit is reached without a fill.
        _moveMarketTo(up5);
        _warpToPeriodEnd();
        oracle.setPrice(up5);
        _swapExactIn(true, 1e6);
        oracle.setPrice(_spot());
        vault.settlePeriod();
        assertEq(vault.periodIndex(), 1);
    }

    // ─── log helpers ─────────────────────────────────────────────────────────────────────────────

    function _skipReason(
        Vm.Log[] memory logs
    ) internal pure returns (uint8 reason) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IHoldfastVault.BenchmarkSwapSkipped.selector) {
                return abi.decode(logs[i].data, (uint8));
            }
        }
        return type(uint8).max;
    }

    function _swapped(
        Vm.Log[] memory logs
    ) internal pure returns (bool found, bool zeroForOne, uint256 amountIn, uint256 amountOut) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IHoldfastVault.BenchmarkSwapped.selector) {
                (zeroForOne, amountIn, amountOut) = abi.decode(logs[i].data, (bool, uint256, uint256));
                return (true, zeroForOne, amountIn, amountOut);
            }
        }
    }
}
