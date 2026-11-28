// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Params} from "src/types/HoldfastTypes.sol";
import {DeployBase, DeployConfig, Deployed} from "./DeployBase.sol";

/// @notice Live deployment (DEPLOYMENT.md §4): `make deploy-sepolia` broadcasts, then verifies via Sourcify. Reads
///         `script/config/<chain>.json`, signs with `PRIVATE_KEY` (the owner, deployer and seeder) and
///         `CURATOR_PRIVATE_KEY` (the bond), and writes `deployments/<chain>.json`. The PoolManager address is never typed here: it
///         must be in the config, filled by a human from the official Uniswap deployments page (CLAUDE.md rule 9), and the script
///         refuses to run without it. Testnet only: the tokens and the oracle are mocks (README, Q-1).
contract Deploy is DeployBase {
    using PoolIdLibrary for PoolKey;

    uint256 internal curatorKey;

    function run() external {
        string memory json = vm.readFile(string.concat("script/config/", vm.envString("HOLDFAST_CHAIN"), ".json"));
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "config is for another chain");
        address poolManager = vm.parseJsonAddress(json, ".poolManager");
        require(
            poolManager != address(0),
            "script/config: poolManager is empty; fill it from the official Uniswap v4 deployments"
        );

        uint256 ownerKey = vm.envUint("PRIVATE_KEY");
        curatorKey = vm.envUint("CURATOR_PRIVATE_KEY");
        address owner = vm.addr(ownerKey);

        DeployConfig memory cfg = DeployConfig({
            poolManager: poolManager,
            hookDeployer: CREATE2_DEPLOYER,
            owner: owner,
            curator: vm.addr(curatorKey),
            guardian: owner,
            params: _params(json),
            policy: defaultPolicy(),
            seedAmount0: vm.parseJsonUint(json, ".seed.amount0"),
            seedAmount1: vm.parseJsonUint(json, ".seed.amount1"),
            bond1: vm.parseJsonUint(json, ".bond"),
            referenceLiquidity: vm.parseJsonUint(json, ".referenceLiquidity")
        });

        vm.startBroadcast(ownerKey);
        Deployed memory d = deployAll(cfg);
        vm.stopBroadcast();

        console2.log("PoolManager", address(d.manager));
        console2.log("token0", address(d.token0));
        console2.log("token1", address(d.token1));
        console2.log("oracle", address(d.oracle));
        console2.log("hook", address(d.hook));
        console2.log("settlement", address(d.settlement));
        console2.log("flows", address(d.flows));
        console2.log("vault", address(d.vault));
        console2.log("lens", address(d.lens));
        console2.log("curatorBook", address(d.vault.curatorBook()));
        console2.log("hfSTABLE", d.vault.stableToken());
        console2.log("hfACTIVE", d.vault.activeToken());
        console2.log("swapRouter", address(d.swapRouter));
        console2.log("liquidityRouter", address(d.liquidityRouter));

        string memory out = "deployment";
        vm.serializeUint(out, "chainId", block.chainid);
        vm.serializeAddress(out, "poolManager", address(d.manager));
        vm.serializeAddress(out, "token0", address(d.token0));
        vm.serializeAddress(out, "token1", address(d.token1));
        vm.serializeAddress(out, "oracle", address(d.oracle));
        vm.serializeAddress(out, "hook", address(d.hook));
        vm.serializeAddress(out, "settlement", address(d.settlement));
        vm.serializeAddress(out, "flows", address(d.flows));
        vm.serializeAddress(out, "vault", address(d.vault));
        vm.serializeAddress(out, "lens", address(d.lens));
        vm.serializeAddress(out, "curatorBook", address(d.vault.curatorBook()));
        vm.serializeAddress(out, "hfSTABLE", d.vault.stableToken());
        vm.serializeAddress(out, "hfACTIVE", d.vault.activeToken());
        vm.serializeAddress(out, "swapRouter", address(d.swapRouter));
        vm.serializeAddress(out, "liquidityRouter", address(d.liquidityRouter));
        vm.serializeBytes32(out, "curatedPoolId", PoolId.unwrap(d.curatedKey.toId()));
        string memory finalJson = vm.serializeBytes32(out, "referencePoolId", PoolId.unwrap(d.referenceKey.toId()));
        vm.writeJson(finalJson, string.concat("deployments/", vm.envString("HOLDFAST_CHAIN"), ".json"));
    }

    function _curatorPostsBond(
        Deployed memory d,
        DeployConfig memory cfg
    ) internal override {
        vm.stopBroadcast();
        vm.startBroadcast(curatorKey);
        d.token1.approve(address(d.vault), type(uint256).max);
        d.vault.curatorBook().postBond(cfg.bond1);
        vm.stopBroadcast();
        vm.startBroadcast(cfg.owner);
    }

    function _params(
        string memory json
    ) internal pure returns (Params memory p) {
        p = defaultParams(uint32(vm.parseJsonUint(json, ".params.periodLength")));
        p.performanceFeeBps = uint16(vm.parseJsonUint(json, ".params.performanceFeeBps"));
        p.seniorTargetBps = uint16(vm.parseJsonUint(json, ".params.seniorTargetBps"));
        p.minJuniorBps = uint16(vm.parseJsonUint(json, ".params.minJuniorBps"));
        p.benchmarkBps = uint16(vm.parseJsonUint(json, ".params.benchmarkBps"));
        p.minBondBps = uint16(vm.parseJsonUint(json, ".params.minBondBps"));
        p.rebalanceCooldown = uint32(vm.parseJsonUint(json, ".params.rebalanceCooldown"));
    }
}
