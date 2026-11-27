// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {RangeLib} from "src/libraries/RangeLib.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {RangeTracking} from "src/types/HoldfastTypes.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";

contract RangeLibTest is Test {
    // ─── alignDown ───────────────────────────────────────────────────────────────────────────────

    function test_alignDown_positiveAndExact() public pure {
        assertEq(RangeLib.alignDown(119, 60), 60);
        assertEq(RangeLib.alignDown(120, 60), 120);
        assertEq(RangeLib.alignDown(0, 60), 0);
        assertEq(RangeLib.alignDown(59, 60), 0);
    }

    function test_alignDown_negative_floorsTowardsMinusInfinity() public pure {
        assertEq(RangeLib.alignDown(-1, 60), -60);
        assertEq(RangeLib.alignDown(-60, 60), -60);
        assertEq(RangeLib.alignDown(-61, 60), -120);
        assertEq(RangeLib.alignDown(-119, 60), -120);
    }

    function test_alignDown_spacingOne_isIdentity() public pure {
        assertEq(RangeLib.alignDown(-7, 1), -7);
        assertEq(RangeLib.alignDown(7, 1), 7);
    }

    function test_alignDown_nonPositiveSpacing_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(RangeLib.InvalidTickSpacing.selector, int24(0)));
        RangeLib.alignDown(5, 0);
        vm.expectRevert(abi.encodeWithSelector(RangeLib.InvalidTickSpacing.selector, int24(-60)));
        RangeLib.alignDown(5, -60);
    }

    function testFuzz_alignDown_isFloorMultiple(
        int24 tick,
        int24 spacing
    ) public pure {
        spacing = int24(bound(spacing, 1, 16_383));
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        int24 a = RangeLib.alignDown(tick, spacing);
        assertEq(a % spacing, 0);
        assertLe(a, tick);
        assertGt(int256(a) + int256(spacing), int256(tick)); // greatest multiple not above tick
    }

    // ─── centredRange ────────────────────────────────────────────────────────────────────────────

    function test_centredRange_atSpacingBoundary() public pure {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(120);
        (int24 lower, int24 upper) = RangeLib.centredRange(sqrtP, 60, 120);
        assertEq(lower, 0);
        assertEq(upper, 240);
    }

    function test_centredRange_justBelowBoundary_alignsDown() public pure {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(119);
        (int24 lower, int24 upper) = RangeLib.centredRange(sqrtP, 60, 120);
        assertEq(lower, -60);
        assertEq(upper, 180);
    }

    function test_centredRange_negativeTick() public pure {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(-1);
        (int24 lower, int24 upper) = RangeLib.centredRange(sqrtP, 60, 60);
        assertEq(lower, -120);
        assertEq(upper, 0);
    }

    function test_centredRange_atMinPrice_clampsToUsableTicks() public pure {
        (int24 lower, int24 upper) = RangeLib.centredRange(TickMath.MIN_SQRT_PRICE, 60, 120);
        assertEq(lower, TickMath.minUsableTick(60));
        assertGt(upper, lower);
        assertEq(upper, TickMath.minUsableTick(60) + 120);
    }

    function test_centredRange_atMaxPrice_clampsToUsableTicks() public pure {
        (int24 lower, int24 upper) = RangeLib.centredRange(TickMath.MAX_SQRT_PRICE - 1, 60, 120);
        assertEq(upper, TickMath.maxUsableTick(60));
        assertEq(lower, TickMath.maxUsableTick(60) - 120);
    }

    function test_centredRange_halfWidthWiderThanSpan_coversWholeSpan() public pure {
        (int24 lower, int24 upper) = RangeLib.centredRange(TickMath.getSqrtPriceAtTick(0), 60, 8_000_000);
        assertEq(lower, TickMath.minUsableTick(60));
        assertEq(upper, TickMath.maxUsableTick(60));
    }

    function test_centredRange_zeroHalfWidth_reverts() public {
        vm.expectRevert(RangeLib.ZeroHalfWidth.selector);
        RangeLib.centredRange(TickMath.getSqrtPriceAtTick(0), 60, 0);
    }

    function testFuzz_centredRange_alwaysValidAlignedContainingCentre(
        uint160 sqrtP,
        uint8 spacingIdx,
        uint8 halfMul
    ) public pure {
        sqrtP = uint160(bound(sqrtP, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        int24[4] memory spacings = [int24(1), 10, 60, 200];
        int24 spacing = spacings[spacingIdx % 4];
        uint24 half = uint24(spacing) * uint24(bound(halfMul, 1, 200));

        (int24 lower, int24 upper) = RangeLib.centredRange(sqrtP, spacing, half);

        assertLt(lower, upper);
        assertEq(lower % spacing, 0);
        assertEq(upper % spacing, 0);
        assertGe(lower, TickMath.minUsableTick(spacing));
        assertLe(upper, TickMath.maxUsableTick(spacing));
        assertLe(uint256(int256(upper) - int256(lower)), 2 * uint256(half));
    }

    // ─── validateRange ───────────────────────────────────────────────────────────────────────────

    function test_validateRange_valid_doesNotRevert() public pure {
        RangeLib.validateRange(-120, 120, 60, 120, 4000);
        RangeLib.validateRange(0, 120, 60, 120, 120); // exactly min == max == width
    }

    function test_validateRange_inverted_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickRange.selector, int24(60), int24(60)));
        RangeLib.validateRange(60, 60, 60, 60, 4000);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickRange.selector, int24(120), int24(60)));
        RangeLib.validateRange(120, 60, 60, 60, 4000);
    }

    function test_validateRange_outsideTickMath_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickRange.selector, int24(-887_273), int24(0)));
        RangeLib.validateRange(-887_273, 0, 1, 1, type(uint24).max);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickRange.selector, int24(0), int24(887_273)));
        RangeLib.validateRange(0, 887_273, 1, 1, type(uint24).max);
    }

    function test_validateRange_unaligned_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.TickNotAligned.selector, int24(-59), int24(60)));
        RangeLib.validateRange(-59, 60, 60, 60, 4000);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.TickNotAligned.selector, int24(61), int24(60)));
        RangeLib.validateRange(0, 61, 60, 60, 4000);
    }

    function test_validateRange_widthOutOfBounds_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.RangeWidthOutOfBounds.selector, 60, 120, 4000));
        RangeLib.validateRange(0, 60, 60, 120, 4000);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.RangeWidthOutOfBounds.selector, 4020, 120, 4000));
        RangeLib.validateRange(0, 4020, 60, 120, 4000);
    }

    // ─── containsTick ────────────────────────────────────────────────────────────────────────────

    function test_containsTick_halfOpenInterval() public pure {
        assertTrue(RangeLib.containsTick(-60, 60, -60));
        assertTrue(RangeLib.containsTick(-60, 60, 59));
        assertFalse(RangeLib.containsTick(-60, 60, 60));
        assertFalse(RangeLib.containsTick(-60, 60, -61));
    }

    // ─── track (ACCOUNTING.md §10) ───────────────────────────────────────────────────────────────

    function test_track_enteringRange_clearsOutOfRangeSince() public pure {
        RangeTracking memory s = RangeTracking(false, 100, 90, 0);
        s = RangeLib.track(s, 0, 200, -60, 60);
        assertTrue(s.inRange);
        assertEq(s.outOfRangeSince, 0);
        assertEq(s.lastUpdate, 200);
        assertEq(s.cumulativeInRangeSeconds, 0); // time before this update was out of range
    }

    function test_track_stayingInRange_accruesSeconds() public pure {
        RangeTracking memory s = RangeTracking(true, 100, 0, 5);
        s = RangeLib.track(s, 10, 160, -60, 60);
        assertTrue(s.inRange);
        assertEq(s.cumulativeInRangeSeconds, 65);
        assertEq(s.lastUpdate, 160);
    }

    function test_track_leavingRange_accruesThenMarksOutOfRangeSince() public pure {
        RangeTracking memory s = RangeTracking(true, 100, 0, 0);
        s = RangeLib.track(s, 60, 150, -60, 60); // 60 is outside [-60, 60)
        assertFalse(s.inRange);
        assertEq(s.cumulativeInRangeSeconds, 50);
        assertEq(s.outOfRangeSince, 150);
    }

    function test_track_stayingOut_keepsOriginalOutOfRangeSince() public pure {
        RangeTracking memory s = RangeTracking(false, 100, 90, 7);
        s = RangeLib.track(s, 500, 400, -60, 60);
        assertFalse(s.inRange);
        assertEq(s.outOfRangeSince, 90);
        assertEq(s.cumulativeInRangeSeconds, 7);
        assertEq(s.lastUpdate, 400);
    }

    function test_track_firstUpdateWhileOutOfRange_startsOutOfRangeClock() public pure {
        // Zero-initialised state: not in range, outOfRangeSince == 0. Without the init rule a keeper would see
        // "out of range since the epoch" and be eligible immediately.
        RangeTracking memory s;
        s = RangeLib.track(s, 500, 1000, -60, 60);
        assertFalse(s.inRange);
        assertEq(s.outOfRangeSince, 1000);
    }

    function test_track_nowBeforeLastUpdate_reverts() public {
        RangeTracking memory s = RangeTracking(true, 100, 0, 0);
        vm.expectRevert(); // checked uint64 subtraction underflows
        RangeLib.track(s, 0, 99, -60, 60);
    }

    function test_accrued_inRange_includesOpenInterval() public pure {
        RangeTracking memory s = RangeTracking(true, 100, 0, 5);
        (bool inRange, uint64 outSince, uint64 secs) = RangeLib.accrued(s, 130);
        assertTrue(inRange);
        assertEq(outSince, 0);
        assertEq(secs, 35);
    }

    function test_accrued_outOfRange_doesNotAccrue() public pure {
        RangeTracking memory s = RangeTracking(false, 100, 90, 5);
        (bool inRange, uint64 outSince, uint64 secs) = RangeLib.accrued(s, 500);
        assertFalse(inRange);
        assertEq(outSince, 90);
        assertEq(secs, 5);
    }

    function testFuzz_track_cumulativeNeverDecreases(
        uint64 t0,
        uint32 d1,
        uint32 d2,
        int24 tick1,
        int24 tick2
    ) public pure {
        t0 = uint64(bound(t0, 1, type(uint32).max));
        tick1 = int24(bound(tick1, -600, 600));
        tick2 = int24(bound(tick2, -600, 600));
        RangeTracking memory s;
        s = RangeLib.track(s, tick1, t0, -60, 60);
        uint64 c1 = s.cumulativeInRangeSeconds;
        s = RangeLib.track(s, tick2, t0 + d1, -60, 60);
        uint64 c2 = s.cumulativeInRangeSeconds;
        s = RangeLib.track(s, tick1, t0 + d1 + d2, -60, 60);
        assertLe(c1, c2);
        assertLe(c2, s.cumulativeInRangeSeconds);
        assertLe(s.cumulativeInRangeSeconds, uint64(d1) + uint64(d2));
        assertEq(s.outOfRangeSince == 0, s.inRange);
    }

    /// @dev External wrapper so a fuzz test can observe whether `validateRange` reverts.
    function validate(
        int24 lower,
        int24 upper,
        int24 spacing,
        uint24 minW,
        uint24 maxW
    ) external pure {
        RangeLib.validateRange(lower, upper, spacing, minW, maxW);
    }

    function testFuzz_validateRange_acceptsExactlyTheValidRanges(
        int24 lower,
        int24 upper,
        uint8 spacingIdx,
        uint24 minW,
        uint24 maxW
    ) public view {
        int24[4] memory spacings = [int24(1), 10, 60, 200];
        int24 spacing = spacings[spacingIdx % 4];
        lower = int24(bound(lower, TickMath.MIN_TICK - 5, TickMath.MAX_TICK + 5));
        upper = int24(bound(upper, TickMath.MIN_TICK - 5, TickMath.MAX_TICK + 5));
        minW = uint24(bound(minW, 0, 5000));
        maxW = uint24(bound(maxW, 0, 2_000_000));

        bool valid = lower < upper && lower >= TickMath.MIN_TICK && upper <= TickMath.MAX_TICK && lower % spacing == 0
            && upper % spacing == 0;
        if (valid) {
            uint256 width = uint256(int256(upper) - int256(lower));
            valid = width >= minW && width <= maxW;
        }
        try this.validate(lower, upper, spacing, minW, maxW) {
            assertTrue(valid);
        } catch {
            assertFalse(valid);
        }
    }

    function testFuzz_containsTick_matchesDefinition(
        int24 lower,
        int24 upper,
        int24 tick
    ) public pure {
        assertEq(RangeLib.containsTick(lower, upper, tick), lower <= tick && tick < upper);
    }

    function testFuzz_accrued_agreesWithTrackAtSameMembership(
        uint32 last,
        uint32 dt,
        uint32 stored
    ) public pure {
        RangeTracking memory s = RangeTracking(true, last, 0, stored);
        uint64 nowTs = uint64(last) + dt;
        (bool inRange, uint64 outSince, uint64 secs) = RangeLib.accrued(s, nowTs);
        RangeTracking memory t = RangeLib.track(s, 0, nowTs, -60, 60); // tick 0 stays in range
        assertEq(inRange, t.inRange);
        assertEq(outSince, t.outOfRangeSince);
        assertEq(secs, t.cumulativeInRangeSeconds);
    }

    // ─── balancingSwap (ADR-032) ─────────────────────────────────────────────────────────────────

    uint160 internal constant P1 = 2 ** 96;

    function test_balancingSwap_allToken1_sellsAboutHalf() public pure {
        (bool zeroForOne, uint256 amountIn) = RangeLib.balancingSwap(P1, -120, 120, 0, 1000e18);
        assertFalse(zeroForOne);
        assertApproxEqRel(amountIn, 500e18, 0.01e18);
    }

    function test_balancingSwap_allToken0_sellsAboutHalf() public pure {
        (bool zeroForOne, uint256 amountIn) = RangeLib.balancingSwap(P1, -120, 120, 1000e18, 0);
        assertTrue(zeroForOne);
        assertApproxEqRel(amountIn, 500e18, 0.01e18);
    }

    function test_balancingSwap_balanced_isZero() public pure {
        (, uint256 amountIn) = RangeLib.balancingSwap(P1, -120, 120, 500e18, 500e18);
        assertLe(amountIn, 1e16, "at most dust from the rounding of the target");
    }

    function test_balancingSwap_rangeAbovePrice_sellsAllToken1() public pure {
        (bool zeroForOne, uint256 amountIn) = RangeLib.balancingSwap(P1, 60, 240, 7e18, 1000e18);
        assertFalse(zeroForOne);
        assertEq(amountIn, 1000e18);
    }

    function test_balancingSwap_rangeBelowPrice_sellsAllToken0() public pure {
        (bool zeroForOne, uint256 amountIn) = RangeLib.balancingSwap(P1, -240, -60, 1000e18, 7e18);
        assertTrue(zeroForOne);
        assertEq(amountIn, 1000e18);
    }

    function test_balancingSwap_emptyInventory_isZero() public pure {
        (, uint256 amountIn) = RangeLib.balancingSwap(P1, -120, 120, 0, 0);
        assertEq(amountIn, 0);
    }

    /// @dev After the swap at the oracle price (no fee), what is left unused when the range is filled is a vanishing share of
    ///      the benchmark's value, for any range, price inside it and starting inventory.
    function testFuzz_balancingSwap_leavesOnlyDustUnused(
        int24 centreTick,
        uint8 widthSteps,
        uint8 offsetPct,
        uint96 idle0,
        uint96 idle1
    ) public pure {
        centreTick = int24(bound(int256(centreTick), -60_000, 60_000));
        int24 half = int24(int256(bound(uint256(widthSteps), 1, 100))) * 60;
        int24 lower = RangeLib.alignDown(centreTick, 60) - half;
        int24 upper = RangeLib.alignDown(centreTick, 60) + half;
        // A price strictly inside the range.
        int24 priceTick = lower + 60 + int24(int256(bound(uint256(offsetPct), 0, 100))) * (2 * half - 120) / 100;
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(priceTick);
        uint256 a0 = bound(uint256(idle0), 1e15, 1e24);
        uint256 a1 = bound(uint256(idle1), 1e15, 1e24);

        (bool zeroForOne, uint256 amountIn) = RangeLib.balancingSwap(sqrtP, lower, upper, a0, a1);
        uint256 w = PriceMath.valueInQuote(a0, a1, sqrtP);
        if (amountIn != 0) {
            if (zeroForOne) {
                uint256 out = PriceMath.valueInQuote(amountIn, 0, sqrtP);
                a0 -= amountIn;
                a1 += out;
            } else {
                uint256 out = PriceMath.oracleQuote(amountIn, false, sqrtP);
                a1 -= amountIn;
                a0 += out;
            }
        }
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), a0, a1
        );
        (uint256 u0, uint256 u1) = PositionValuation.amountsAt(sqrtP, lower, upper, liq);
        uint256 used = PriceMath.valueInQuote(u0, u1, sqrtP);
        uint256 unused = w > used ? w - used : 0;
        assertLe(unused, w / 10_000 + 1e6, "at most 0.01% of the value is left unused, plus rounding dust");
    }
}
