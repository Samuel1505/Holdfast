// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {FlowBucket} from "src/interfaces/IHoldfastFlows.sol";
import {HoldfastCurator} from "src/HoldfastCurator.sol";
import {PairAmounts, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-22, the curator contract and the vault disagree about the bond, the escrow or the vested balance (SECURITY.md,
///         ADR-034, invariant I-13).
///
/// The vault is the only holder of assets; `HoldfastCurator` only keeps books of them. Whenever assets move, the book computes
/// the amount and the vault moves it, and the vault then re-validates `S + J + E == A` and I-13 before the transaction can
/// commit. These tests corrupt the book (or the vault's ledger) directly in storage and require every asset-moving function to
/// refuse. They are the mutation oracle for `HoldfastVault._reconcileBooks`: with the check removed, each one fails.
contract T22CuratorBookDesyncTest is HoldfastFixture {
    // Storage slots of `HoldfastCurator` (`forge inspect HoldfastCurator storage-layout`) and of the vault's ledger.
    uint256 internal constant BOOK_BOND1 = 5;
    uint256 internal constant BOOK_ESCROW = 6;
    uint256 internal constant VAULT_LEDGER_STABLE = 13;

    function setUp() public {
        _setUpSeededWithBondAndReference(50e18);
    }

    function _bump(
        address target,
        uint256 slot,
        uint256 by
    ) internal {
        vm.store(target, bytes32(slot), bytes32(uint256(vm.load(target, bytes32(slot))) + by));
    }

    function _winningPeriod(
        int24 toTick
    ) internal returns (PeriodRecord memory) {
        _moveMarketTo(TickMath.getSqrtPriceAtTick(toTick));
        return _closePeriod();
    }

    // ─── I-13 holds through every flow ───────────────────────────────────────────────────────────

    function test_I13_holdsThroughPost_request_settle_vest_claim_withdraw() public {
        book.postBond(5e18);
        _assertBooks();
        vm.prank(curator);
        book.requestBondWithdrawal(5e18);
        _assertBooks();
        _winningPeriod(-513); // fee accrues to escrow
        _assertBooks();
        _winningPeriod(-250); // escrow vests to the payable balance
        _assertBooks();
        book.claimCuratorFees();
        _assertBooks();
        vm.prank(curator);
        book.executeBondWithdrawal();
        _assertBooks();
    }

    function test_I13_holdsThroughASkillLossCoveredByTheBond() public {
        _chop(12, 15e18);
        PeriodRecord memory r = _closePeriod(); // a losing period: the bond covers
        assertGt(r.coverBondQuote, 0);
        _assertBooks();
        _chop(12, 15e18);
        _closePeriod(); // and a second one, now with the bond lowered
        _assertBooks();
    }

    /// @dev I-13: the book's bond, escrow and vested balance equal the vault's buckets, exactly.
    function _assertBooks() internal view {
        (,,,, uint256 bond1, uint256 escrow, PairAmounts memory vested) = book.snapshot();
        assertEq(bond1, lens.buckets().bond1, "I-13: bond");
        (,, uint256 e,,) = lens.ledger();
        assertEq(escrow, e, "I-13: escrow");
        assertEq(vested.amount0, lens.buckets().curatorPayable.amount0, "I-13: vested0");
        assertEq(vested.amount1, lens.buckets().curatorPayable.amount1, "I-13: vested1");
        assertTrue(book.reconciles(bond1, e, vested.amount0, vested.amount1));
    }

    // ─── a desynchronised book blocks every asset-moving function ────────────────────────────────

    function test_postBond_refusesWhenTheBookDisagreesOnTheBond() public {
        _bump(address(book), BOOK_BOND1, 1);
        vm.expectRevert(IHoldfastVault.BooksMismatch.selector);
        book.postBond(1e18);
    }

    function test_executeBondWithdrawal_refusesWhenTheBookDisagreesOnTheBond() public {
        vm.prank(curator);
        book.requestBondWithdrawal(5e18);
        _chop(2, 5e18);
        _closePeriod();
        _chop(2, 5e18);
        _closePeriod();
        _bump(address(book), BOOK_BOND1, 1);
        vm.prank(curator);
        vm.expectRevert(IHoldfastVault.BooksMismatch.selector);
        book.executeBondWithdrawal();
    }

    function test_claimCuratorFees_refusesWhenTheBookDisagreesOnTheEscrow() public {
        _winningPeriod(-513);
        _winningPeriod(-250);
        // (A larger vested balance in the book would stop earlier, when the PoolManager refuses to burn a claim the vault does
        // not hold; the escrow book is what only the re-validation can catch.)
        _bump(address(book), BOOK_ESCROW, 1);
        vm.expectRevert(IHoldfastVault.BooksMismatch.selector);
        book.claimCuratorFees();
    }

    function test_settlePeriod_refusesWhenTheBookDisagreesOnTheBond() public {
        _bump(address(book), BOOK_BOND1, 1);
        _chop(2, 5e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vm.expectRevert(IHoldfastVault.BooksMismatch.selector);
        vault.settlePeriod();
    }

    // ─── the accounting identity is re-validated too ─────────────────────────────────────────────

    function test_postBond_refusesWhenSJEAreNotEqualToA() public {
        _bump(address(vault), VAULT_LEDGER_STABLE, 1);
        vm.expectRevert(IHoldfastVault.SettlementIdentityViolated.selector);
        book.postBond(1e18);
    }

    // ─── the book is non-custodial and only the vault may drive it ───────────────────────────────

    function test_onlyTheVaultMayDriveTheBook() public {
        vm.expectRevert(abi.encodeWithSelector(HoldfastCurator.NotVault.selector, address(this)));
        book.recordSeed(1);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.NotBook.selector, address(this)));
        vault.payFromBucket(FlowBucket.Bond, address(this), 0, 1);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.NotBook.selector, address(this)));
        vault.pullDeposit(address(this), FlowBucket.Bond, 0, 1);
    }

    function test_theBookHoldsNoAssets_andItsVaultIsFixed() public {
        _winningPeriod(-513);
        _winningPeriod(-250);
        book.claimCuratorFees();
        assertEq(book.VAULT(), address(vault));
        assertEq(address(vault.curatorBook()), address(book));
        assertEq(token0.balanceOf(address(book)) + token1.balanceOf(address(book)), 0, "no ERC-20");
        assertEq(manager.balanceOf(address(book), currency0Id()), 0, "no ERC-6909 claim");
        assertEq(manager.balanceOf(address(book), currency1Id()), 0, "no ERC-6909 claim");
    }
}
