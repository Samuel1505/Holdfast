// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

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
}
