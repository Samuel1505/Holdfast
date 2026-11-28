// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {PairAmounts} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";
import {PeriodScenarioHandler} from "./handlers/PeriodScenarioHandler.sol";

/// @notice M4 close-out (ROADMAP.md M4, TESTING.md §7): the grading, escrow and bond-cover rules under settlements that really
///         grade. `CuratorInvariants` runs the whole surface at random and rarely sees a graded period, because its swap and
///         seat handlers keep pushing the price out of range or unseating the curator. This suite plays a bonded, stable seat
///         through losing, winning, passive and exhausted-bond periods, checks every settlement against its own record
///         (I-02, I-05, I-06, ACCOUNTING.md §4-§5) and prints how often each branch was taken (`make invariant-reach`).
contract GradingInvariants is HoldfastFixture {
    PeriodScenarioHandler internal scenario;

    /// @dev A bond of 50 against a minimum of about 40 (2% of A): losing periods eat the margin, so the inactive, not-liable
    ///      branch and the replace-and-rebond path are reached without any help.
    function _bond() internal pure virtual returns (uint256) {
        return 50e18;
    }

    /// @dev The minimum bond in bps of `A`.
    function _minBondBps() internal pure virtual returns (uint16) {
        return 200;
    }

    function setUp() public {
        _setUpSeededWithBondAndReference(_bond(), _minBondBps());
        scenario = new PeriodScenarioHandler(
            vault, lens, manager, oracle, swapRouter, curatedKey, referenceKey, token0, token1, address(this)
        );
        targetContract(address(scenario));
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = PeriodScenarioHandler.chopThenSettle.selector;
        selectors[1] = PeriodScenarioHandler.moveThenSettle.selector;
        selectors[2] = PeriodScenarioHandler.retireCurator.selector;
        selectors[3] = PeriodScenarioHandler.replaceAndRebond.selector;
        selectors[4] = PeriodScenarioHandler.heavyChopThenSettle.selector;
        targetSelector(FuzzSelector({addr: address(scenario), selectors: selectors}));
    }

    /// @dev A non-liable period is charged nothing, cover never exceeds the loss, a loss is covered in full unless escrow and
    ///      bond ran out, the bond moves only by the reported cover, and `S + J + E == A` after every graded settlement.
    function invariant_gradingAndCoverRules() public view {
        assertEq(scenario.violationNotLiableCharged(), 0, "a non-liable period paid cover or accrued a fee");
        assertEq(scenario.violationCoverWithoutLoss(), 0, "cover without a skill loss");
        assertEq(scenario.violationOverCovered(), 0, "cover above the skill loss");
        assertEq(scenario.violationUnderCovered(), 0, "a loss left uncovered with escrow or bond remaining");
        assertEq(scenario.violationBondDelta(), 0, "bond moved by other than the reported cover");
        assertEq(scenario.violationIdentity(), 0, "S + J + E != A after a graded settlement");
    }

    /// @dev I-01 and I-02 on the live state, with a bond, escrow and vested balance in play.
    function invariant_ledgerReconciles() public view {
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = lens.ledger();
        assertEq(s + j + e, v0 + b0, "I-02");
        _assertLedgerReconciles();
    }

    /// @dev I-13: the curator contract's books of the bond, the escrow and the vested balance equal the vault's buckets, exactly.
    function invariant_I13_curatorBooksReconcileWithTheVault() public view {
        (,,,, uint256 bond1, uint256 escrow, PairAmounts memory vested) = book.snapshot();
        assertEq(bond1, lens.buckets().bond1, "I-13: bond");
        (,, uint256 e,,) = lens.ledger();
        assertEq(escrow, e, "I-13: escrow");
        assertEq(vested.amount0, lens.buckets().curatorPayable.amount0, "I-13: vested0");
        assertEq(vested.amount1, lens.buckets().curatorPayable.amount1, "I-13: vested1");
    }

    /// @dev One line per run: the branches it reached. `make invariant-reach` sums them.
    function afterInvariant() public view {
        console.log("SETTLE_REVERTS %s", scenario.settleReverts());
        console.logBytes4(scenario.lastRevertSelector());
        console.log(
            "REACH settled=%s neg=%s pos=%s",
            scenario.reachSettled(),
            scenario.reachNegativeGrade(),
            scenario.reachPositiveGrade()
        );
        console.log(
            "REACH fee=%s notLiable=%s bondCover=%s",
            scenario.reachFeeAccrued(),
            scenario.reachNotLiable(),
            scenario.reachBondCover()
        );
        console.log(
            "REACH escrowCover=%s bondExhausted=%s vested=%s",
            scenario.reachEscrowCover(),
            scenario.reachBondExhausted(),
            scenario.reachEscrowVested()
        );
    }
}

/// @notice The same rules with a bond just above the minimum, so a heavy losing period is larger than the bond and the
///         exhausted-bond branch (cover capped at what the bond holds, the rest borne by depositors) is exercised. The
///         minimum is the lowest the parameters allow (0.5% of A, about 10), and the bond 11.
contract GradingInvariantsThinBond is GradingInvariants {
    function _bond() internal pure override returns (uint256) {
        return 11e18;
    }

    function _minBondBps() internal pure override returns (uint16) {
        return 50;
    }
}
