// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {CuratorInfo, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-11, escrow escape (SECURITY.md): take the fee right after a lucky period, before the next period reveals losses.
///         Mitigation: fees are escrowed one full period and clawed first (ACCOUNTING.md §6.1). This is Example 3 through
///         real settlements.
contract T11EscrowEscapeTest is HoldfastFixture {
    function setUp() public {
        _setUpSeededWithBondAndReference(50e18);
    }

    function _winningPeriod(
        int24 toTick
    ) internal returns (PeriodRecord memory) {
        _moveMarketTo(TickMath.getSqrtPriceAtTick(toTick));
        return _closePeriod();
    }

    function _losingPeriod() internal returns (PeriodRecord memory) {
        _chop(12, 15e18);
        return _closePeriod();
    }

    function test_T11_aFeeEarnedNowCannotBeTakenNow() public {
        PeriodRecord memory r = _winningPeriod(-513);
        assertGt(r.feeQuote, 0);
        vm.prank(curator);
        vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
        vault.claimCuratorFees();
        assertGt(lens.curatorInfo().escrowQuote, 0, "it sits in escrow, a claim of the pool, not payable");
    }

    function test_T11_theNextPeriodsLossClawsTheEscrowBeforeItCanVest() public {
        PeriodRecord memory r0 = _winningPeriod(-513);
        PeriodRecord memory r1 = _losingPeriod();
        uint256 loss = uint256(-r1.gradeQuote);
        uint256 expected = loss < r0.feeQuote ? loss : r0.feeQuote;
        assertEq(r1.coverEscrowQuote, expected, "Example 3: the unvested fee pays first");
        CuratorInfo memory c = lens.curatorInfo();
        if (loss >= r0.feeQuote) {
            assertEq(c.payable0 + c.payable1, 0, "nothing was left to vest or claim");
            vm.prank(curator);
            vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
            vault.claimCuratorFees();
        }
    }

    function test_T11_onlyWhatSurvivesAFullPeriodIsEverPayable() public {
        PeriodRecord memory r0 = _winningPeriod(-513);
        _winningPeriod(-250); // price back up out of the narrow benchmark's range: not a loss: nothing is clawed, so the first fee vests now
        CuratorInfo memory c = lens.curatorInfo();
        assertGt(c.payable0 + c.payable1, 0);
        assertGt(r0.feeQuote, 0);
    }
}
