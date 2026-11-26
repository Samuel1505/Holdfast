// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {FrozenQuantities, PeriodState} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice The hook's boundary trigger in `beforeSwap` (SPEC.md §4.5, ADR-006, ADR-017, ADR-023).
contract HoldfastHookBoundaryTest is HoldfastFixture {
    function setUp() public {
        _setUpSeededParity();
        _syncOracleToSpot();
    }

    function test_swapBeforePeriodEnd_doesNotFire() public {
        vm.warp(vault.periodEnd() - 1);
        _swapExactIn(true, 1e15);
        assertFalse(hook.boundaryFired());
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
    }

    function test_firstSwapAtPeriodEnd_firesOnce_andFreezes() public {
        _warpToPeriodEnd();
        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.PeriodFrozen(0, uint64(block.timestamp), _spot());
        _swapExactIn(true, 1e15);

        assertTrue(hook.boundaryFired());
        assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
        FrozenQuantities memory f = vault.frozenQuantities();
        assertEq(f.periodIndex, 0);
        assertEq(f.frozenAt, block.timestamp);
    }

    function test_secondSwap_doesNotRefire() public {
        _warpToPeriodEnd();
        _swapExactIn(true, 1e15);
        uint64 frozenAt = vault.frozenQuantities().frozenAt;
        vm.warp(block.timestamp + 50);
        vm.recordLogs();
        _swapExactIn(false, 1e15);
        assertEq(vault.frozenQuantities().frozenAt, frozenAt, "freeze time is the first swap's");
        assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
    }

    /// @dev ADR-017: settlement re-arms the trigger for the next period.
    function test_settlement_rearmsTheBoundaryForTheNextPeriod() public {
        _warpToPeriodEnd();
        _swapExactIn(true, 1e15);
        assertTrue(hook.boundaryFired());
        _syncOracleToSpot();
        vault.settlePeriod();
        assertFalse(hook.boundaryFired());

        _warpToPeriodEnd();
        _syncOracleToSpot();
        _swapExactIn(false, 1e15);
        assertTrue(hook.boundaryFired());
        assertEq(vault.frozenQuantities().periodIndex, 1);
    }

    function test_swap_whenOracleDown_stillSucceeds_andFreezesWithZeroPrice() public {
        _warpToPeriodEnd();
        oracle.setUnavailable(true);
        _swapExactIn(true, 1e15);
        assertEq(vault.frozenQuantities().frozenPrice, 0);
        assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
    }

    function test_swapAfterSeveralPeriodsOfSilence_freezesTheOpenPeriodOnce() public {
        vm.warp(vault.periodEnd() + 5 * 3600);
        _swapExactIn(true, 1e15);
        assertEq(vault.frozenQuantities().periodIndex, 0);
        assertEq(vault.frozenQuantities().frozenAt, block.timestamp);
    }

    function test_hookConstants_areSizedFromMeasuredGas() public view {
        // ADR-027/ADR-030: BOUNDARY_GAS_LIMIT is 2x the measured worst-case onBoundary gas (about 220k), rounded up.
        assertEq(hook.BOUNDARY_GAS_LIMIT(), BOUNDARY_GAS_LIMIT_EXPECTED);
        assertEq(hook.BOUNDARY_GAS_RESERVE(), BOUNDARY_GAS_RESERVE_EXPECTED);
    }

    uint256 internal constant BOUNDARY_GAS_LIMIT_EXPECTED = 450_000;
    uint256 internal constant BOUNDARY_GAS_RESERVE_EXPECTED = 100_000;
}
