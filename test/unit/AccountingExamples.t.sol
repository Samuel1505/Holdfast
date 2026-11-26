// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {EpochMath} from "src/libraries/EpochMath.sol";
import {Grading} from "src/libraries/Grading.sol";
import {Waterfall} from "src/libraries/Waterfall.sol";

/// @title AccountingExamplesTest
/// @notice ACCOUNTING.md §11 Examples 1–6 with the document's numbers verbatim. Values are scaled by 1e6
///         ("micro quote") so every figure in the document is an exact integer: 3.99 -> 3_990_000.
/// @dev Common parameters (§11): performanceFeeBps = 2000, coupon = 0.05% of S0 over the period
///      (seniorTargetBps = 500, elapsed = YEAR / 100), minJuniorBps = 2000, bond = 30.
contract AccountingExamplesTest is Test {
    uint256 internal constant U = 1e6;
    uint256 internal constant FEE_BPS = 2000;
    uint256 internal constant SENIOR_TARGET_BPS = 500;
    uint256 internal constant ELAPSED = 31_536_000 / 100; // 5% a year over YEAR/100: coupon = S0 * 0.0005
    uint256 internal constant MIN_JUNIOR_BPS = 2000;
    uint256 internal constant BOND = 30 * U;

    function test_example1_curatorLosesToBenchmark_marketUp() public pure {
        uint256 s0 = 800 * U;
        uint256 j0 = 200 * U;
        uint256 v0 = 999 * U;
        uint256 b0 = 1 * U;
        uint256 b1 = 1_010_000; // 1.01
        uint256 v1 = 1005 * U;

        assertEq(Grading.impliedValueEnd(v0, b0, b1), 1_008_990_000); // 1008.99
        int256 g = Grading.grade(v0, v1, b0, b1);
        assertEq(g, -3_990_000); // -3.99

        (uint256 coverEscrow, uint256 coverBond, uint256 uncovered) = Grading.skillCover(g, 0, BOND, true, 10_000);
        assertEq(coverEscrow, 0);
        assertEq(coverBond, 3_990_000);
        assertEq(uncovered, 0);
        assertEq(BOND - coverBond, 26_010_000); // bond 30 -> 26.01
        assertEq(Grading.performanceFee(g, true, FEE_BPS), 0);

        uint256 a1 = v1 + b1;
        assertEq(a1, 1_006_010_000);
        uint256 d1 = a1 + coverBond;
        assertEq(d1, 1010 * U);

        (uint256 s1, uint256 j1) = Waterfall.allocate(d1, s0, j0, SENIOR_TARGET_BPS, ELAPSED);
        assertEq(s1, 800_400_000); // 800.40 (coupon 0.40)
        assertEq(j1, 209_600_000); // 209.60
        assertEq(s1 + j1, a1 + coverBond); // S1 + J1 + E == A1 + coverBond
    }

    function test_example2_curatorBeatsBenchmark_marketDown() public pure {
        uint256 s0 = 800 * U;
        uint256 j0 = 200 * U;
        uint256 v0 = 999 * U;
        uint256 b0 = 1 * U;
        uint256 b1 = 950_000; // 0.95
        uint256 v1 = 960 * U;

        assertEq(Grading.impliedValueEnd(v0, b0, b1), 949_050_000); // 949.05
        int256 g = Grading.grade(v0, v1, b0, b1);
        assertEq(g, 10_950_000); // +10.95

        uint256 fee = Grading.performanceFee(g, true, FEE_BPS);
        assertEq(fee, 2_190_000); // 2.19 -> E_new

        uint256 a1 = v1 + b1;
        assertEq(a1, 960_950_000);
        uint256 d1 = a1 - fee;
        assertEq(d1, 958_760_000); // 958.76

        (uint256 s1, uint256 j1) = Waterfall.allocate(d1, s0, j0, SENIOR_TARGET_BPS, ELAPSED);
        assertEq(s1, 800 * U); // StableLP untouched
        assertEq(j1, 158_760_000); // 158.76
        assertEq(s1 + j1 + fee, a1);
    }

    function test_example3_clawbackNextPeriod() public pure {
        uint256 ePrev = 2_190_000;
        int256 g = -5 * int256(U);

        (uint256 coverEscrow, uint256 coverBond, uint256 uncovered) = Grading.skillCover(g, ePrev, BOND, true, 10_000);
        assertEq(coverEscrow, 2_190_000);
        assertEq(coverBond, 2_810_000);
        assertEq(uncovered, 0);
        assertEq(ePrev - coverEscrow, 0); // E_vest
        assertEq(Grading.performanceFee(g, true, FEE_BPS), 0); // E_new
    }

    function test_example4_crashDeeperThanActiveLP() public pure {
        uint256 s0 = 800 * U;
        uint256 j0 = 200 * U;
        uint256 d1 = s0 + j0 - 250 * U; // G = -250

        (uint256 s1, uint256 j1) = Waterfall.allocate(d1, s0, j0, SENIOR_TARGET_BPS, ELAPSED);
        assertEq(j1, 0);
        assertEq(s1, 750 * U);

        // StableLP deposits are closed (J/(S+J) = 0 < 20%): nothing fills.
        (uint256 fillS, uint256 fillRatio) = EpochMath.fillStable(100 * U, s1, j1, 0, MIN_JUNIOR_BPS);
        assertEq(fillS, 0);
        assertEq(fillRatio, 0);
        // ActiveLP can be recapitalised: a wiped J (claim 0) still prices shares (ADR-022).
        assertGt(EpochMath.sharesFor(100 * U, j1, 100 * U, 1e6), 0);
    }

    function test_example5_minJuniorRatioOnDeposits() public pure {
        (uint256 fillS, uint256 fillRatio) = EpochMath.fillStable(400 * U, 800 * U, 200 * U, 50 * U, MIN_JUNIOR_BPS);
        assertEq(fillS, 200 * U);
        assertEq(fillRatio, 0.5e18);
        // 200 refunded in kind, pro-rata: a depositor of 40 gets 20 refunded.
        assertEq(EpochMath.refundAmount(40 * U, fillRatio), 20 * U);
        assertEq(EpochMath.userFilledValue(40 * U, fillRatio), 20 * U);
    }

    function test_example6_replayCaseAsGrade() public pure {
        // Per $100 over one week (docs/REPLAY.md): depositor -3.19 after a 15% fee (13.08 * 15% = 1.96);
        // untouched +3.05. In micro quote: V0 = B0 = 100, B1 = 103.05, V1 = 100 - 3.19 + 1.96.
        uint256 v0 = 100 * U;
        uint256 b0 = 100 * U;
        uint256 b1 = 103_050_000;
        uint256 v1 = 98_770_000;

        int256 g = Grading.grade(v0, v1, b0, b1);
        assertEq(g, -4_280_000); // -4.28
        assertEq(Grading.performanceFee(g, true, FEE_BPS), 0);
        (, uint256 coverBond,) = Grading.skillCover(g, 0, 2 * U, true, 10_000);
        assertEq(coverBond, 2 * U); // a 2% bond is fully drawn; the remainder falls on depositors
    }
}
