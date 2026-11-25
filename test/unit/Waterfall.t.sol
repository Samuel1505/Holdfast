// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Waterfall} from "src/libraries/Waterfall.sol";

contract WaterfallTest is Test {
    uint256 internal constant YEAR = 365 days;

    // ─── coupon ──────────────────────────────────────────────────────────────────────────────────

    function test_coupon_annualised_roundsDown() public pure {
        assertEq(Waterfall.coupon(800e6, 500, YEAR), 40e6); // 5% for a full year
        assertEq(Waterfall.coupon(800e6, 500, YEAR / 10), 4_000_000); // 0.5%
        assertEq(Waterfall.coupon(800e6, 500, YEAR / 100), 400_000); // 0.05%
        assertEq(Waterfall.coupon(1, 500, 1), 0); // dust rounds down
        assertEq(Waterfall.coupon(0, 500, YEAR), 0);
        assertEq(Waterfall.coupon(800e6, 0, YEAR), 0);
    }

    // ─── allocate: gains ─────────────────────────────────────────────────────────────────────────

    function test_allocate_gainBelowCoupon_allToStable() public pure {
        // coupon over a year on 800 at 5% = 40; gain only 10
        (uint256 s1, uint256 j1) = Waterfall.allocate(1010, 800, 200, 500, YEAR);
        assertEq(s1, 810);
        assertEq(j1, 200);
    }

    function test_allocate_gainAboveCoupon_residualToActive() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(1100e6 / 1e6 * 1e6, 800e6, 200e6, 500, YEAR);
        // G = 100e6, coupon = 40e6 -> S1 = 840e6, J1 = 260e6
        assertEq(s1, 840e6);
        assertEq(j1, 260e6);
    }

    function test_allocate_zeroPnl_unchanged() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(1000, 800, 200, 500, YEAR);
        assertEq(s1, 800);
        assertEq(j1, 200);
    }

    // ─── allocate: losses ────────────────────────────────────────────────────────────────────────

    function test_allocate_lossBelowActive_activeAbsorbsAll() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(958, 800, 200, 500, YEAR);
        assertEq(s1, 800);
        assertEq(j1, 158);
    }

    function test_allocate_lossEqualToActive_activeWipedStableIntact() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(800, 800, 200, 500, YEAR);
        assertEq(s1, 800);
        assertEq(j1, 0);
    }

    function test_allocate_lossAboveActive_stableAbsorbsRemainder() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(750, 800, 200, 500, YEAR);
        assertEq(s1, 750);
        assertEq(j1, 0);
    }

    function test_allocate_totalLoss_bothZero() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(0, 800, 200, 500, YEAR);
        assertEq(s1, 0);
        assertEq(j1, 0);
    }

    // ─── allocate: empty tranches ────────────────────────────────────────────────────────────────

    function test_allocate_noActive_gainGoesStableThenResidual() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(1100, 1000, 0, 500, YEAR); // coupon 50, G = 100
        assertEq(s1, 1050);
        assertEq(j1, 50);
    }

    function test_allocate_noActive_lossHitsStable() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(900, 1000, 0, 500, YEAR);
        assertEq(s1, 900);
        assertEq(j1, 0);
    }

    function test_allocate_noStable_allToActive() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(1234, 0, 1000, 500, YEAR);
        assertEq(s1, 0);
        assertEq(j1, 1234);
    }

    function test_allocate_noDepositors_residualIsActive() public pure {
        (uint256 s1, uint256 j1) = Waterfall.allocate(42, 0, 0, 500, YEAR);
        assertEq(s1, 0);
        assertEq(j1, 42);
    }

    function testFuzz_allocate_exactnessAndOrdering(
        uint96 d1,
        uint96 s0,
        uint96 j0,
        uint16 targetBps,
        uint32 elapsed
    ) public pure {
        targetBps = uint16(bound(targetBps, 0, 2000));
        (uint256 s1, uint256 j1) = Waterfall.allocate(d1, s0, j0, targetBps, elapsed);

        assertEq(s1 + j1, d1); // exact, zero dust: J is the residual
        uint256 start = uint256(s0) + j0;
        if (d1 >= start) {
            // gain: StableLP never decreases and never exceeds its coupon; ActiveLP never loses principal
            assertGe(s1, s0);
            assertLe(s1 - s0, Waterfall.coupon(s0, targetBps, elapsed));
            assertGe(j1, j0);
        } else {
            uint256 loss = start - d1;
            if (loss <= j0) assertEq(s1, s0); // I-04: StableLP absorbs last
            else assertEq(j1, 0);
            assertLe(s1, s0);
        }
    }

    // ─── reconcile (ACCOUNTING.md §9.2) ──────────────────────────────────────────────────────────

    function test_reconcile_activeIsResidual() public pure {
        (uint256 s, uint256 j, uint256 cut) = Waterfall.reconcile(1000, 800, 50);
        assertEq(s, 800);
        assertEq(j, 150);
        assertEq(cut, 0);
    }

    function test_reconcile_exactFit_activeIsZero() public pure {
        (uint256 s, uint256 j, uint256 cut) = Waterfall.reconcile(850, 800, 50);
        assertEq(s, 800);
        assertEq(j, 0);
        assertEq(cut, 0);
    }

    function test_reconcile_shortfall_reducesStable() public pure {
        (uint256 s, uint256 j, uint256 cut) = Waterfall.reconcile(840, 800, 50);
        assertEq(s, 790);
        assertEq(j, 0);
        assertEq(cut, 10);
    }

    function test_reconcile_shortfallLargerThanStable_clampsAtStable() public pure {
        (uint256 s, uint256 j, uint256 cut) = Waterfall.reconcile(10, 20, 50);
        assertEq(s, 0);
        assertEq(j, 0);
        assertEq(cut, 20);
    }

    function testFuzz_reconcile_neverCreatesValue(
        uint96 aLive,
        uint96 sIn,
        uint96 eNew
    ) public pure {
        (uint256 s, uint256 j, uint256 cut) = Waterfall.reconcile(aLive, sIn, eNew);
        assertLe(s, sIn);
        assertEq(s + cut, sIn);
        assertLe(s + j + eNew, uint256(aLive) > uint256(sIn) + eNew ? uint256(aLive) : uint256(sIn) + eNew);
        if (uint256(aLive) >= uint256(sIn) + eNew) assertEq(s + j + eNew, aLive);
    }

    function testFuzz_coupon_isFlooredExactAndMonotone(
        uint96 s0,
        uint16 bps,
        uint32 elapsed,
        uint32 extra
    ) public pure {
        bps = uint16(bound(bps, 0, 2000));
        uint256 c = Waterfall.coupon(s0, bps, elapsed);
        assertLe(c * 10_000 * YEAR, uint256(s0) * bps * elapsed); // floored
        assertGt((c + 1) * 10_000 * YEAR, uint256(s0) * bps * elapsed); // and tight
        assertLe(c, Waterfall.coupon(s0, bps, uint256(elapsed) + extra)); // monotone in time
    }
}
