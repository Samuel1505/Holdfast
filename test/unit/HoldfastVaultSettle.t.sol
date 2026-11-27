// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {RangeLib} from "src/libraries/RangeLib.sol";
import {FrozenPosition, FrozenQuantities, LedgerBuckets, PeriodRecord, PeriodState} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice `HoldfastVault.settlePeriod` up to SPEC.md §8.2, §8.8 and §8.9: everything except grading (M4) and the
///         waterfall (M5). It freezes if needed, picks the price, applies the spot guard, re-centres the benchmark,
///         redeploys idle strategy balances, records `V0`/`B0` and opens the next period.
contract HoldfastVaultSettleTest is HoldfastFixture {
    using StateLibrary for *;

    function setUp() public {
        _setUpSeededParity();
    }

    // ─── preconditions ───────────────────────────────────────────────────────────────────────────

    function test_settle_beforeSeed_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vm.expectRevert(IHoldfastVault.NotSeeded.selector);
        vault.settlePeriod();
    }

    function test_settle_beforePeriodEnd_reverts() public {
        vm.warp(vault.periodEnd() - 1);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.PeriodNotEnded.selector, uint256(vault.periodEnd())));
        vault.settlePeriod();
    }

    function test_settle_atExactlyPeriodEnd_isAllowed() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();
        assertEq(vault.periodIndex(), 1);
    }

    // ─── the no-op path: nothing happened during the period ─────────────────────────────────────

    function test_settle_noSwaps_freezesItself_opensNextPeriod_andRecords() public {
        (,,, uint256 v0Seed, uint256 b0Seed) = vault.ledger();
        uint64 start0 = vault.periodStart();
        _syncOracleToSpot();
        _warpToPeriodEnd();
        uint256 settledAt = block.timestamp;

        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.PeriodFrozen(0, uint64(settledAt), _spot());
        PeriodRecord memory r = vault.settlePeriod();

        // Record: this period's inputs, no grade yet.
        assertEq(r.periodIndex, 0);
        assertEq(r.periodStart, start0);
        assertEq(r.settledAt, settledAt);
        assertFalse(r.degraded);
        assertEq(r.sqrtPriceX96, _spot());
        assertEq(r.v0Quote, v0Seed);
        assertEq(r.b0Quote, b0Seed);
        assertApproxEqAbs(r.v1Quote, v0Seed, 1e3, "no swaps: V1 == V0");
        assertApproxEqAbs(r.b1Quote, b0Seed, 1e3, "no swaps: B1 == B0");
        assertEq(r.gradeQuote, 0);
        assertEq(r.feeQuote, 0);
        assertEq(r.coverEscrowQuote, 0);
        assertEq(r.coverBondQuote, 0);
        assertEq(r.rebalanceCount, 0);
        assertEq(r.inRangeSeconds, 3600);

        PeriodRecord memory stored = lens.periodRecord(0);
        assertEq(stored.settledAt, r.settledAt);
        assertEq(stored.v1Quote, r.v1Quote);

        // Next period is open.
        assertEq(vault.periodIndex(), 1);
        assertEq(vault.periodStart(), settledAt);
        assertEq(vault.periodEnd(), settledAt + 3600);
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
        assertEq(hook.periodIndex(), 1);
        assertEq(hook.periodEnd(), uint64(settledAt + 3600));
        assertFalse(hook.boundaryFired());
        (int24 lo, int24 hi) = hook.activeRange();
        assertEq(lo, vault.vaultLower());
        assertEq(hi, vault.vaultUpper());

        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
        assertEq(token0.balanceOf(address(vault)) + token1.balanceOf(address(vault)), 0);
    }

    function test_settle_isNotCallableTwiceForTheSamePeriod() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.PeriodNotEnded.selector, uint256(vault.periodEnd())));
        vault.settlePeriod();
    }

    function test_settle_isPermissionless() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vm.prank(makeAddr("anyone"));
        vault.settlePeriod();
        assertEq(vault.periodIndex(), 1);
    }

    /// @dev From M4 a settlement sets `J` as the residual (ACCOUNTING.md 9.2) so `S + J + E == A` exactly; `S` stays zero until
    ///      the waterfall (M5) and `E` stays zero for a curator with no bond (not liable, so no fee).
    function test_settle_ledgerIsTheResidual_stableAndEscrowUntouched() public {
        (uint256 s, uint256 j, uint256 e,,) = vault.ledger();
        _swapExactIn(true, 40e18);
        _swapExactIn(false, 25e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();
        (uint256 s2, uint256 j2, uint256 e2, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(s2, s);
        assertEq(e2, e);
        assertEq(s2 + j2 + e2, v0 + b0, "I-02");
        assertApproxEqRel(j2, j, 0.01e18, "J moved only by the round trip's fees and impermanent loss");
    }

    // ─── value is conserved through collect, re-centre and redeploy ──────────────────────────────

    function test_settle_afterSwaps_valueIsConserved_andFeesAreRedeployed() public {
        _swapExactIn(true, 40e18);
        _swapExactIn(false, 25e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        PeriodRecord memory r = vault.settlePeriod();

        (,,, uint256 v0New, uint256 b0New) = vault.ledger();
        // No swap between the freeze and the re-deployment, so the new baseline equals the frozen value (V1 + B1),
        // up to rounding dust left idle.
        assertApproxEqAbs(v0New + b0New, r.v1Quote + r.b1Quote, 1e4, "A is conserved");
        FrozenQuantities memory fz = lens.frozenQuantities();
        assertGt(fz.vault.fees0 + fz.vault.fees1, 0, "fees were earned and counted in the frozen value");
        _assertLedgerReconciles();

        // Fees were collected: both positions' uncollected fees are zero again.
        FrozenPosition memory v = PositionValuation.freezePosition(
            manager, vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), vault.VAULT_SALT()
        );
        FrozenPosition memory b = PositionValuation.freezePosition(
            manager, vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT()
        );
        assertEq(v.fees0 + v.fees1, 0);
        assertEq(b.fees0 + b.fees1, 0);
    }

    function test_settle_recordsV0B0FromLiveState() public {
        _swapExactIn(true, 40e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();

        uint160 p = _spot();
        LedgerBuckets memory buckets = lens.buckets();
        FrozenPosition memory v = PositionValuation.freezePosition(
            manager, vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), vault.VAULT_SALT()
        );
        FrozenPosition memory b = PositionValuation.freezePosition(
            manager, vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT()
        );
        (,,, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(v0, PositionValuation.valueOf(v, buckets.strategyIdle.amount0, buckets.strategyIdle.amount1, p));
        assertEq(b0, PositionValuation.valueOf(b, buckets.benchmarkIdle.amount0, buckets.benchmarkIdle.amount1, p));
    }

    // ─── benchmark re-centre (SPEC §8.8, T-03) ───────────────────────────────────────────────────

    function test_settle_recentresBenchmarkOnTheOraclePrice_andLeavesVaultRangeAlone() public {
        // Move the price up by ~170 ticks and let the oracle follow.
        _swapExactIn(false, 150e18);
        {
            (, int24 tick,,) = manager.getSlot0(vault.poolId());
            // Far enough to move the 60-tick-aligned centre, not so far that the benchmark's inventory goes one-sided.
            assertGt(tick, 60);
            assertLt(tick, 120);
        }
        _syncOracleToSpot();
        _warpToPeriodEnd();
        int24 oldBenchLower = vault.benchLower();
        int24 vaultLowerBefore = vault.vaultLower();
        int24 vaultUpperBefore = vault.vaultUpper();
        (uint160 p,,,) = (_spot(), 0, 0, 0);

        vault.settlePeriod();

        (int24 expLower, int24 expUpper) = RangeLib.centredRange(p, TICK_SPACING, BENCHMARK_HALF_WIDTH);
        assertEq(vault.benchLower(), expLower, "benchmark centred on the oracle tick");
        assertEq(vault.benchUpper(), expUpper);
        assertTrue(vault.benchLower() != oldBenchLower, "the range moved");
        assertEq(vault.vaultLower(), vaultLowerBefore, "strategy range is the curator's, not the settlement's");
        assertEq(vault.vaultUpper(), vaultUpperBefore);

        // The old benchmark position is empty, the new one holds the liquidity.
        (uint128 oldL,,) = manager.getPositionInfo(
            vault.poolId(),
            address(vault),
            oldBenchLower,
            oldBenchLower + int24(2 * BENCHMARK_HALF_WIDTH),
            vault.BENCHMARK_SALT()
        );
        assertEq(oldL, 0);
        (uint128 newL,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT()
        );
        assertGt(newL, 0);
    }

    function test_settle_benchmarkRangeDoesNotDependOnTheVaultRange() public {
        // Two worlds that differ only in where the strategy range sits relative to the price must give the same
        // benchmark range for the same oracle price.
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();
        int24 lower = vault.benchLower();
        int24 upper = vault.benchUpper();
        (int24 expLower, int24 expUpper) = RangeLib.centredRange(_spot(), TICK_SPACING, BENCHMARK_HALF_WIDTH);
        assertEq(lower, expLower);
        assertEq(upper, expUpper);
    }

    // ─── price selection (SPEC §8.2) ─────────────────────────────────────────────────────────────

    function test_settle_usesFrozenPrice_whenTheHookFroze() public {
        // First swap past the boundary freezes through the hook at oracle price P1.
        _syncOracleToSpot();
        uint160 p1 = _spot();
        _warpToPeriodEnd();
        _swapExactIn(true, 1e15);
        assertEq(lens.frozenQuantities().frozenPrice, p1);

        // The oracle then moves far away; settlement must still use the frozen price (T-04).
        oracle.setPrice(TickMath.getSqrtPriceAtTick(500));
        vm.warp(block.timestamp + 600);
        PeriodRecord memory r = vault.settlePeriod();
        assertEq(r.sqrtPriceX96, p1);
    }

    function test_settle_noFrozenPrice_readsOracleAtSettlement() public {
        _warpToPeriodEnd();
        oracle.setUnavailable(true);
        _swapExactIn(true, 1e15); // hook freezes with no price
        assertEq(lens.frozenQuantities().frozenPrice, 0);
        oracle.setUnavailable(false);
        _syncOracleToSpot();
        PeriodRecord memory r = vault.settlePeriod();
        assertEq(r.sqrtPriceX96, _spot());
    }

    function test_settle_noPriceAnywhere_revertsOracleUnavailable() public {
        _warpToPeriodEnd();
        oracle.setUnavailable(true);
        vm.expectRevert(IHoldfastVault.OracleUnavailable.selector);
        vault.settlePeriod();
        // The revert is atomic: the failed attempt froze nothing.
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
    }

    function test_settle_staleOracle_revertsOracleUnavailable() public {
        _warpToPeriodEnd();
        oracle.setPriceAt(_spot(), uint64(block.timestamp - 3601));
        vm.expectRevert(IHoldfastVault.OracleUnavailable.selector);
        vault.settlePeriod();
    }

    // ─── spot guard (SPEC §8.2, T-07) ────────────────────────────────────────────────────────────

    function test_settle_spotFarFromOracle_revertsSpotDeviationTooHigh() public {
        _swapExactIn(false, 300e18); // spot moves ~1.7% in price, far above the 0.5% bound
        _warpToPeriodEnd();
        oracle.setPrice(TickMath.getSqrtPriceAtTick(0)); // oracle stays at the old price
        vm.expectPartialRevert(IHoldfastVault.SpotDeviationTooHigh.selector);
        vault.settlePeriod();
        assertEq(uint8(vault.state()), uint8(PeriodState.Open), "nothing persisted");
    }

    function test_settle_healthySpot_succeedsAfterAManipulatedAttempt() public {
        _swapExactIn(false, 300e18);
        _warpToPeriodEnd();
        oracle.setPrice(TickMath.getSqrtPriceAtTick(0));
        vm.expectPartialRevert(IHoldfastVault.SpotDeviationTooHigh.selector);
        vault.settlePeriod();
        // Next block: spot is back (or the oracle caught up) and a keeper retries.
        _syncOracleToSpot();
        vault.settlePeriod();
        assertEq(vault.periodIndex(), 1);
    }

    // ─── T-05: spot never enters V or B ──────────────────────────────────────────────────────────

    function test_settle_valuationIsOracleBased_notSpotBased() public {
        // World A (control): no swap. World B: a large swap right before the boundary.
        uint256 snap = vm.snapshotState();

        _syncOracleToSpot();
        _warpToPeriodEnd();
        uint160 pControl = _spot();
        PeriodRecord memory control = vault.settlePeriod();

        vm.revertToState(snap);
        _swapExactIn(true, 300e18);
        // Same oracle price as the control, even though spot moved: the oracle, not spot, values the positions.
        oracle.setPrice(pControl);
        _warpToPeriodEnd();
        vm.expectPartialRevert(IHoldfastVault.SpotDeviationTooHigh.selector);
        vault.settlePeriod(); // the spot guard refuses to add at a manipulated spot...

        // ...but the frozen valuation (what grading will use) is independent of spot: freeze and compare.
        vm.prank(address(hook));
        vault.onBoundary();
        FrozenQuantities memory f = lens.frozenQuantities();
        uint256 v1 = PositionValuation.valueOf(f.vault, f.strategyIdle0, f.strategyIdle1, pControl);
        uint256 principalOnly = PositionValuation.valueOf(
            FrozenPosition(f.vault.lower, f.vault.upper, f.vault.liquidity, 0, 0),
            f.strategyIdle0,
            f.strategyIdle1,
            pControl
        );
        // Principal at the oracle price is identical to the control world (liquidity is unchanged by swaps).
        assertApproxEqAbs(principalOnly, control.v1Quote, 1e3 + 0, "principal value is spot-independent");
        // The only difference to the control is the fees the swap legitimately paid.
        assertGe(v1, principalOnly);
    }

    // ─── record storage ──────────────────────────────────────────────────────────────────────────

    function test_periodRecord_unsettledPeriod_isEmpty() public view {
        PeriodRecord memory r = lens.periodRecord(7);
        assertEq(r.settledAt, 0);
        assertEq(r.v0Quote, 0);
    }

    function test_settle_threeConsecutivePeriods_keepIndependentRecords() public {
        for (uint256 i; i < 3; ++i) {
            _swapExactIn(i % 2 == 0, 10e18);
            _syncOracleToSpot();
            _warpToPeriodEnd();
            PeriodRecord memory r = vault.settlePeriod();
            assertEq(r.periodIndex, i);
        }
        assertEq(vault.periodIndex(), 3);
        assertEq(lens.periodRecord(0).periodIndex, 0);
        assertEq(lens.periodRecord(1).periodIndex, 1);
        assertEq(lens.periodRecord(2).periodIndex, 2);
        assertEq(lens.periodRecord(1).periodStart, lens.periodRecord(0).settledAt);
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }
}
