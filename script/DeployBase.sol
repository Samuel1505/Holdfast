// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {HoldfastFlows} from "src/HoldfastFlows.sol";
import {HoldfastHook} from "src/HoldfastHook.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastSettlement} from "src/HoldfastSettlement.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {CuratorPolicy, Params, ReferencePool, VaultConfig} from "src/types/HoldfastTypes.sol";
import {MockERC20Decimals} from "test/utils/MockERC20Decimals.sol";

/// @notice Everything a deployment produces (DEPLOYMENT.md §4).
struct Deployed {
    IPoolManager manager;
    MockERC20Decimals token0;
    MockERC20Decimals token1;
    MockPriceOracle oracle;
    HoldfastHook hook;
    HoldfastSettlement settlement;
    HoldfastFlows flows;
    HoldfastVault vault;
    HoldfastLens lens;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest liquidityRouter;
    PoolKey curatedKey;
    PoolKey referenceKey;
}

/// @notice What a deployment is told (DEPLOYMENT.md §3, the fields this build uses).
struct DeployConfig {
    // zero: deploy a fresh PoolManager (anvil / in-process only; never on a live chain, CLAUDE.md rule 9)
    address poolManager;
    // The address used to mine the hook; live deployment calls the singleton factory, local demo uses CREATE2 directly.
    address hookDeployer;
    address owner;
    address curator;
    address guardian;
    Params params;
    CuratorPolicy policy;
    uint256 seedAmount0;
    uint256 seedAmount1;
    uint256 bond1;
    uint256 referenceLiquidity;
}

