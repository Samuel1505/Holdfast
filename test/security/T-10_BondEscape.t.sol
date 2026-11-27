// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {BondInfo, CuratorInfo, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-10, bond escape (SECURITY.md): the curator withdraws the bond right before a losing period settles, or retires
///         mid-period. Mitigation: withdrawals are delayed by `bondUnlockPeriods` settlements, liability is fixed at period
///         open (ACCOUNTING.md §4.1), and losses during the delay are deducted first (SPEC.md §7.5).
contract T10BondEscapeTest is HoldfastFixture {
    uint256 internal constant BOND = 50e18;

    function setUp() public {
        _setUpSeededWithBondAndReference(BOND);
    }

    function _losingPeriod() internal returns (PeriodRecord memory r) {
        _chop(12, 15e18);
        r = _closePeriod();
    }

    /// @dev The test named in SECURITY.md: retire mid-period, then lose, and the bond still pays.
    function test_T10_retireMidPeriodThenLose_bondStillPays() public {
        vm.prank(curator);
        vault.retire();
        assertFalse(lens.curatorInfo().active, "inactive at once for future periods");

        PeriodRecord memory r = _losingPeriod();
        assertTrue(r.curatorLiable, "liability was fixed when the period opened");
        assertLt(r.gradeQuote, 0);
        assertEq(r.coverBondQuote, uint256(-r.gradeQuote), "the bond pays");
        assertEq(lens.buckets().bond1, BOND - r.coverBondQuote);
    }

    function test_T10_retiredCuratorOwesNothingForLaterPeriods_butCannotTakeTheBondEarly() public {
        vm.startPrank(curator);
        vault.retire();
        vault.requestBondWithdrawal(BOND);
        vm.stopPrank();
        PeriodRecord memory r0 = _losingPeriod(); // still liable: covered
        assertGt(r0.coverBondQuote, 0);
        PeriodRecord memory r1 = _losingPeriod(); // opened inactive: no liability
        assertFalse(r1.curatorLiable);
        assertEq(r1.coverBondQuote, 0);
        // Two settlements have run, so the delay is over, and what is paid is what is left after the cover.
        uint256 bondLeft = lens.buckets().bond1;
        assertEq(bondLeft, BOND - r0.coverBondQuote);
        uint256 before_ = token1.balanceOf(curator);
        vm.prank(curator);
        vault.executeBondWithdrawal();
        assertEq(token1.balanceOf(curator) - before_, bondLeft, "the request is paid down to what remains");
        assertEq(lens.buckets().bond1, 0);
    }

    /// @dev Withdraw "right before a losing period settles": the request cannot execute until after `bondUnlockPeriods`
    ///      settlements, so the losing settlement always finds the full bond; and the payout is net of the loss.
    function test_T10_requestBeforeALosingPeriod_cannotBeExecutedBeforeTheDelay_andPaysNetOfTheLoss() public {
        // Request 8 of the 50, leaving 42 above the ~40 minimum.
        vm.prank(curator);
        vault.requestBondWithdrawal(8e18);

        PeriodRecord memory r = _losingPeriod();
        assertEq(r.coverBondQuote, uint256(-r.gradeQuote), "the losing period found the whole bond");

        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.BondWithdrawalNotReady.selector, uint64(2)));
        vault.executeBondWithdrawal();

        _chop(1, 5e18);
        _closePeriod();
        uint256 bondNow = lens.buckets().bond1;
        uint256 required = lens.bondInfo().requiredBond1;
        uint256 expected = bondNow > required ? bondNow - required : 0;
        if (expected > 8e18) expected = 8e18;
        uint256 before_ = token1.balanceOf(curator);
        vm.prank(curator);
        vault.executeBondWithdrawal();
        assertEq(token1.balanceOf(curator) - before_, expected, "paid net of the loss, never below the minimum");
        assertLe(expected, 8e18);
        assertGe(lens.buckets().bond1, expected == 0 ? 0 : required, "the active curator keeps the minimum");
    }

    function test_T10_aSecondRequestCannotStackOnAPendingOne() public {
        vm.startPrank(curator);
        vault.requestBondWithdrawal(1e18);
        vm.expectRevert(IHoldfastVault.BondWithdrawalPending.selector);
        vault.requestBondWithdrawal(1e18);
    }
}
