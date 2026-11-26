// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IHoldfastHook} from "./interfaces/IHoldfastHook.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {BpsMath} from "./libraries/BpsMath.sol";
import {EpochMath} from "./libraries/EpochMath.sol";
import {ParamBounds} from "./libraries/ParamBounds.sol";
import {PositionValuation} from "./libraries/PositionValuation.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {TrancheToken} from "./tokens/TrancheToken.sol";
import {
    CuratorPolicy,
    FrozenPosition,
    LedgerBuckets,
    LedgerState,
    PairAmounts,
    Params,
    PeriodState,
    VaultConfig
} from "./types/HoldfastTypes.sol";

/// @title HoldfastVault
/// @notice Custody and accounting for one curated Uniswap v4 pool. M2 skeleton: construction, pool
///         initialisation, the unlock dispatcher, the ERC-6909 bucket ledger, and the one-time owner `seed`.
/// @dev SPEC.md §3.2, §5.2; ARCHITECTURE.md §2–§3; V4_INTEGRATION.md §6. Every asset the vault controls is a
///      liquidity position in the curated pool or an ERC-6909 claim owned by the vault inside the PoolManager;
///      it holds no ERC-20 balance between transactions (ARCHITECTURE.md §1.2). Value moves only inside
///      `unlockCallback`, and every unlock ends with all currency deltas at zero (`CurrencyNotSettled`
///      otherwise). The contract does not yet inherit `IHoldfastVault` because the settlement, epoch, curator
///      and bond surfaces land in M3–M8; every function it does expose matches the interface (ABI-pinned by
///      `HoldfastVault.t.sol`) and it will inherit the interface when the surface is complete.
contract HoldfastVault is IUnlockCallback, Ownable2Step {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using SafeCast for int256;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    // ─── Immutables ───────────────────────────────────────────────────────────────────────────────

    /// @dev PoolManager as an interface.
    IPoolManager private immutable POOL_MANAGER;

    /// @notice The bound `HoldfastHook`.
    address public immutable hook;

    /// @notice token0 of the curated pool.
    address public immutable token0;

    /// @notice token1 of the curated pool: the quote currency (ADR-013).
    address public immutable token1;

    /// @notice Static LP fee of the curated pool, in hundredths of a bip.
    uint24 public immutable fee;

    /// @notice Tick spacing of the curated pool.
    int24 public immutable tickSpacing;

    /// @notice Half-width of the benchmark range, in ticks. Immutable benchmark definition (SPEC.md §3.2).
    uint24 public immutable benchmarkHalfWidthTicks;

    /// @notice Minimum quote value of a deposit or withdrawal request, quote units (T-15).
    uint256 public immutable minRequestQuote;

    /// @notice Minimum liquidity of the benchmark position at seed, v4 liquidity units.
    uint128 public immutable minBenchmarkLiquidity;

    /// @notice The StableLP share token (`hfSTABLE`), deployed by this constructor.
    address public immutable stableToken;

    /// @notice The ActiveLP share token (`hfACTIVE`), deployed by this constructor.
    address public immutable activeToken;

    /// @notice Salt of the strategy position (SPEC.md §3.2).
    bytes32 public constant VAULT_SALT = bytes32(uint256(1));

    /// @notice Salt of the benchmark position (SPEC.md §3.2).
    bytes32 public constant BENCHMARK_SALT = bytes32(uint256(2));

    /// @notice Decimal offset of the virtual shares, `max(6, 18 - token1Decimals)` (ADR-026).
    uint8 public immutable shareDecimalsOffset;

    /// @notice Virtual share-wei added to every supply when pricing shares: `10 ** shareDecimalsOffset`.
    uint256 public immutable virtualShares;

    /// @notice Id of the curated pool.
    PoolId public immutable poolId;

    // ─── Storage ──────────────────────────────────────────────────────────────────────────────────

    /// @notice Price oracle. Replaceable only through the timelocked flow added in M8 (PARAMETERS.md §3).
    address public oracle;

    /// @notice Guardian, who may pause (PARAMETERS.md §4).
    address public guardian;

    /// @notice The curator.
    address public curator;

    /// @notice Whether `initialize` ran.
    bool public poolInitialized;

    /// @notice Lifecycle state of the running period.
    PeriodState public state;

    /// @notice Index of the running period; equals the open epoch index.
    uint64 public periodIndex;

    /// @notice Unix timestamp at which the running period opened.
    uint64 public periodStart;

    /// @notice Unix timestamp at which the running period's boundary fires.
    uint64 public periodEnd;

    /// @notice Strategy position range, `[vaultLower, vaultUpper)`.
    int24 public vaultLower;
    int24 public vaultUpper;

    /// @notice Benchmark position range, `[benchLower, benchUpper)`.
    int24 public benchLower;
    int24 public benchUpper;

    LedgerBuckets private _buckets;

    LedgerState private _ledger;
    Params private _params;
    CuratorPolicy private _policy;

    // ─── Types ────────────────────────────────────────────────────────────────────────────────────

    /// @dev Unlock action codes. Anything else reverts `UnknownAction`.
    uint8 private constant ACTION_SEED = 1;

    /// @dev Everything the seed unlock needs, computed before the unlock so the callback does no pricing.
    struct SeedPlan {
        address payer;
        uint256 amount0;
        uint256 amount1;
        int24 vaultLower;
        int24 vaultUpper;
        uint128 vaultLiquidity;
        uint256 strategyAmount0;
        uint256 strategyAmount1;
        int24 benchLower;
        int24 benchUpper;
        uint128 benchLiquidity;
        uint256 benchAmount0;
        uint256 benchAmount1;
    }

    // ─── Construction ─────────────────────────────────────────────────────────────────────────────

    /// @param cfg Pool identity and roles (`VaultConfig`).
    /// @param params_ Initial owner-tunable parameters; every field is checked against `ParamBounds`.
    /// @param policy_ Default curator policy (SPEC.md §7.1), checked against `params_`.
    /// @dev Reverts `ZeroAddress`, `TokensNotSorted`, `InvalidFee`, `InvalidTickSpacing`,
    ///      `InvalidBenchmarkHalfWidth`, `ZeroAmount` (zero `minRequestQuote` or `minBenchmarkLiquidity`),
    ///      `ParamOutOfBounds`, `PolicyOutOfBounds`, and `EpochMath.QuoteDecimalsTooLarge`. Deploys both tranche
    ///      tokens with this vault as their only minter (ADR-016).
    constructor(
        VaultConfig memory cfg,
        Params memory params_,
        CuratorPolicy memory policy_
    ) Ownable(_nonZero(cfg.owner)) {
        POOL_MANAGER = IPoolManager(_nonZero(cfg.poolManager));
        hook = _nonZero(cfg.hook);
        token0 = _nonZero(cfg.token0);
        token1 = _nonZero(cfg.token1);
        oracle = _nonZero(cfg.oracle);
        guardian = _nonZero(cfg.guardian);
        curator = _nonZero(cfg.curator);

        if (cfg.token0 >= cfg.token1) revert IHoldfastVault.TokensNotSorted(cfg.token0, cfg.token1);
        if (LPFeeLibrary.isDynamicFee(cfg.fee) || cfg.fee > LPFeeLibrary.MAX_LP_FEE) {
            revert IHoldfastVault.InvalidFee(cfg.fee);
        }
        if (cfg.tickSpacing < TickMath.MIN_TICK_SPACING || cfg.tickSpacing > TickMath.MAX_TICK_SPACING) {
            revert IHoldfastVault.InvalidTickSpacing(cfg.tickSpacing);
        }
        if (
            cfg.benchmarkHalfWidthTicks == 0
                || cfg.benchmarkHalfWidthTicks % SafeCast.toUint256(int256(cfg.tickSpacing)) != 0
        ) {
            revert IHoldfastVault.InvalidBenchmarkHalfWidth(cfg.benchmarkHalfWidthTicks, cfg.tickSpacing);
        }
        if (cfg.minRequestQuote == 0 || cfg.minBenchmarkLiquidity == 0) revert IHoldfastVault.ZeroAmount();

        ParamBounds.validate(params_, cfg.tickSpacing);
        ParamBounds.validatePolicy(policy_, params_, cfg.tickSpacing);
        _params = params_;
        _policy = policy_;

        fee = cfg.fee;
        tickSpacing = cfg.tickSpacing;
        benchmarkHalfWidthTicks = cfg.benchmarkHalfWidthTicks;
        minRequestQuote = cfg.minRequestQuote;
        minBenchmarkLiquidity = cfg.minBenchmarkLiquidity;

        uint8 offset = EpochMath.offsetFor(IERC20Metadata(cfg.token1).decimals());
        shareDecimalsOffset = offset;
        virtualShares = EpochMath.virtualSharesFor(offset);

        poolId = PoolKey({
            currency0: Currency.wrap(cfg.token0),
            currency1: Currency.wrap(cfg.token1),
            fee: cfg.fee,
            tickSpacing: cfg.tickSpacing,
            hooks: IHooks(cfg.hook)
        }).toId();

        stableToken = address(new TrancheToken("Holdfast StableLP", "hfSTABLE", address(this)));
        activeToken = address(new TrancheToken("Holdfast ActiveLP", "hfACTIVE", address(this)));
    }

    // ─── Owner: lifecycle ─────────────────────────────────────────────────────────────────────────

    /// @notice Initializes the curated pool at `sqrtPriceX96` through the PoolManager (SPEC.md §5.2).
    /// @dev Once. The hook's `beforeInitialize` enforces `sender == vault` and the pool-key checks (SPEC.md
    ///      §4.2). Leaves the state `Uninitialized`: period 0 opens at `seed` (ADR-019).
    /// @custom:access Owner only
    /// @custom:emits PoolInitialized
    /// @param sqrtPriceX96 Initial pool price, Q64.96.
    function initialize(
        uint160 sqrtPriceX96
    ) external onlyOwner {
        if (poolInitialized) revert IHoldfastVault.AlreadyInitialized();
        poolInitialized = true;
        // Emitted before the call (a failure reverts everything), so a re-entrant hook cannot reorder the log.
        emit IHoldfastVault.PoolInitialized(poolId, sqrtPriceX96);
        // The returned tick is not needed: it is derivable from `sqrtPriceX96` and readable from `slot0`.
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.initialize(poolKey(), sqrtPriceX96);
    }

    /// @notice Seeds the vault once: creates both positions, mints seed ActiveLP shares to the owner, opens period
    ///         0 (SPEC.md §5.2, DEPLOYMENT.md §5, ADR-019).
    /// @dev Reverts `NotInitialized`, `AlreadySeeded`, `ZeroAmount`, `OracleUnavailable` (no fresh price),
    ///      `SpotDeviationTooHigh` (T-07), and `SeedTooSmall`. Pulls both tokens from the owner, who must have
    ///      approved this vault. `benchmarkBps` of each amount goes to the benchmark position, the rest to the
    ///      strategy position; leftovers become idle buckets. `J` is set to `A = V0 + B0` at the oracle price, so
    ///      `S + J + E == A` holds exactly, and shares are minted at the empty-tranche price (ADR-022, ADR-026).
    ///      Bond, `curatorActive` and `curatorLiable` arrive with M4.
    /// @custom:access Owner only, once
    /// @custom:emits Seeded
    /// @param amount0 Raw token0 units to contribute.
    /// @param amount1 Raw token1 units to contribute.
    /// @return activeSharesMinted ActiveLP shares minted to the owner (18 decimals).
    function seed(
        uint256 amount0,
        uint256 amount1
    ) external onlyOwner returns (uint256 activeSharesMinted) {
        if (!poolInitialized) revert IHoldfastVault.NotInitialized();
        if (state != PeriodState.Uninitialized) revert IHoldfastVault.AlreadySeeded();
        if (amount0 == 0 && amount1 == 0) revert IHoldfastVault.ZeroAmount();

        uint160 oracleSqrtPriceX96 = _freshOraclePrice();
        SeedPlan memory plan = _planSeed(amount0, amount1, oracleSqrtPriceX96);

        // Effects before interactions: a re-entrant `seed` sees `Open`.
        uint64 start = SafeCast.toUint64(block.timestamp);
        uint64 end = SafeCast.toUint64(block.timestamp + _params.periodLength);
        state = PeriodState.Open;
        periodIndex = 0;
        periodStart = start;
        periodEnd = end;
        vaultLower = plan.vaultLower;
        vaultUpper = plan.vaultUpper;
        benchLower = plan.benchLower;
        benchUpper = plan.benchUpper;

        // The unlock returns the callback's empty payload.
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_SEED, abi.encode(plan)));

        uint256 v0 = PositionValuation.valueOf(
            FrozenPosition(plan.vaultLower, plan.vaultUpper, plan.vaultLiquidity, 0, 0),
            _buckets.strategyIdle.amount0,
            _buckets.strategyIdle.amount1,
            oracleSqrtPriceX96
        );
        uint256 b0 = PositionValuation.valueOf(
            FrozenPosition(plan.benchLower, plan.benchUpper, plan.benchLiquidity, 0, 0),
            _buckets.benchmarkIdle.amount0,
            _buckets.benchmarkIdle.amount1,
            oracleSqrtPriceX96
        );
        _ledger = LedgerState({stableQuote: 0, activeQuote: v0 + b0, escrowQuote: 0, v0Quote: v0, b0Quote: b0});

        // Rounds down inside `sharesFor`: the seeder is never over-minted.
        activeSharesMinted = EpochMath.sharesFor(v0 + b0, 0, 0, virtualShares);
        TrancheToken(activeToken).mint(msg.sender, activeSharesMinted);

        IHoldfastHook(hook).setPeriod(0, end);
        IHoldfastHook(hook).setActiveRange(plan.vaultLower, plan.vaultUpper);

        // All external parties are trusted (owner-only, once, bound hook and PoolManager), and `state` was set to
        // `Open` before any call, so re-entry cannot repeat the seed.
        // forge-lint: disable-start(reentrancy-events)
        emit IHoldfastVault.Seeded(
            msg.sender, amount0, amount1, activeSharesMinted, plan.vaultLiquidity, plan.benchLiquidity
        );
        // forge-lint: disable-end(reentrancy-events)
    }

    // ─── Unlock ───────────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IUnlockCallback
    /// @dev Only the PoolManager may call, and the PoolManager only calls the account that called `unlock`, so
    ///      only vault-initiated unlocks reach this function. Every action ends with all deltas at zero.
    function unlockCallback(
        bytes calldata data
    ) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert IHoldfastVault.NotPoolManager();
        (uint8 action, bytes memory payload) = abi.decode(data, (uint8, bytes));
        if (action == ACTION_SEED) return _onSeed(abi.decode(payload, (SeedPlan)));
        revert IHoldfastVault.UnknownAction();
    }

    // ─── Views ────────────────────────────────────────────────────────────────────────────────────

    /// @notice The PoolManager.
    function poolManager() external view returns (address) {
        return address(POOL_MANAGER);
    }

    /// @notice The curated pool's key.
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: fee,
            tickSpacing: tickSpacing,
            hooks: IHooks(hook)
        });
    }

    /// @notice The running period.
    /// @return index Index of the running period.
    /// @return start Unix timestamp at which it opened.
    /// @return end Unix timestamp at which its boundary fires.
    function currentPeriod() external view returns (uint64 index, uint64 start, uint64 end) {
        return (periodIndex, periodStart, periodEnd);
    }

    /// @notice The ledger as of the last settlement (seed values until the first settlement).
    /// @return stableQuote S, quote units.
    /// @return activeQuote J, quote units.
    /// @return escrowQuote E (unvested), quote units.
    /// @return v0Quote V0, quote units.
    /// @return b0Quote B0, quote units.
    function ledger()
        external
        view
        returns (uint256 stableQuote, uint256 activeQuote, uint256 escrowQuote, uint256 v0Quote, uint256 b0Quote)
    {
        LedgerState memory l = _ledger;
        return (l.stableQuote, l.activeQuote, l.escrowQuote, l.v0Quote, l.b0Quote);
    }

    /// @notice The ERC-6909 bucket ledger (ARCHITECTURE.md §3).
    function buckets() external view returns (LedgerBuckets memory) {
        return _buckets;
    }

    /// @notice The owner-tunable parameters.
    function params() external view returns (Params memory) {
        return _params;
    }

    /// @notice The curator policy in force.
    function policy() external view returns (CuratorPolicy memory) {
        return _policy;
    }

    /// @notice The sum of every ledger bucket denominated in `currency` (ARCHITECTURE.md §3, I-01).
    /// @dev Equals the vault's ERC-6909 balance of `currency` in the PoolManager outside an unlock. Returns 0
    ///      for a currency that is not token0 or token1.
    /// @param currency token0 or token1 of the curated pool.
    /// @return amount Raw token units accounted to the vault.
    function accountedBalance(
        Currency currency
    ) external view returns (uint256 amount) {
        address token = Currency.unwrap(currency);
        LedgerBuckets memory b = _buckets;
        if (token == token0) {
            return uint256(b.strategyIdle.amount0) + b.benchmarkIdle.amount0 + b.pendingDeposit[0].amount0
                + b.pendingDeposit[1].amount0 + b.withdrawalPayout.amount0 + b.curatorPayable.amount0 + b.refund.amount0;
        }
        if (token == token1) {
            return uint256(b.strategyIdle.amount1) + b.benchmarkIdle.amount1 + b.pendingDeposit[0].amount1
                + b.pendingDeposit[1].amount1 + b.withdrawalPayout.amount1 + b.curatorPayable.amount1 + b.refund.amount1
                + b.bond1;
        }
        return 0;
    }

    // ─── Internal: seed ───────────────────────────────────────────────────────────────────────────

    /// @dev Reads the oracle under `try/catch`; reverts `OracleUnavailable` on failure, zero price, or a price
    ///      older than `maxOracleAge` (the vault owns staleness, ADR-018).
    function _freshOraclePrice() private view returns (uint160 sqrtPriceX96) {
        uint64 updatedAt = 0;
        try IPriceOracle(oracle).latestSqrtPrice() returns (uint160 p, uint64 t) {
            sqrtPriceX96 = p;
            updatedAt = t;
        } catch {
            revert IHoldfastVault.OracleUnavailable();
        }
        // forge-lint: disable-next-line(block-timestamp)
        if (sqrtPriceX96 == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > _params.maxOracleAge) {
            revert IHoldfastVault.OracleUnavailable();
        }
    }

    /// @dev Prices and sizes both seed positions (all reads; no state change). Liquidity is computed at the
    ///      pool's spot price because that is what the PoolManager charges; valuation uses the oracle (ADR-004).
    function _planSeed(
        uint256 amount0,
        uint256 amount1,
        uint160 oracleSqrtPriceX96
    ) private view returns (SeedPlan memory plan) {
        (uint160 spotSqrtPriceX96,,,) = POOL_MANAGER.getSlot0(poolId);
        uint256 deviation = PriceMath.deviationBps(spotSqrtPriceX96, oracleSqrtPriceX96);
        if (deviation > _params.maxOracleDeviationBps) revert IHoldfastVault.SpotDeviationTooHigh(deviation);

        uint256 required = 100 * minRequestQuote;
        uint256 value = PriceMath.valueInQuote(amount0, amount1, oracleSqrtPriceX96);
        if (value < required) revert IHoldfastVault.SeedTooSmall(value, required);

        plan.payer = msg.sender;
        plan.amount0 = amount0;
        plan.amount1 = amount1;

        // Rounds down: the benchmark never receives more than `benchmarkBps` of a contribution.
        plan.benchAmount0 = BpsMath.mulBpsDown(amount0, _params.benchmarkBps);
        plan.benchAmount1 = BpsMath.mulBpsDown(amount1, _params.benchmarkBps);
        plan.strategyAmount0 = amount0 - plan.benchAmount0;
        plan.strategyAmount1 = amount1 - plan.benchAmount1;

        (plan.benchLower, plan.benchUpper) =
            RangeLib.centredRange(oracleSqrtPriceX96, tickSpacing, benchmarkHalfWidthTicks);
        (plan.vaultLower, plan.vaultUpper) =
            RangeLib.centredRange(oracleSqrtPriceX96, tickSpacing, _policy.keeperHalfWidthTicks);

        plan.benchLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            spotSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(plan.benchLower),
            TickMath.getSqrtPriceAtTick(plan.benchUpper),
            plan.benchAmount0,
            plan.benchAmount1
        );
        if (plan.benchLiquidity < minBenchmarkLiquidity) {
            revert IHoldfastVault.SeedTooSmall(plan.benchLiquidity, minBenchmarkLiquidity);
        }
        plan.vaultLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            spotSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(plan.vaultLower),
            TickMath.getSqrtPriceAtTick(plan.vaultUpper),
            plan.strategyAmount0,
            plan.strategyAmount1
        );
        // A zero `vaultLiquidity` needs a strategy range over 99x wider than the benchmark's at an extreme price. It
        // is not checked here: adding zero liquidity to a new position makes the PoolManager revert
        // `CannotUpdateEmptyPosition`, so the seed fails atomically either way.
    }

    /// @dev SEED action: pull the owner's tokens into the PoolManager and park them as 6909 claims, add both
    ///      positions, pay for them by burning claims, and record what each side did not use as idle. Net delta
    ///      per currency is zero.
    function _onSeed(
        SeedPlan memory plan
    ) private returns (bytes memory) {
        PoolKey memory key = poolKey();
        _pullToClaims(key.currency0, plan.payer, plan.amount0);
        _pullToClaims(key.currency1, plan.payer, plan.amount1);

        (uint256 vaultUsed0, uint256 vaultUsed1) =
            _addLiquidity(key, plan.vaultLower, plan.vaultUpper, plan.vaultLiquidity, VAULT_SALT);
        (uint256 benchUsed0, uint256 benchUsed1) =
            _addLiquidity(key, plan.benchLower, plan.benchUpper, plan.benchLiquidity, BENCHMARK_SALT);

        _burnClaims(key.currency0, vaultUsed0 + benchUsed0);
        _burnClaims(key.currency1, vaultUsed1 + benchUsed1);

        // `getLiquidityForAmounts` never asks for more than the allotment (the real-valued requirement is at most
        // the integer allotment, so its round-up is too); the checked subtraction would panic if that ever broke.
        _buckets.strategyIdle = PairAmounts(
            (plan.strategyAmount0 - vaultUsed0).toUint128(), (plan.strategyAmount1 - vaultUsed1).toUint128()
        );
        _buckets.benchmarkIdle =
            PairAmounts((plan.benchAmount0 - benchUsed0).toUint128(), (plan.benchAmount1 - benchUsed1).toUint128());
        return "";
    }

    /// @dev `settle` an ERC-20 pulled from `from` and mint the credit as a 6909 claim for the vault. Reverts
    ///      `UnexpectedAmountSettled` if the PoolManager credited a different amount (fee-on-transfer, T-19).
    function _pullToClaims(
        Currency currency,
        address from,
        uint256 amount
    ) private {
        if (amount == 0) return;
        POOL_MANAGER.sync(currency);
        // `from` is the owner that called `seed` (captured in the plan), who approved this vault.
        // forge-lint: disable-next-line(arbitrary-send-erc20)
        IERC20(Currency.unwrap(currency)).safeTransferFrom(from, address(POOL_MANAGER), amount);
        uint256 paid = POOL_MANAGER.settle();
        if (paid != amount) revert IHoldfastVault.UnexpectedAmountSettled(currency, amount, paid);
        POOL_MANAGER.mint(address(this), currency.toId(), amount);
    }

    /// @dev Burns `amount` of the vault's 6909 claims, crediting the vault's delta.
    function _burnClaims(
        Currency currency,
        uint256 amount
    ) private {
        if (amount == 0) return;
        POOL_MANAGER.burn(address(this), currency.toId(), amount);
    }

    /// @dev Adds `liquidity` to a position and returns the amounts it owes. A new position owes only tokens
    ///      (no fees), so both deltas are `<= 0`; `SafeCast` reverts if a delta were ever positive.
    function _addLiquidity(
        PoolKey memory key,
        int24 lower,
        int24 upper,
        uint128 liquidity,
        bytes32 salt
    ) private returns (uint256 owed0, uint256 owed1) {
        // `feesAccrued` is always zero for a brand-new position and `callerDelta` already includes fees.
        // forge-lint: disable-start(unused-return)
        (BalanceDelta delta,) = POOL_MANAGER.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int256(uint256(liquidity)), salt: salt
            }),
            ""
        );
        // forge-lint: disable-end(unused-return)
        owed0 = (-int256(delta.amount0())).toUint256();
        owed1 = (-int256(delta.amount1())).toUint256();
    }

    // ─── Internal: construction helper ───────────────────────────────────────────────────────────

    /// @dev Reverts `ZeroAddress` for the zero address.
    function _nonZero(
        address a
    ) private pure returns (address) {
        if (a == address(0)) revert IHoldfastVault.ZeroAddress();
        return a;
    }
}
