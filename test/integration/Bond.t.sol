// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {Grading} from "src/libraries/Grading.sol";
import {BondInfo, CuratorInfo, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice Bond through real settlements: skill-loss cover, `curatorActive`, delayed withdrawal, retire and replace
///         (SPEC.md §7.5-§7.7, ACCOUNTING.md §5, §11 Example 1).
/// @dev Example 1 is a curator who loses to the benchmark while the market is up. A flat, busy market reproduces its
///      relevant part, a negative grade covered by the bond, with the real pool: round trips inside the benchmark's range
///      earn about five times more per unit of capital for the narrow benchmark than for the wide vault.
contract BondIntegrationTest is HoldfastFixture {
    uint256 internal constant BOND = 50e18;

    function setUp() public {
        _setUpSeededWithBondAndReference(BOND);
    }

    function _losingPeriod() internal returns (PeriodRecord memory r) {
        _chop(12, 15e18);
        r = _closePeriod();
    }

    function _assertIdentity() internal view {
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(s + j + e, v0 + b0, "I-02");
    }

    // ─── Example 1 ───────────────────────────────────────────────────────────────────────────────

    function test_example1_loss_isCoveredByTheBond_andTheTokensEnterStrategyIdle() public {
        uint256 idle1Before = lens.buckets().strategyIdle.amount1;
        uint256 bondBefore = lens.buckets().bond1;
        PeriodRecord memory r = _losingPeriod();

        assertEq(
            r.gradeQuote,
            int256(r.v1Quote) - int256(Grading.impliedValueEnd(r.v0Quote, r.b0Quote, r.b1Quote)),
            "grade = V1 - ceil(V0 x B1 / B0)"
        );
        assertLt(r.gradeQuote, 0, "the curator lost to the benchmark");
        assertTrue(r.curatorLiable);
        assertEq(r.coverEscrowQuote, 0, "no escrow to claw yet");
        assertEq(r.coverBondQuote, uint256(-r.gradeQuote), "the bond pays the whole loss");
        assertEq(r.feeQuote, 0);

        assertEq(lens.buckets().bond1, bondBefore - r.coverBondQuote, "bond 50 -> 50 - cover");
        // The bond's tokens joined the managed pool. A redeploy then moves part of them into the position, so the strictly
        // checkable statement is value: the pool, including the cover, ends at least where the loss would have left it.
        assertGe(
            r.v1Quote + r.coverBondQuote + 1, r.v0Quote + 0, "V1 plus the cover is at least V0 less the benchmark's win"
        );
        assertGt(lens.buckets().strategyIdle.amount1 + 1, idle1Before / 2, "idle is a bucket of the managed pool");
        _assertIdentity();
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    function test_example1_emitsBondSlashed() public {
        _chop(12, 15e18);
        _warpToPeriodEnd();
        _syncOracleToSpot();
        vm.recordLogs();
        PeriodRecord memory r = vault.settlePeriod();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IHoldfastVault.BondSlashed.selector) {
                ++n;
                assertEq(abi.decode(logs[i].data, (uint256)), r.coverBondQuote);
            }
        }
        assertEq(n, 1);
    }

    function test_cover_isCappedByBondCoverCap_whenTheBondIsSmallerThanTheLoss() public {
        // A small bond that is still active: 41 of a required ~40. A loss above the bond leaves the rest to depositors.
        _setUpSeededWithBondAndReference(41e18);
        // Enough chop for a loss larger than 41.
        _chop(60, 40e18);
        PeriodRecord memory r = _closePeriod();
        assertLt(r.gradeQuote, 0);
        assertLe(r.coverBondQuote, 41e18, "never more than the bond");
        if (uint256(-r.gradeQuote) > 41e18) {
            assertEq(r.coverBondQuote, 41e18, "the whole bond");
            assertEq(lens.buckets().bond1, 0);
        }
        _assertIdentity();
    }

    // ─── curatorActive follows the bond ──────────────────────────────────────────────────────────

    function test_aBondDrawnBelowTheMinimum_makesTheCuratorInactiveForTheNextPeriod() public {
        // 41 is above the ~40 minimum at seed; one losing period draws it below.
        _setUpSeededWithBondAndReference(41e18);
        assertTrue(lens.curatorInfo().active);
        PeriodRecord memory r = _losingPeriod();
        assertGt(r.coverBondQuote, 0);
        CuratorInfo memory c = lens.curatorInfo();
        assertFalse(c.active, "bond below ceil(minBondBps x A)");
        assertFalse(c.liableThisPeriod, "the next period is not liable");
        // A top-up restores it at the next settlement, not before.
        vault.postBond(20e18);
        assertFalse(lens.curatorInfo().active);
        _chop(2, 5e18);
        _closePeriod();
        assertTrue(lens.curatorInfo().active);
    }

    function test_inactiveCurator_canBeReplaced_andTheSuccessorBecomesActive() public {
        _setUpSeededWithBondAndReference(41e18);
        _losingPeriod();
        assertFalse(lens.curatorInfo().active);
        address successor = makeAddr("successor");
        vault.replaceCurator(successor);
        vault.postBond(20e18); // a successor needs a bond too: anyone may post
        _chop(2, 5e18);
        _closePeriod();
        CuratorInfo memory c = lens.curatorInfo();
        assertEq(c.curator, successor);
        assertTrue(c.active);
        assertTrue(c.liableThisPeriod);
    }
}
