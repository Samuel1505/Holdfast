// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "v4-core/src/libraries/TransientStateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {IHoldfastLens} from "src/interfaces/IHoldfastLens.sol";
import {IHoldfastSettlement} from "src/interfaces/IHoldfastSettlement.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {HoldfastHook} from "src/HoldfastHook.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastCurator} from "src/HoldfastCurator.sol";
import {HoldfastFlows} from "src/HoldfastFlows.sol";
import {HoldfastSettlement} from "src/HoldfastSettlement.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {CuratorPolicy, Params, PeriodRecord, ReferencePool, VaultConfig} from "src/types/HoldfastTypes.sol";
import {MockERC20Decimals} from "./MockERC20Decimals.sol";

/// @notice Deploys a real PoolManager (v4-core `Deployers`), two tokens, a mined `HoldfastHook`, a mock oracle, and
///         a `HoldfastVault`, in stages so tests can stop at any point of the deployment sequence
///         (DEPLOYMENT.md §4). The test contract is the hook initializer, the vault owner, and the seed provider.
abstract contract HoldfastFixture is Deployers {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    /// @dev Flags the hook address must carry (SPEC.md §3.1).
    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG;

    uint24 internal constant FEE = 3000;
    int24 internal constant TICK_SPACING = 60;
    uint24 internal constant BENCHMARK_HALF_WIDTH = 120;
    uint256 internal constant START_TIME = 1_700_000_000;

    HoldfastHook internal hook;
    HoldfastVault internal vault;
    HoldfastLens internal lens;
    HoldfastCurator internal book;
    HoldfastFlows internal flows;
    IHoldfastSettlement internal settlement;
    PoolKey internal referenceKey;
    /// @dev The reference pool the next `_wire` configures at construction; none (`tickSpacing == 0`) by default.
    ReferencePool internal referenceConfig;
    MockPriceOracle internal oracle;
    MockERC20Decimals internal token0;
    MockERC20Decimals internal token1;
    PoolKey internal curatedKey;

    address internal guardian = makeAddr("guardian");
    address internal curator = makeAddr("curator");

    /// @dev Default parameters: PARAMETERS.md §2 demo defaults.
    function _defaultParams(
        uint8 quoteDecimals
    ) internal pure returns (Params memory p) {
        p = Params({
            periodLength: 3600,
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
            rebalanceCooldown: 900,
            minRangeWidthTicks: 120,
            maxRangeWidthTicks: 4000,
            paramDelay: 0,
            maxTvlQuote: 1_000_000 * 10 ** quoteDecimals
        });
    }

    function _defaultPolicy() internal pure returns (CuratorPolicy memory) {
        return CuratorPolicy({
            minWidthTicks: 120,
            maxWidthTicks: 4000,
            keeperHalfWidthTicks: 600,
            keeperDelaySeconds: 3600,
            requireInRange: false
        });
    }

    /// @dev Stage 0: PoolManager and routers, and two tokens sorted so `token0 < token1`, with the requested decimals.
    function _deployManagerAndTokens(
        uint8 decimals0,
        uint8 decimals1
    ) internal {
        vm.warp(START_TIME);
        deployFreshManagerAndRouters();
        settlement = new HoldfastSettlement();
        MockERC20Decimals a = new MockERC20Decimals("Token A", "TKA", decimals0);
        MockERC20Decimals b = new MockERC20Decimals("Token B", "TKB", decimals1);
        // v4 sorts by address and the decimals follow the token, so redeploy token0 until it sorts below token1.
        while (address(a) >= address(b)) {
            a = new MockERC20Decimals("Token A", "TKA", decimals0);
        }
        token0 = a;
        token1 = b;
    }

    /// @dev The default vault configuration for the current tokens, hook and oracle.
    function _baseConfig() internal returns (VaultConfig memory) {
        // The flows book is deployed first, against the vault's predicted address (ADR-035): the next deployment from this
        // contract is the vault.
        flows =
            new HoldfastFlows(vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1), address(token1));
        return VaultConfig({
            poolManager: address(manager),
            hook: address(hook),
            settlement: address(settlement),
            token0: address(token0),
            token1: address(token1),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            benchmarkHalfWidthTicks: BENCHMARK_HALF_WIDTH,
            oracle: address(oracle),
            owner: address(this),
            guardian: guardian,
            curator: curator,
            flows: address(flows),
            minRequestQuote: 10 ** token1.decimals(),
            minBenchmarkLiquidity: 1,
            referencePool: referenceConfig
        });
    }

    /// @dev Stage 1: mined hook, oracle at `startTick`, vault, `bindVault`, balances and approvals. Tokens must exist.
    function _wire(
        int24 startTick,
        Params memory params_,
        CuratorPolicy memory policy_,
        uint128 minBenchmarkLiquidity_
    ) internal {
        hook = _deployHook(address(this));
        oracle = new MockPriceOracle(address(this), TickMath.getSqrtPriceAtTick(startTick));

        VaultConfig memory cfg = _baseConfig();
        cfg.minBenchmarkLiquidity = minBenchmarkLiquidity_;
        vault = new HoldfastVault(cfg, params_, policy_);
        book = HoldfastCurator(address(vault.curatorBook()));
        lens = new HoldfastLens(address(vault));
        hook.bindVault(address(vault));

        curatedKey = vault.poolKey();

        MockERC20Decimals[2] memory tokens = [token0, token1];
        for (uint256 i; i < 2; ++i) {
            tokens[i].mint(address(this), type(uint128).max);
            tokens[i].approve(address(vault), type(uint256).max);
            tokens[i].approve(address(swapRouter), type(uint256).max);
            tokens[i].approve(address(modifyLiquidityRouter), type(uint256).max);
            tokens[i].approve(address(donateRouter), type(uint256).max);
        }
    }

    /// @dev Stages 0 and 1 with default parameters.
    function _deployProtocol(
        uint8 decimals0,
        uint8 decimals1,
        int24 startTick
    ) internal {
        _deployManagerAndTokens(decimals0, decimals1);
        _wire(startTick, _defaultParams(decimals1), _defaultPolicy(), 1);
    }

    /// @dev Mines a salt for `HoldfastHook(manager, initializer_)` and deploys it from this contract.
    function _deployHook(
        address initializer_
    ) internal returns (HoldfastHook deployed) {
        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(this), HOOK_FLAGS, type(HoldfastHook).creationCode, abi.encode(address(manager), initializer_)
        );
        deployed = new HoldfastHook{salt: salt}(manager, initializer_);
        assertEq(address(deployed), hookAddress, "mined hook address");
    }

    /// @dev Stage 2: `vault.initialize` at `startTick`.
    function _initializePool(
        int24 startTick
    ) internal {
        vault.initialize(TickMath.getSqrtPriceAtTick(startTick));
    }

    /// @dev Stage 3: seed with `amount0` / `amount1`.
    function _seed(
        uint256 amount0,
        uint256 amount1
    ) internal returns (uint256 shares) {
        shares = vault.seed(amount0, amount1);
    }

    /// @dev Creates and funds the pool the vault was configured with as its reference pool (`referenceConfig` at `_wire`;
    ///      DEPLOYMENT.md §4 step 7): deep liquidity over a wide range at `startTick`.
    function _deployReferencePool(
        int24 startTick,
        uint128 liquidity
    ) internal {
        referenceKey = PoolKey({
            currency0: curatedKey.currency0,
            currency1: curatedKey.currency1,
            fee: referenceConfig.fee,
            tickSpacing: referenceConfig.tickSpacing,
            hooks: IHooks(referenceConfig.hooks)
        });
        manager.initialize(referenceKey, TickMath.getSqrtPriceAtTick(startTick));
        modifyLiquidityRouter.modifyLiquidity(
            referenceKey,
            ModifyLiquidityParams({
                tickLower: -30_000, tickUpper: 30_000, liquidityDelta: int256(uint256(liquidity)), salt: 0
            }),
            ""
        );
    }

    /// @dev Moves the reference pool's price to `sqrtTarget` with a swap that stops at it.
    function _moveReferenceTo(
        uint160 sqrtTarget
    ) internal {
        (uint160 current,,,) = manager.getSlot0(referenceKey.toId());
        if (current == sqrtTarget) return;
        bool zeroForOne = sqrtTarget < current;
        swapRouter.swap(
            referenceKey,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: -int256(uint256(1e30)), sqrtPriceLimitX96: sqrtTarget
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev Pushes the curated pool's price to `sqrtTarget`, points the oracle and the reference pool at it.
    function _moveMarketTo(
        uint160 sqrtTarget
    ) internal {
        uint160 current = _spot();
        if (current != sqrtTarget) {
            bool zeroForOne = sqrtTarget < current;
            swapRouter.swap(
                curatedKey,
                SwapParams({
                    zeroForOne: zeroForOne, amountSpecified: -int256(uint256(1e30)), sqrtPriceLimitX96: sqrtTarget
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ""
            );
        }
        oracle.setPrice(sqrtTarget);
        if (referenceKey.tickSpacing != 0) _moveReferenceTo(sqrtTarget);
    }

    /// @dev Round trips of `amount` token0 then token1, which earn fees without moving the price much.
    function _chop(
        uint256 rounds,
        uint256 amount
    ) internal {
        for (uint256 i; i < rounds; ++i) {
            _swapExactIn(true, amount);
            _swapExactIn(false, amount);
        }
    }

    /// @dev Posts bond from this contract (the test is the owner, the seeder, and `msg.sender` of every call it makes).
    function _postBond(
        uint256 amount1
    ) internal {
        book.postBond(amount1);
    }

    /// @dev Settles and returns the record of the period just closed, read through the lens (`settlePeriod` returns nothing, ADR-035).
    function _settle() internal returns (PeriodRecord memory) {
        vault.settlePeriod();
        return lens.periodRecord(vault.periodIndex() - 1);
    }

    /// @dev Syncs the oracle to spot, moves to the period end and settles.
    function _closePeriod() internal returns (PeriodRecord memory) {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        return _settle();
    }

    /// @dev All stages with 18-decimal tokens at price 1.0, a reference pool configured at construction (no-hook, fee 500,
    ///      spacing 10), `bond1` posted before the seed (DEPLOYMENT.md §4) and a 1000 + 1000 seed (A is about 2000, so a bond of
    ///      50 clears the default 2% minimum), then the reference pool created deep at price 1.0.
    function _setUpSeededWithBondAndReference(
        uint256 bond1
    ) internal {
        _setUpSeededWithBondAndReference(bond1, 200);
    }

    /// @dev As above with the minimum bond set to `minBondBps` of `A` (PARAMETERS.md §2 allows 50 to 2000).
    function _setUpSeededWithBondAndReference(
        uint256 bond1,
        uint16 minBondBps
    ) internal {
        _deployManagerAndTokens(18, 18);
        referenceConfig = ReferencePool({hooks: address(0), fee: 500, tickSpacing: 10});
        Params memory p = _defaultParams(18);
        p.minBondBps = minBondBps;
        _wire(0, p, _defaultPolicy(), 1);
        _initializePool(0);
        if (bond1 != 0) _postBond(bond1);
        _seed(1000e18, 1000e18);
        _deployReferencePool(0, 1e24);
    }

    /// @dev All stages with 18-decimal tokens at price 1.0 and a 1000 + 1000 seed.
    function _setUpSeededParity() internal {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        _seed(1000e18, 1000e18);
    }

    /// @dev I-01 for one currency: the vault's 6909 balance equals the sum of its ledger buckets.
    function _assertLedgerReconciles() internal view {
        assertEq(
            manager.balanceOf(address(vault), currency0Id()),
            lens.accountedBalance(Currency.wrap(address(token0))),
            "I-01 token0"
        );
        assertEq(
            manager.balanceOf(address(vault), currency1Id()),
            lens.accountedBalance(Currency.wrap(address(token1))),
            "I-01 token1"
        );
    }

    /// @dev Every unlock must end with no unsettled deltas. Within a single test transaction transient storage
    ///      persists, so this is a real check on the state the last unlock left behind.
    function _assertNoUnsettledDeltas() internal view {
        assertEq(TransientStateLibrary.getNonzeroDeltaCount(manager), 0, "nonzero delta count");
        assertEq(
            TransientStateLibrary.currencyDelta(manager, address(vault), Currency.wrap(address(token0))),
            0,
            "vault delta0"
        );
        assertEq(
            TransientStateLibrary.currencyDelta(manager, address(vault), Currency.wrap(address(token1))),
            0,
            "vault delta1"
        );
    }

    // ─── Time, price and swap helpers ───────────────────────────────────────────────────────────

    /// @dev Exact-input swap of `amount` with no price limit short of the extremes.
    function _swapExactIn(
        bool zeroForOne,
        uint256 amount
    ) internal returns (BalanceDelta) {
        return swapRouter.swap(
            curatedKey,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _spot() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(curatedKey.toId());
    }

    /// @dev Points the mock oracle at the pool's current price, stamped now.
    function _syncOracleToSpot() internal {
        oracle.setPrice(_spot());
    }

    /// @dev Moves time to exactly the running period's end (the first instant the boundary is due).
    function _warpToPeriodEnd() internal {
        vm.warp(vault.periodEnd());
    }

    function currency0Id() internal view returns (uint256) {
        return uint256(uint160(address(token0)));
    }

    function currency1Id() internal view returns (uint256) {
        return uint256(uint160(address(token1)));
    }
}
