// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";

/// @notice One keeper pass (DEPLOYMENT.md §8): settles the period if its boundary has passed. Run it on a loop;
///         `SpotDeviationTooHigh` means retry next block. `keeperRebalance` is cut in this build (ADR-035).
///         `HOLDFAST_VAULT` and `KEEPER_PRIVATE_KEY` come from the environment.
contract Keeper is Script {
    function run() external {
        HoldfastVault vault = HoldfastVault(vm.envAddress("HOLDFAST_VAULT"));
        if (block.timestamp < vault.periodEnd()) {
            console2.log("period still open until", vault.periodEnd());
            return;
        }
        vm.startBroadcast(vm.envUint("KEEPER_PRIVATE_KEY"));
        vault.settlePeriod();
        vm.stopBroadcast();
        console2.log("settled period", vault.periodIndex() - 1);
    }
}
