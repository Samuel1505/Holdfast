// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice Gas of the one-time deployment calls, recorded with `snapshotGasLastCall` into `snapshots/` so CI can
///         track regressions (CLAUDE.md §3). Each figure is the gas of the single external call, excluding the
///         21,000 base transaction cost. Excluded from coverage runs, whose instrumented gas would overwrite them.
contract DeploymentGasTest is HoldfastFixture {
    function test_gas_initialize() public {
        _deployProtocol(18, 18, 0);
        vault.initialize(2 ** 96);
        vm.snapshotGasLastCall("HoldfastVault", "initialize");
    }

    function test_gas_seed_parity() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vault.seed(1000e18, 1000e18);
        vm.snapshotGasLastCall("HoldfastVault", "seed");
    }

    function test_gas_bindVault() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        // `bindVault` ran in the fixture; measure it on a fresh hook.
        hook = _deployHook(address(0xBEEF));
        vm.prank(address(0xBEEF));
        hook.bindVault(address(vault));
        vm.snapshotGasLastCall("HoldfastHook", "bindVault");
    }

    /// @dev `onBoundary` as the hook calls it, typical case (fees accrued in the period).
    function test_gas_onBoundary() public {
        _setUpSeededParity();
        _swapExactIn(true, 30e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vm.prank(address(hook));
        vault.onBoundary();
        vm.snapshotGasLastCall("HoldfastVault", "onBoundary");
    }

    /// @dev `settlePeriod` on the no-op path: nothing traded during the period, the vault freezes itself, re-centres
    ///      the benchmark, redeploys, writes the record and opens the next period.
    function test_gas_settlePeriod_noop() public {
        _setUpSeededParity();
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vault.settlePeriod();
        vm.snapshotGasLastCall("HoldfastVault", "settlePeriod_noop");
    }

    /// @dev `settlePeriod` after the hook already froze at the first swap and fees accrued.
    function test_gas_settlePeriod_afterHookFreeze() public {
        _setUpSeededParity();
        _swapExactIn(true, 30e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        _swapExactIn(false, 1e15); // the hook freezes here
        vault.settlePeriod();
        vm.snapshotGasLastCall("HoldfastVault", "settlePeriod_afterHookFreeze");
    }

    /// @dev What the hook spends after the boundary call in a swap (`afterSwap`: one `slot0` read and one write),
    ///      the basis of `BOUNDARY_GAS_RESERVE`.
    function test_gas_afterSwap() public {
        _setUpSeededParity();
        vm.prank(address(manager));
        hook.afterSwap(
            address(this),
            curatedKey,
            SwapParams({zeroForOne: true, amountSpecified: -1, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            BalanceDelta.wrap(0),
            ""
        );
        vm.snapshotGasLastCall("HoldfastHook", "afterSwap");
        assertLt(vm.lastCallGas().gasTotalUsed, hook.BOUNDARY_GAS_RESERVE() / 2, "reserve has at least 2x headroom");
    }
}

