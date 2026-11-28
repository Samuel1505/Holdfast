// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PairAmounts} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";
import {PoolHandler} from "./handlers/PoolHandler.sol";
import {CuratorHandler} from "./handlers/CuratorHandler.sol";

/// @notice M4 invariants (SECURITY.md §4): I-02 (`S + J + E == A` after every settlement, exactly), I-05 (value enters the
///         curator's buckets only through positive-grade settlements) and I-06 (the bond only decreases by skill-loss cover or
///         a delayed withdrawal), under random traders, time, bond posts, requests, executions, retirements, replacements and
///         claims. I-01 is re-checked with the bond in play.
contract CuratorInvariants is HoldfastFixture {
    PoolHandler internal pool;
    CuratorHandler internal curatorHandler;

    function setUp() public {
        _setUpSeededWithBondAndReference(50e18);
        pool = new PoolHandler(
            curatedKey, swapRouter, modifyLiquidityRouter, donateRouter, token0, token1, vault, oracle, address(this)
        );
        curatorHandler = new CuratorHandler(vault, lens, manager, oracle, token1, address(this), curator);
        targetContract(address(pool));
        targetContract(address(curatorHandler));
        bytes4[] memory poolSelectors = new bytes4[](2);
        poolSelectors[0] = PoolHandler.swap.selector;
        poolSelectors[1] = PoolHandler.warp.selector;
        targetSelector(FuzzSelector({addr: address(pool), selectors: poolSelectors}));
        bytes4[] memory curatorSelectors = new bytes4[](7);
        curatorSelectors[0] = CuratorHandler.postBond.selector;
        curatorSelectors[1] = CuratorHandler.requestWithdrawal.selector;
        curatorSelectors[2] = CuratorHandler.executeWithdrawal.selector;
        curatorSelectors[3] = CuratorHandler.retire.selector;
        curatorSelectors[4] = CuratorHandler.replace.selector;
        curatorSelectors[5] = CuratorHandler.claimFees.selector;
        curatorSelectors[6] = CuratorHandler.settle.selector;
        targetSelector(FuzzSelector({addr: address(curatorHandler), selectors: curatorSelectors}));
    }

    /// @dev I-02: the ledger conserves value against the vault's own valuation at the last settlement, exactly.
    function invariant_I02_ledgerEqualsLiveAssets() public view {
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = lens.ledger();
        assertEq(s + j + e, v0 + b0, "I-02: S + J + E == A");
    }

    /// @dev Until the waterfall (M5) StableLP is untouched; a settlement is only ever a residual to ActiveLP.
    function invariant_stableClaimIsZeroUntilTheWaterfall() public view {
        (uint256 s,,,,) = lens.ledger();
        assertEq(s, 0);
    }

    /// @dev I-06 (a): the bond only fell by the cover a settlement reported.
    function invariant_I06_bondOnlyFallsByCover() public view {
        assertEq(curatorHandler.bondMovedWithoutCover(), 0);
    }

    /// @dev I-06 (b): an execution never pays early, never pays more than requested, and moves the bond by what it pays.
    function invariant_I06_bondOnlyLeavesByAMaturedWithdrawal() public view {
        assertEq(curatorHandler.badExecutions(), 0);
    }

    /// @dev I-05: a fee accrues only from a positive grade of a liable curator, and the escrow is exactly that fee.
    function invariant_I05_escrowOnlyFromPositiveGrades() public view {
        assertEq(curatorHandler.feeWithoutPositiveGrade(), 0);
        assertEq(curatorHandler.escrowNotTheFee(), 0);
    }

    /// @dev I-05: vested balance grows only when there was escrow to vest.
    function invariant_I05_payableOnlyFromVestedEscrow() public view {
        assertEq(curatorHandler.payableWithoutEscrow(), 0);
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

    /// @dev I-01 with the bond and the vested bucket in play, and the vault holds no ERC-20.
    function invariant_I01_ledgerReconcilesWithClaims() public view {
        _assertLedgerReconciles();
        assertEq(token0.balanceOf(address(vault)) + token1.balanceOf(address(vault)), 0);
    }
}
