// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {BpsMath} from "src/libraries/BpsMath.sol";

contract BpsMathTest is Test {
    function test_bps_constant_isTenThousand() public pure {
        assertEq(BpsMath.BPS, 10_000);
    }

    function test_mulBpsDown_exactAndRoundsDown() public pure {
        assertEq(BpsMath.mulBpsDown(10_000, 2000), 2000); // exact
        assertEq(BpsMath.mulBpsDown(7, 5000), 3); // 3.5 -> 3
        assertEq(BpsMath.mulBpsDown(0, 5000), 0);
        assertEq(BpsMath.mulBpsDown(123, 0), 0);
    }

    function test_mulBpsUp_exactAndRoundsUp() public pure {
        assertEq(BpsMath.mulBpsUp(10_000, 2000), 2000); // exact
        assertEq(BpsMath.mulBpsUp(7, 5000), 4); // 3.5 -> 4
        assertEq(BpsMath.mulBpsUp(1, 1), 1); // any non-zero product rounds up to 1
        assertEq(BpsMath.mulBpsUp(0, 5000), 0);
    }

    function test_mulBps_aboveBase_isAllowed() public pure {
        assertEq(BpsMath.mulBpsDown(100, 20_000), 200);
    }

    function test_ratioBpsUp_roundsUp() public pure {
        assertEq(BpsMath.ratioBpsUp(1, 3), 3334); // 3333.33 -> 3334
        assertEq(BpsMath.ratioBpsUp(1, 1), 10_000);
        assertEq(BpsMath.ratioBpsUp(0, 7), 0);
    }

    function test_ratioBpsUp_zeroDenominator_reverts() public {
        vm.expectRevert(BpsMath.ZeroDenominator.selector);
        BpsMath.ratioBpsUp(1, 0);
    }

    function test_complementBps_values() public pure {
        assertEq(BpsMath.complementBps(0), 10_000);
        assertEq(BpsMath.complementBps(30), 9970);
        assertEq(BpsMath.complementBps(10_000), 0);
    }

    function test_complementBps_aboveBase_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(BpsMath.BpsAboveBase.selector, 10_001));
        BpsMath.complementBps(10_001);
    }

    function testFuzz_mulBps_downNeverExceedsUp_gapAtMostOne(
        uint128 amount,
        uint16 bps
    ) public pure {
        uint256 down = BpsMath.mulBpsDown(amount, bps);
        uint256 up = BpsMath.mulBpsUp(amount, bps);
        assertLe(down, up);
        assertLe(up - down, 1);
        assertEq(down, FullMath.mulDiv(amount, bps, 10_000));
    }

    function testFuzz_mulBpsDown_atBase_isIdentity(
        uint256 amount
    ) public pure {
        assertEq(BpsMath.mulBpsDown(amount, 10_000), amount);
        assertEq(BpsMath.mulBpsUp(amount, 10_000), amount);
    }

    function testFuzz_ratioBpsUp_coversExactRatio(
        uint128 numerator,
        uint128 denominator
    ) public pure {
        denominator = uint128(bound(denominator, 1, type(uint128).max));
        uint256 r = BpsMath.ratioBpsUp(numerator, denominator);
        // r * denominator >= numerator * BPS (rounded up) and (r - 1) * denominator < numerator * BPS
        assertGe(r * uint256(denominator), uint256(numerator) * 10_000);
        if (r > 0) assertLt((r - 1) * uint256(denominator), uint256(numerator) * 10_000);
    }

    function testFuzz_complementBps_sumsToBase(
        uint16 bps
    ) public pure {
        bps = uint16(bound(bps, 0, 10_000));
        assertEq(BpsMath.complementBps(bps) + bps, 10_000);
    }
}
