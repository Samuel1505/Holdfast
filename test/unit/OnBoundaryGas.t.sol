// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice `onBoundary` gas against the hook's budget (ADR-023, ADR-027, ADR-030). Kept apart from the functional
///         freeze tests because coverage instrumentation inflates gas, so `make coverage` excludes this file (as it
///         does `LibraryGas.t.sol` and `DeploymentGas.t.sol`).
contract OnBoundaryGasTest is HoldfastFixture {
    /// @dev Slot of `_frozen` in `HoldfastVault` (`forge inspect HoldfastVault storage-layout`); the functional test
    ///      `test_seed_primesEveryFrozenSlotNonZero_andLeavesThemInvalid` fails loudly if the layout moves.
    uint256 internal constant FROZEN_SLOT = 23;

    function setUp() public {
        _setUpSeededParity();
    }

    /// @dev T-20 relies on `onBoundary` staying far below the forwarded gas: assert half the hook's limit.
    function test_onBoundary_gasBelowHalfLimit_firstPeriod() public {
        _swapExactIn(true, 30e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vm.prank(address(hook));
        vault.onBoundary();
        Vm.Gas memory g = vm.lastCallGas();
        assertLt(g.gasTotalUsed, hook.BOUNDARY_GAS_LIMIT() / 2, "onBoundary < BOUNDARY_GAS_LIMIT / 2");
        assertLt(g.gasTotalUsed, 150_000, "ADR-027 target");
    }

    /// @dev Period 1, after a fee-less period 0: several slots flip from zero to non-zero, so this is dearer than the
    ///      typical case but still under the hard ceiling (ADR-030).
    function test_onBoundary_gasBelowHalfLimit_afterAFeelessPeriod() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();
        _swapExactIn(false, 30e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vm.prank(address(hook));
        vault.onBoundary();
        assertLt(vm.lastCallGas().gasTotalUsed, hook.BOUNDARY_GAS_LIMIT() / 2);
    }

    /// @dev Absolute worst case: every frozen slot reads as zero, so each of the eight writes is a 22.1k zero-to-nonzero
    ///      write (a slot whose fields are all legitimately zero can fall back to zero between freezes). The limit is
    ///      sized from this figure (ADR-030), so the `/ 2` assertion is the one that matters.
    function test_onBoundary_gasBelowHalfLimit_worstCaseAllSlotsZero() public {
        _swapExactIn(true, 30e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        for (uint256 i; i < 8; ++i) {
            vm.store(address(vault), bytes32(FROZEN_SLOT + i), bytes32(0));
        }
        vm.prank(address(hook));
        vault.onBoundary();
        assertLt(vm.lastCallGas().gasTotalUsed, hook.BOUNDARY_GAS_LIMIT() / 2);
    }
}
