// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Grading} from "src/libraries/Grading.sol";

contract GradingTest is Test {
    // ─── impliedValueEnd / grade ─────────────────────────────────────────────────────────────────

    function test_impliedValueEnd_roundsUp() public pure {
        assertEq(Grading.impliedValueEnd(10, 2, 3), 15); // exact: 10 * 3 / 2
        assertEq(Grading.impliedValueEnd(10, 3, 1), 4); // 10 * 1 / 3 = 3.33 -> 4
    }

    function test_grade_positive() public pure {
        assertEq(Grading.grade(100, 120, 10, 10), 20);
    }

    function test_grade_negative() public pure {
        assertEq(Grading.grade(100, 90, 10, 10), -10);
    }

    function test_grade_zero_whenVaultEarnsBenchmarkReturn() public pure {
        assertEq(Grading.grade(100, 110, 10, 11), 0);
    }

    function test_grade_emptyBenchmark_isZero() public pure {
        assertEq(Grading.grade(100, 500, 0, 77), 0);
    }

    function test_grade_impliedRoundsUp_errsAgainstCurator() public pure {
        // implied = ceil(10 * 1 / 3) = 4; vault 3 -> grade -1 (an exact computation would give -0.33)
        assertEq(Grading.grade(10, 3, 3, 1), -1);
    }

    function test_grade_valueAboveInt256_reverts() public {
        vm.expectRevert(); // SafeCast overflow
        Grading.grade(1, type(uint256).max, 1, 1);
    }

    function testFuzz_grade_signMatchesComparison(
        uint96 v0,
        uint96 v1,
        uint96 b0,
        uint96 b1
    ) public pure {
        b0 = uint96(bound(b0, 1, type(uint96).max));
        int256 g = Grading.grade(v0, v1, b0, b1);
        uint256 implied = Grading.impliedValueEnd(v0, b0, b1);
        assertEq(g, int256(uint256(v1)) - int256(implied));
        // implied is the ceiling of v0*b1/b0
        assertGe(implied * b0, uint256(v0) * b1);
        if (implied > 0) assertLt((implied - 1) * b0, uint256(v0) * b1);
    }

    // ─── performanceFee ──────────────────────────────────────────────────────────────────────────

    function test_performanceFee_onlyOnPositiveGradeWhenLiable() public pure {
        assertEq(Grading.performanceFee(10_950_000, true, 2000), 2_190_000);
        assertEq(Grading.performanceFee(10_950_000, false, 2000), 0); // not liable
        assertEq(Grading.performanceFee(0, true, 2000), 0);
        assertEq(Grading.performanceFee(-5, true, 2000), 0);
    }

    function test_performanceFee_roundsDown() public pure {
        assertEq(Grading.performanceFee(7, true, 2000), 1); // 1.4 -> 1
        assertEq(Grading.performanceFee(4, true, 2000), 0); // 0.8 -> 0
    }

    function testFuzz_performanceFee_neverExceedsShareOfGrade(
        int128 g,
        bool liable,
        uint16 bps
    ) public pure {
        bps = uint16(bound(bps, 0, 3000));
        uint256 fee = Grading.performanceFee(g, liable, bps);
        if (g <= 0 || !liable) {
            assertEq(fee, 0);
        } else {
            assertLe(fee * 10_000, uint256(uint128(g)) * bps);
        }
    }

    // ─── skillCover ──────────────────────────────────────────────────────────────────────────────

    function test_skillCover_escrowFirstThenBond() public pure {
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(-100, 30, 50, true, 10_000);
        assertEq(e, 30);
        assertEq(b, 50); // loss - escrow = 70 > bond 50
        assertEq(u, 20);
    }

    function test_skillCover_escrowCoversAll_bondUntouched() public pure {
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(-10, 30, 50, true, 10_000);
        assertEq(e, 10);
        assertEq(b, 0);
        assertEq(u, 0);
    }

    function test_skillCover_bondCapBindsPerPeriodDraw() public pure {
        // cap 25% of a 100 bond -> at most 25 per period
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(-60, 0, 100, true, 2500);
        assertEq(e, 0);
        assertEq(b, 25);
        assertEq(u, 35);
    }

    function test_skillCover_capRoundsUp_neverExceedsBond() public pure {
        (, uint256 b,) = Grading.skillCover(-1000, 0, 7, true, 5000); // ceil(3.5) = 4
        assertEq(b, 4);
        (, b,) = Grading.skillCover(-1000, 0, 7, true, 10_000);
        assertEq(b, 7);
    }

    function test_skillCover_capAboveBase_isBoundedByBond() public pure {
        (, uint256 b, uint256 u) = Grading.skillCover(-1000, 0, 7, true, 20_000);
        assertEq(b, 7); // a cap above 100% can never draw more than the bond holds
        assertEq(u, 993);
    }

    function test_skillCover_notLiable_isZero() public pure {
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(-100, 30, 50, false, 10_000);
        assertEq(e, 0);
        assertEq(b, 0);
        assertEq(u, 0);
    }

    function test_skillCover_nonNegativeGrade_isZero() public pure {
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(0, 30, 50, true, 10_000);
        assertEq(e + b + u, 0);
        (e, b, u) = Grading.skillCover(5, 30, 50, true, 10_000);
        assertEq(e + b + u, 0);
    }

    function testFuzz_skillCover_partitionsLossAndRespectsBounds(
        int128 g,
        uint96 ePrev,
        uint96 bond,
        bool liable,
        uint16 capBps
    ) public pure {
        capBps = uint16(bound(capBps, 1000, 10_000));
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(g, ePrev, bond, liable, capBps);
        if (g >= 0 || !liable) {
            assertEq(e + b + u, 0);
            return;
        }
        uint256 loss = uint256(-int256(g));
        assertEq(e + b + u, loss); // exact partition
        assertLe(e, ePrev);
        assertLe(b, bond);
        assertEq(e, loss < ePrev ? loss : ePrev); // escrow is exhausted first
    }
}
