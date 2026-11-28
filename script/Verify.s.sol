// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolDonateTest} from "v4-core/src/test/PoolDonateTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {HoldfastCurator} from "src/HoldfastCurator.sol";
import {HoldfastFlows} from "src/HoldfastFlows.sol";
import {HoldfastHook} from "src/HoldfastHook.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {ITrancheToken} from "src/interfaces/ITrancheToken.sol";
import {PoolReader} from "src/libraries/PoolReader.sol";
import {FrozenPosition, LedgerBuckets} from "src/types/HoldfastTypes.sol";

/// @title Verify
/// @notice Read-only post-deployment checks for the demo deployment manifest (DEPLOYMENT.md §6).
/// @dev Invoke without `--broadcast`. The two v4 test routers are deployed only in the Forge script simulation
///      to probe the hook's external-liquidity and donation gates; they are not sent to the chain.
contract Verify is Script {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint160 private constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG;

    /// @notice Loads `deployments/<HOLDFAST_CHAIN>.json` and asserts wiring, positions, hook gates and accounting.
    function run() external {
        string memory chain = vm.envString("HOLDFAST_CHAIN");
        string memory json = vm.readFile(string.concat("deployments/", chain, ".json"));
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "manifest chainId mismatch");

        address managerAddress = vm.parseJsonAddress(json, ".poolManager");
        HoldfastVault vault = HoldfastVault(vm.parseJsonAddress(json, ".vault"));
        HoldfastHook hook = HoldfastHook(vm.parseJsonAddress(json, ".hook"));
        HoldfastLens lens = HoldfastLens(vm.parseJsonAddress(json, ".lens"));
        HoldfastFlows flows = HoldfastFlows(vm.parseJsonAddress(json, ".flows"));
        HoldfastCurator curatorBook = HoldfastCurator(vm.parseJsonAddress(json, ".curatorBook"));
        IPoolManager manager = IPoolManager(managerAddress);

        require(managerAddress.code.length != 0, "PoolManager has no code");
        require(address(vault).code.length != 0, "vault has no code");
        require(address(hook).code.length != 0, "hook has no code");
        require(address(lens).code.length != 0, "lens has no code");
        require(address(flows).code.length != 0, "flows book has no code");
        require(address(curatorBook).code.length != 0, "curator book has no code");
        require(vault.poolManager() == managerAddress, "vault PoolManager mismatch");
        require(vault.hook() == address(hook), "vault hook mismatch");
        require(address(vault.settlement()) == vm.parseJsonAddress(json, ".settlement"), "settlement mismatch");
        require(address(vault.flows()) == address(flows), "vault flows mismatch");
        require(address(vault.curatorBook()) == address(curatorBook), "vault curator book mismatch");
        require(flows.vault() == address(vault), "flows vault mismatch");
        require(curatorBook.VAULT() == address(vault), "curator book vault mismatch");
        require(vault.stableToken() == vm.parseJsonAddress(json, ".hfSTABLE"), "StableLP token mismatch");
        require(vault.activeToken() == vm.parseJsonAddress(json, ".hfACTIVE"), "ActiveLP token mismatch");
        require(ITrancheToken(vault.stableToken()).minter() == address(flows), "StableLP minter mismatch");
        require(ITrancheToken(vault.activeToken()).minter() == address(flows), "ActiveLP minter mismatch");

        PoolKey memory key = vault.poolKey();
        PoolId poolId = key.toId();
        require(PoolId.unwrap(poolId) == vm.parseJsonBytes32(json, ".curatedPoolId"), "curated pool id mismatch");
        require(PoolId.unwrap(hook.poolId()) == PoolId.unwrap(poolId), "hook pool id mismatch");
        require(hook.vault() == address(vault), "hook vault binding mismatch");
        require((uint160(address(hook)) & Hooks.ALL_HOOK_MASK) == HOOK_FLAGS, "hook flags mismatch");
        require(vault.poolInitialized(), "curated pool is not initialized");
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        require(sqrtPriceX96 != 0, "curated pool has no price");

        (int24 hookLower, int24 hookUpper) = hook.activeRange();
        require(hookLower == vault.vaultLower() && hookUpper == vault.vaultUpper(), "hook strategy range mismatch");
        (FrozenPositionCheck memory positions) = _checkPositions(manager, vault, poolId);
        require(positions.vaultLiquidity != 0, "strategy position is empty");
        require(positions.benchmarkLiquidity != 0, "benchmark position is empty");

        LedgerBuckets memory buckets = lens.buckets();
        uint256 stableQuote;
        uint256 activeQuote;
        uint256 escrowQuote;
        uint256 v0Quote;
        uint256 b0Quote;
        (stableQuote, activeQuote, escrowQuote, v0Quote, b0Quote) = lens.ledger();
        require(stableQuote + activeQuote + escrowQuote == v0Quote + b0Quote, "I-02 ledger identity failed");
        _checkClaims(manager, address(vault), lens, vault.token0(), vault.token1());
        (,,,, uint256 bondBook1,,) = curatorBook.snapshot();
        require(buckets.bond1 == bondBook1, "bond book mismatch");

        _checkExternalAddRejected(manager, key, hook);
        _checkDonationRejected(manager, key, hook);

        console2.log("verified Holdfast deployment on chain", block.chainid);
        console2.log("vault", address(vault));
        console2.log("curatedPoolId");
        console2.logBytes32(vm.parseJsonBytes32(json, ".curatedPoolId"));
        console2.log("strategy liquidity", positions.vaultLiquidity);
        console2.log("benchmark liquidity", positions.benchmarkLiquidity);
        console2.log("I-01 and I-02 accounting identities hold");
        console2.log("external add and donation are rejected by the hook");
    }

    /// @dev Compact return shape for the two live position liquidity values.
    struct FrozenPositionCheck {
        uint128 vaultLiquidity;
        uint128 benchmarkLiquidity;
    }

    /// @dev Reads both positions using the same storage reader used by the vault.
    function _checkPositions(
        IPoolManager manager,
        HoldfastVault vault,
        PoolId poolId
    ) private view returns (FrozenPositionCheck memory result) {
        (FrozenPosition memory strategy, FrozenPosition memory benchmark) = PoolReader.readFreeze(
            manager,
            poolId,
            address(vault),
            PoolReader.PositionKey(vault.vaultLower(), vault.vaultUpper(), bytes32(uint256(1))),
            PoolReader.PositionKey(vault.benchLower(), vault.benchUpper(), bytes32(uint256(2)))
        );
        result.vaultLiquidity = strategy.liquidity;
        result.benchmarkLiquidity = benchmark.liquidity;
    }

    /// @dev Requires the vault's ERC-6909 claims to equal every accounted token bucket (I-01).
    function _checkClaims(
        IPoolManager manager,
        address vault,
        HoldfastLens lens,
        address token0,
        address token1
    ) private view {
        Currency currency0 = Currency.wrap(token0);
        Currency currency1 = Currency.wrap(token1);
        require(
            manager.balanceOf(vault, currency0.toId()) == lens.accountedBalance(currency0),
            "I-01 token0 claims mismatch"
        );
        require(
            manager.balanceOf(vault, currency1.toId()) == lens.accountedBalance(currency1),
            "I-01 token1 claims mismatch"
        );
    }

    /// @dev Probes the external-liquidity gate with a valid aligned range and requires the hook's exact wrapped error.
    function _checkExternalAddRejected(
        IPoolManager manager,
        PoolKey memory key,
        HoldfastHook hook
    ) private {
        PoolModifyLiquidityTest router = new PoolModifyLiquidityTest(manager);
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: -key.tickSpacing, tickUpper: key.tickSpacing, liquidityDelta: 1e18, salt: bytes32(0)
        });
        bool rejectedByHook;
        try router.modifyLiquidity(key, params, "") returns (BalanceDelta) {}
        catch (bytes memory reason) {
            bytes memory expected = abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSelector(IHoldfastHook.OnlyVaultLiquidity.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            );
            rejectedByHook = keccak256(reason) == keccak256(expected);
        }
        require(rejectedByHook, "external add was not rejected by the hook");
    }

    /// @dev Probes the donation gate with a zero-value donation and requires the hook's exact wrapped error.
    function _checkDonationRejected(
        IPoolManager manager,
        PoolKey memory key,
        HoldfastHook hook
    ) private {
        PoolDonateTest router = new PoolDonateTest(manager);
        bool rejectedByHook;
        try router.donate(key, 0, 0, "") returns (BalanceDelta) {}
        catch (bytes memory reason) {
            bytes memory expected = abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeDonate.selector,
                abi.encodeWithSelector(IHoldfastHook.DonationsDisabled.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            );
            rejectedByHook = keccak256(reason) == keccak256(expected);
        }
        require(rejectedByHook, "donation was not rejected by the hook");
    }
}