/// @notice The deployment sequence of DEPLOYMENT.md §4, shared by `Deploy.s.sol` (live) and `Demo.s.sol` (in-process). The
///         caller is the deployer, the owner and the seeder; the curator posts the bond through `curatorPrank`/broadcast by the
///         caller of this contract's functions. Testnet only: the tokens and the oracle are mocks (Q-1, README).
abstract contract DeployBase is Script {
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG;
    uint160 internal constant PRICE_ONE = 2 ** 96;
    int24 internal constant TICK_SPACING = 60;
    uint24 internal constant FEE = 3000;
    uint24 internal constant BENCHMARK_HALF_WIDTH = 120;

    /// @dev Default demo parameters (PARAMETERS.md §2) with `periodLength` as given.
    function defaultParams(
        uint32 periodLength
    ) internal pure returns (Params memory) {
        return Params({
            periodLength: periodLength,
            performanceFeeBps: 2000,
            seniorTargetBps: 500,
            minJuniorBps: 2000,
            benchmarkBps: 10,
            minBondBps: 200,
            bondUnlockPeriods: 2,
            bondCoverCapBps: 10_000,
            maxOracleAge: 3600,
            maxOracleOutage: 86_400,
            maxOracleDeviationBps: 50,
            maxSwapBps: 5000,
            maxSwapSlippageBps: 30,
            rebalanceCooldown: 0,
            minRangeWidthTicks: 120,
            maxRangeWidthTicks: 4000,
            paramDelay: 0,
            maxTvlQuote: 1_000_000e18
        });
    }

    function defaultPolicy() internal pure returns (CuratorPolicy memory) {
        return CuratorPolicy({
            minWidthTicks: 120,
            maxWidthTicks: 4000,
            keeperHalfWidthTicks: 600,
            keeperDelaySeconds: 3600,
            requireInRange: false
        });
    }

    /// @dev Deploys and wires the whole protocol and leaves it seeded, with period 0 open. The caller must be `cfg.owner` and
    ///      must be the account every transaction here is sent from (broadcast or prank).
    function deployAll(
        DeployConfig memory cfg
    ) internal returns (Deployed memory d) {
        d.manager = cfg.poolManager == address(0)
            ? IPoolManager(address(new PoolManager(cfg.owner)))
            : IPoolManager(cfg.poolManager);
        require(address(d.manager).code.length != 0, "PoolManager has no code");

        MockERC20Decimals a = new MockERC20Decimals("Mock WETH", "mWETH", 18);
        MockERC20Decimals b = new MockERC20Decimals("Mock USDC", "mUSDC", 18);
        (d.token0, d.token1) = address(a) < address(b) ? (a, b) : (b, a);

        d.oracle = new MockPriceOracle(cfg.owner, PRICE_ONE);

        (address hookAddress, bytes32 salt) = HookMiner.find(
            cfg.hookDeployer, HOOK_FLAGS, type(HoldfastHook).creationCode, abi.encode(address(d.manager), cfg.owner)
        );
        if (cfg.hookDeployer == CREATE2_DEPLOYER) {
            bytes memory initCode = abi.encodePacked(type(HoldfastHook).creationCode, abi.encode(d.manager, cfg.owner));
            (bool deployed,) = cfg.hookDeployer.call(abi.encodePacked(salt, initCode));
            require(deployed && hookAddress.code.length != 0, "hook deployment failed");
            d.hook = HoldfastHook(hookAddress);
        } else {
            d.hook = new HoldfastHook{salt: salt}(d.manager, cfg.owner);
        }
        require(address(d.hook) == hookAddress, "hook address");

        d.settlement = new HoldfastSettlement();

        // The flows book first, against the vault's predicted address (ADR-035).
        d.flows = new HoldfastFlows(vm.computeCreateAddress(cfg.owner, vm.getNonce(cfg.owner) + 1), address(d.token1));
        d.vault = new HoldfastVault(
            VaultConfig({
                poolManager: address(d.manager),
                hook: address(d.hook),
                settlement: address(d.settlement),
                token0: address(d.token0),
                token1: address(d.token1),
                fee: FEE,
                tickSpacing: TICK_SPACING,
                benchmarkHalfWidthTicks: BENCHMARK_HALF_WIDTH,
                oracle: address(d.oracle),
                owner: cfg.owner,
                guardian: cfg.guardian,
                curator: cfg.curator,
                flows: address(d.flows),
                minRequestQuote: 1e18,
                minBenchmarkLiquidity: 1,
                referencePool: ReferencePool({hooks: address(0), fee: 500, tickSpacing: 10})
            }),
            cfg.params,
            cfg.policy
        );
        d.lens = new HoldfastLens(address(d.vault));
        d.hook.bindVault(address(d.vault));
        d.swapRouter = new PoolSwapTest(d.manager);
        d.liquidityRouter = new PoolModifyLiquidityTest(d.manager);
        d.curatedKey = d.vault.poolKey();

        // Reference pool: a no-hook pool of the same pair, deep, at price 1.0 (Q-2).
        d.referenceKey = PoolKey({
            currency0: Currency.wrap(address(d.token0)),
            currency1: Currency.wrap(address(d.token1)),
            fee: 500,
            tickSpacing: 10,
            hooks: IHooks(address(0))
        });
        d.token0.mint(cfg.owner, cfg.referenceLiquidity * 4 + cfg.seedAmount0);
        d.token1.mint(cfg.owner, cfg.referenceLiquidity * 4 + cfg.seedAmount1 + cfg.bond1);
        d.token0.approve(address(d.liquidityRouter), type(uint256).max);
        d.token1.approve(address(d.liquidityRouter), type(uint256).max);
        d.token0.approve(address(d.vault), type(uint256).max);
        d.token1.approve(address(d.vault), type(uint256).max);
        d.manager.initialize(d.referenceKey, PRICE_ONE);
        d.liquidityRouter
            .modifyLiquidity(
                d.referenceKey,
                ModifyLiquidityParams({
                    tickLower: -30_000, tickUpper: 30_000, liquidityDelta: int256(cfg.referenceLiquidity), salt: 0
                }),
                ""
            );

        d.vault.initialize(PRICE_ONE);
        // The curator posts the bond before the seed so `curatorActive` is true when period 0 opens (ADR-019). The owner funds it;
        // the curator's own key posts it (`_curatorPostsBond`: a prank in-process, a broadcast key live).
        d.token1.transfer(cfg.curator, cfg.bond1);
        _curatorPostsBond(d, cfg);
        d.vault.seed(cfg.seedAmount0, cfg.seedAmount1);
    }

    /// @dev The curator approves the vault and posts `cfg.bond1`.
    function _curatorPostsBond(
        Deployed memory d,
        DeployConfig memory cfg
    ) internal virtual;
}
