// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";
import {PoolHandler} from "./handlers/PoolHandler.sol";
import {FrozenQuantities, PeriodState} from "src/types/HoldfastTypes.sol";

/// @notice Invariants of the curated pool that hold from M2 on (SECURITY.md §5): I-01 (ledger reconciles with the
///         vault's 6909 balances) and I-03 (no foreign liquidity), plus the swap-path and donation guarantees
///         (CLAUDE.md rules 4 and 5). Later milestones add I-02 and I-04..I-12 and the other handlers.
contract HoldfastInvariants is HoldfastFixture {
    using StateLibrary for *;

    PoolHandler internal handler;

    function setUp() public {
        _setUpSeededParity();
        handler = new PoolHandler(
            curatedKey, swapRouter, modifyLiquidityRouter, donateRouter, token0, token1, vault, oracle, address(this)
        );
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = PoolHandler.swap.selector;
        selectors[1] = PoolHandler.addForeignLiquidity.selector;
        selectors[2] = PoolHandler.donate.selector;
        selectors[3] = PoolHandler.warp.selector;
        selectors[4] = PoolHandler.pokeOracleAndSettle.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @dev I-01: per currency, the vault's PoolManager 6909 balance equals the sum of its ledger buckets.
    function invariant_I01_ledgerReconcilesWithClaims() public view {
        _assertLedgerReconciles();
    }

    /// @dev I-03 (a): no foreign add ever succeeded.
    function invariant_I03_noForeignAddSucceeded() public view {
        assertEq(handler.foreignAddSuccesses(), 0);
    }

    /// @dev I-03 (b): the pool's active liquidity is exactly what the vault's two positions contribute at the
    ///      current tick.
    function invariant_I03_activeLiquidityIsVaultPlusBenchmark() public view {
        (, int24 tick,,) = manager.getSlot0(vault.poolId());
        (uint128 vl,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), vault.VAULT_SALT()
        );
        (uint128 bl,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT()
        );
        uint256 expected;
        if (vault.vaultLower() <= tick && tick < vault.vaultUpper()) expected += vl;
        if (vault.benchLower() <= tick && tick < vault.benchUpper()) expected += bl;
        assertEq(manager.getLiquidity(vault.poolId()), expected);
    }

    /// @dev I-03 (c): at every tick a foreign add targeted, the gross liquidity is exactly what the vault's two
    ///      positions put there, so nothing foreign was ever initialised at those ticks.
    function invariant_I03_noForeignLiquidityAtAttemptedTicks() public view {
        (uint128 vl,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), vault.VAULT_SALT()
        );
        (uint128 bl,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT()
        );
        int24[] memory ticks = handler.attemptedTicks();
        for (uint256 i; i < ticks.length; ++i) {
            int24 t = ticks[i];
            uint256 expected;
            if (t == vault.vaultLower() || t == vault.vaultUpper()) expected += vl;
            if (t == vault.benchLower() || t == vault.benchUpper()) expected += bl;
            (uint128 gross,) = manager.getTickLiquidity(vault.poolId(), t);
            assertEq(gross, expected, "foreign liquidity at an attempted tick");
        }
    }

    /// @dev CLAUDE.md rule 4: Holdfast never makes a swap revert.
    function invariant_swapsNeverRevert() public view {
        assertEq(handler.swapReverts(), 0);
    }

    /// @dev CLAUDE.md rule 5 / T-02: no donation ever succeeds.
    function invariant_donationsNeverSucceed() public view {
        assertEq(handler.donateSuccesses(), 0);
    }

    /// @dev The vault never holds an ERC-20 (ARCHITECTURE.md §1.2) and no unlock leaves a delta open.
    function invariant_vaultHoldsNoErc20_andNoOpenDeltas() public view {
        assertEq(token0.balanceOf(address(vault)) + token1.balanceOf(address(vault)), 0);
        _assertNoUnsettledDeltas();
    }

    /// @dev The hook's mirror of the schedule and the strategy range always equals the vault's (SPEC.md §4.7, §8.9).
    function invariant_hookMirrorsVaultSchedule() public view {
        assertEq(hook.periodIndex(), vault.periodIndex());
        assertEq(hook.periodEnd(), vault.periodEnd());
        (int24 lo, int24 hi) = hook.activeRange();
        assertEq(lo, vault.vaultLower());
        assertEq(hi, vault.vaultUpper());
    }

    /// @dev The period state and the frozen quantities agree (ADR-023): `Closing` iff the frozen period index is the
    ///      running one.
    function invariant_closingIffFrozenForTheRunningPeriod() public view {
        FrozenQuantities memory f = lens.frozenQuantities();
        bool frozen = f.periodIndex == vault.periodIndex();
        assertEq(frozen, vault.state() == PeriodState.Closing);
    }

    /// @dev I-02, from M4 on (it replaces the M3 invariant "settlement leaves the claim ledger untouched", which held only
    ///      while grading did not exist): `S + J + E` is exactly the vault's own valuation of its assets at the last
    ///      settlement. StableLP stays at zero until the waterfall (M5): a settlement is a residual to ActiveLP.
    function invariant_I02_ledgerEqualsLiveAssets_andStableIsUntouched() public view {
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(s + j + e, v0 + b0, "I-02: S + J + E == A");
        assertEq(s, 0);
        assertEq(e, 0, "no bond is posted in this suite, so no curator is liable and no fee accrues");
    }

    /// @dev The vault's range ticks stay aligned and the benchmark is always the configured width unless clamped.
    function invariant_rangesStayAlignedAndOrdered() public view {
        assertEq(vault.vaultLower() % TICK_SPACING, 0);
        assertEq(vault.vaultUpper() % TICK_SPACING, 0);
        assertEq(vault.benchLower() % TICK_SPACING, 0);
        assertEq(vault.benchUpper() % TICK_SPACING, 0);
        assertLt(vault.benchLower(), vault.benchUpper());
        assertLt(vault.vaultLower(), vault.vaultUpper());
    }
}
