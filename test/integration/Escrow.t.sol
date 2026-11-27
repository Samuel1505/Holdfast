// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {Grading} from "src/libraries/Grading.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {CuratorInfo, LedgerBuckets, PairAmounts, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice Escrow through real settlements: accrue, claw, vest, claim (SPEC.md §7.6, ACCOUNTING.md §4.1, §5, §6.1, §11
///         Examples 2 and 3). The vault, the pool and the oracle are real; the market is moved with real swaps.
/// @dev The document's exact figures need a StableLP/ActiveLP split (M5/M6) and a hand-picked benchmark, so they are asserted
///      verbatim at the engine (`HoldfastSettlement.t.sol`). Here each assertion is the example's *relation* applied to the
///      record the settlement produced: `grade == V1 - ceil(V0 x B1 / B0)`, `fee == floor(grade x 20%)`,
///      `coverEscrow == min(E_prev, loss)`, `coverBond == loss - coverEscrow`, and `S + J + E == A` after every settlement.
contract EscrowIntegrationTest is HoldfastFixture {
    uint256 internal constant BOND = 50e18;

    function setUp() public {
        _setUpSeededWithBondAndReference(BOND);
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    /// @dev Ends the period after moving the market to `target` (spot, oracle and reference pool), as the hook would.
    function _periodAfterMove(
        uint160 target
    ) internal returns (PeriodRecord memory) {
        _moveMarketTo(target);
        return _closePeriod();
    }

    /// @dev I-02: `S + J + E == A_live` exactly, where the next period's `V0 + B0` is the live value at settlement.
    function _assertIdentity() internal view {
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(s + j + e, v0 + b0, "I-02: S + J + E == A");
    }

    function _assertGradeFormula(
        PeriodRecord memory r
    ) internal pure {
        assertEq(
            r.gradeQuote,
            int256(r.v1Quote) - int256(Grading.impliedValueEnd(r.v0Quote, r.b0Quote, r.b1Quote)),
            "grade = V1 - ceil(V0 x B1 / B0)"
        );
    }

    /// @dev A period the curator wins on a falling market (Example 2's shape): a wide vault range loses less than the narrow
    ///      benchmark, so the grade is positive although depositors lose.
    function _winningPeriod(
        int24 toTick
    ) internal returns (PeriodRecord memory r) {
        r = _periodAfterMove(TickMath.getSqrtPriceAtTick(toTick));
    }

    /// @dev A period the curator loses on a flat market (Example 3's shape): round trips inside the benchmark's range earn
    ///      about five times more per unit of capital for the narrow benchmark than for the wide vault.
    function _losingPeriod() internal returns (PeriodRecord memory r) {
        _chop(12, 15e18);
        r = _closePeriod();
    }

    // ─── Example 2: the curator beats the benchmark on a falling market ──────────────────────────

    function test_example2_positiveGrade_accruesFeeToEscrow_andNothingVests() public {
        PeriodRecord memory r = _winningPeriod(-513); // about -5%
        _assertGradeFormula(r);
        assertTrue(r.curatorLiable, "the curator was active at open");
        assertGt(r.gradeQuote, 0, "the curator beat the benchmark");
        assertEq(r.feeQuote, FullMath.mulDiv(uint256(r.gradeQuote), 2000, 10_000), "fee = floor(grade x 20%)");
        assertEq(r.coverEscrowQuote, 0);
        assertEq(r.coverBondQuote, 0);

        CuratorInfo memory c = lens.curatorInfo();
        assertEq(c.escrowQuote, r.feeQuote, "the fee is escrowed");
        assertEq(c.payable0 + c.payable1, 0, "and nothing is claimable yet");
        assertEq(r.escrowQuote, r.feeQuote);
        assertEq(lens.buckets().bond1, BOND, "the bond is untouched");
        _assertIdentity();
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    function test_example2_feeCannotBeClaimedInThePeriodItIsEarned() public {
        _winningPeriod(-513);
        vm.prank(curator);
        vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
        vault.claimCuratorFees();
    }

    function test_example2_emitsAccrual() public {
        _moveMarketTo(TickMath.getSqrtPriceAtTick(-513));
        vm.recordLogs();
        PeriodRecord memory r = _closePeriod();
        // CuratorFeeAccrued(periodIndex indexed, feeQuote)
        assertEq(_countEvent(IHoldfastVault.CuratorFeeAccrued.selector), 1);
        assertGt(r.feeQuote, 0);
    }

    // ─── Example 3: the next period loses and the escrow is clawed first ─────────────────────────

    function test_example3_lossClawsEscrowFirst_thenTheBond() public {
        PeriodRecord memory r0 = _winningPeriod(-513);
        uint256 ePrev = r0.feeQuote;
        assertGt(ePrev, 0);
        uint256 bondBefore = lens.buckets().bond1;

        PeriodRecord memory r1 = _losingPeriod();
        _assertGradeFormula(r1);
        assertLt(r1.gradeQuote, 0, "the curator lost to the benchmark");
        uint256 loss = uint256(-r1.gradeQuote);
        uint256 expectedEscrow = loss < ePrev ? loss : ePrev;
        assertEq(r1.coverEscrowQuote, expectedEscrow, "coverEscrow = min(E_prev, loss)");
        assertEq(r1.coverBondQuote, loss - expectedEscrow, "coverBond = loss - coverEscrow (bond is large enough)");
        assertEq(r1.feeQuote, 0);
        assertEq(lens.buckets().bond1, bondBefore - r1.coverBondQuote, "the bond fell by exactly the cover");
        assertEq(r1.escrowQuote, 0, "nothing left in escrow");
        CuratorInfo memory c = lens.curatorInfo();
        assertEq(c.escrowQuote, 0);
        if (loss >= ePrev) assertEq(c.payable0 + c.payable1, 0, "a fully clawed escrow vests nothing");
        _assertIdentity();
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    // ─── vesting: an unclawed escrow is paid in kind a period later ──────────────────────────────

    function test_vest_afterAGoodPeriodTheEscrowIsPaidInKind_andClaimable() public {
        PeriodRecord memory r0 = _winningPeriod(-513);
        uint256 ePrev = r0.feeQuote;
        // A second winning period: no claw, so the whole of E_prev vests.
        PeriodRecord memory r1 = _winningPeriod(-250);
        assertGt(r1.gradeQuote, 0);
        assertEq(r1.coverEscrowQuote, 0);

        CuratorInfo memory c = lens.curatorInfo();
        uint256 paidValue = PriceMath.valueInQuote(c.payable0, c.payable1, r1.sqrtPriceX96);
        assertGt(paidValue, 0, "something vested");
        // The fraction f applies to the live pool, which includes the (tiny) gap fees: the value is E_prev within 5%.
        assertApproxEqRel(paidValue, ePrev, 0.05e18, "the payout is worth E_prev");
        assertEq(c.escrowQuote, r1.feeQuote, "escrow now holds only the new fee");
        assertEq(lens.buckets().curatorPayable.amount0, c.payable0);
        assertEq(lens.buckets().curatorPayable.amount1, c.payable1);
        _assertIdentity();
        _assertLedgerReconciles();

        // Claim: callable by anyone, always paid to the curator, in kind; the bucket empties and the 6909 balance falls
        // with it (I-01).
        uint256 b0 = token0.balanceOf(curator);
        uint256 b1 = token1.balanceOf(curator);
        vm.prank(makeAddr("keeper"));
        vault.claimCuratorFees();
        assertEq(token0.balanceOf(curator) - b0, c.payable0);
        assertEq(token1.balanceOf(curator) - b1, c.payable1);
        assertEq(lens.curatorInfo().payable0 + lens.curatorInfo().payable1, 0);
        assertEq(lens.buckets().curatorPayable.amount0 + lens.buckets().curatorPayable.amount1, 0);
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
        assertEq(token0.balanceOf(address(vault)) + token1.balanceOf(address(vault)), 0);
    }

    // ─── a seat holding fee claims cannot change hands (ADR-033) ─────────────────────────────────

    function test_replace_isBlockedWhileTheSeatHoldsEscrow_thenOpensAfterItVestsAndIsClaimed() public {
        // Retire after a winning period: the escrow is outstanding and the curator is inactive.
        _winningPeriod(-513);
        vm.prank(curator);
        vault.retire();
        address successor = makeAddr("successor");
        vm.expectRevert(IHoldfastVault.CuratorFeesOutstanding.selector);
        vault.replaceCurator(successor);

        // The next settlement vests the escrow (the curator is inactive, so no loss can claw it): now vested balance blocks.
        _chop(2, 5e18);
        _closePeriod();
        CuratorInfo memory c = lens.curatorInfo();
        assertEq(c.escrowQuote, 0);
        assertGt(c.payable0 + c.payable1, 0);
        vm.expectRevert(IHoldfastVault.CuratorFeesOutstanding.selector);
        vault.replaceCurator(successor);

        // Anyone may flush it to the curator; then the seat is clear.
        vault.claimCuratorFees();
        vault.replaceCurator(successor);
        assertEq(lens.curatorInfo().curator, successor);
    }

    // ─── no liability, no fee ────────────────────────────────────────────────────────────────────

    function test_inactiveCurator_earnsNoFee_andPaysNoCover() public {
        // Same world with no bond: the curator is inactive, so the period is not liable.
        _setUpSeededWithBondAndReference(0);
        PeriodRecord memory r = _winningPeriod(-513);
        assertFalse(r.curatorLiable);
        assertGt(r.gradeQuote, 0, "the grade is recorded either way");
        assertEq(r.feeQuote, 0, "but passive mode earns no fee (ACCOUNTING.md 4.1)");
        _assertIdentity();
    }

    // ─── event counting ──────────────────────────────────────────────────────────────────────────

    function _countEvent(
        bytes32 selector
    ) internal view returns (uint256 n) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == selector) ++n;
        }
    }
}
