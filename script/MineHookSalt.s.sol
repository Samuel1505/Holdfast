// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {HoldfastHook} from "src/HoldfastHook.sol";

/// @notice Prints the CREATE2 salt and address `Deploy.s.sol` will use for the hook (DEPLOYMENT.md §4 step 4). Run:
///         `POOL_MANAGER=<official address> INITIALIZER=<owner> forge script script/MineHookSalt.s.sol`.
contract MineHookSalt is Script {
    function run() external view {
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG;
        (address hookAddress, bytes32 salt) = HookMiner.find(
            0x4e59b44847b379578588920cA78FbF26c0B4956C,
            flags,
            type(HoldfastHook).creationCode,
            abi.encode(IPoolManager(vm.envAddress("POOL_MANAGER")), vm.envAddress("INITIALIZER"))
        );
        console2.log("hook address", hookAddress);
        console2.log("salt");
        console2.logBytes32(salt);
    }
}
