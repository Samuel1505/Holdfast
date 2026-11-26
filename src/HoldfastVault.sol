// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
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
import {PoolReader} from "./libraries/PoolReader.sol";
import {PositionValuation} from "./libraries/PositionValuation.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {TrancheToken} from "./tokens/TrancheToken.sol";
import {
    CuratorPolicy,
    FrozenPosition,
    FrozenQuantities,
    LedgerBuckets,
    LedgerState,
    PairAmounts,
    Params,
    PeriodRecord,
    PeriodState,
    VaultConfig
} from "./types/HoldfastTypes.sol";

/// @title HoldfastVault
/// @notice Custody and accounting for one curated Uniswap v4 pool. M3: construction, pool initialisation, the unlock
///         dispatcher, the ERC-6909 bucket ledger, the one-time owner `seed`, the period freeze (`onBoundary`) and
///         `settlePeriod` up to the benchmark re-centre and redeploy (grading and the waterfall are M4/M5).
/// @dev SPEC.md §3.2, §5.2; ARCHITECTURE.md §2–§3; V4_INTEGRATION.md §6. Every asset the vault controls is a
///      liquidity position in the curated pool or an ERC-6909 claim owned by the vault inside the PoolManager;
///      it holds no ERC-20 balance between transactions (ARCHITECTURE.md §1.2). Value moves only inside
///      `unlockCallback`, and every unlock ends with all currency deltas at zero (`CurrencyNotSettled`
///      otherwise). The contract does not yet inherit `IHoldfastVault` because the settlement, epoch, curator
///      and bond surfaces land in M3–M8; every function it does expose matches the interface (ABI-pinned by
///      `HoldfastVault.t.sol`) and it will inherit the interface when the surface is complete.
contract HoldfastVault is IUnlockCallback, Ownable2Step, ReentrancyGuardTransient {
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

    /// @notice Lifecycle state of the running period.
    PeriodState public state;

    /// @notice Index of the running period; equals the open epoch index.
    uint64 public periodIndex;

    /// @notice Unix timestamp at which the running period's boundary fires.
    uint64 public periodEnd;

    /// @notice Whether `initialize` ran.
    bool public poolInitialized;

    /// @notice Strategy position range, `[vaultLower, vaultUpper)`.
    /// @dev `periodEnd`, `poolInitialized` and the four ticks share one slot, and `state` and `periodIndex` share the
    ///      slot after `Ownable2Step`'s `_pendingOwner`, so the freeze reads its period fields with two `SLOAD`s.
    int24 public vaultLower;
    int24 public vaultUpper;

    /// @notice Benchmark position range, `[benchLower, benchUpper)`.
    int24 public benchLower;
    int24 public benchUpper;

    /// @notice Unix timestamp at which the running period opened.
    uint64 public periodStart;

    /// @dev The hook's cumulative in-range seconds when the running period opened (ADR-017: it never resets).
    uint64 private _inRangeAtOpen;

    /// @notice Price oracle. Replaceable only through the timelocked flow added in M8 (PARAMETERS.md §3).
    address public oracle;

    /// @notice Guardian, who may pause (PARAMETERS.md §4).
    address public guardian;

    /// @notice The curator.
    address public curator;

    LedgerBuckets private _buckets;

    LedgerState private _ledger;
    Params private _params;
    CuratorPolicy private _policy;

    /// @dev Everything frozen at the latest boundary. Eight slots, written whole at every freeze and never zeroed;
    ///      valid for the running period only while `_frozen.periodIndex == periodIndex` (ADR-023).
    FrozenQuantities private _frozen;

    /// @dev Immutable per-period track record (SPEC.md §9.1), keyed by period index.
    mapping(uint64 index => PeriodRecord record) private _records;

    // ─── Types ────────────────────────────────────────────────────────────────────────────────────

    /// @notice Gas forwarded to the oracle read inside the freeze (ADR-027). Failure of any kind leaves the frozen
    ///         price at zero and never blocks the freeze.
    uint256 public constant ORACLE_GAS_CAP = 30_000;

    /// @dev Unlock action codes. Anything else reverts `UnknownAction`.
    uint8 private constant ACTION_SEED = 1;
    uint8 private constant ACTION_SETTLE = 2;

    /// @dev The one thing the settle unlock cannot compute itself: the new benchmark range, derived from the
    ///      settlement price before the unlock (SPEC.md §8.8). Liquidity is sized inside the unlock at spot.
    struct SettlePlan {
        int24 benchLower;
        int24 benchUpper;
    }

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

        uint160 oracleSqrtPriceX96 = _oraclePrice(gasleft());
        // forge-lint: disable-next-line(block-timestamp)
        if (oracleSqrtPriceX96 == 0) revert IHoldfastVault.OracleUnavailable();
        SeedPlan memory plan = _planSeed(amount0, amount1, oracleSqrtPriceX96);

        // Effects before interactions: `state` leaves `Uninitialized` before any external call, so a re-entrant `seed`
        // (for example from a hostile token) reverts `AlreadySeeded`; no separate reentrancy guard is needed here.
        uint64 start = _now64();
        uint64 end = _now64() + _params.periodLength;
        state = PeriodState.Open;
        periodIndex = 0;
        periodStart = start;
        periodEnd = end;
        vaultLower = plan.vaultLower;
        vaultUpper = plan.vaultUpper;
        benchLower = plan.benchLower;
        benchUpper = plan.benchUpper;
        _primeFrozenSlots();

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

    // ─── Periods: freeze and settlement ───────────────────────────────────────────────────────────

    /// @notice Freezes the running period's quantities. Called by the hook from `beforeSwap` on the first swap at or
    ///         after `periodEnd` (SPEC.md §5.1, ADR-006).
    /// @dev Runs inside a trader's unlock, so it only reads the PoolManager (one batched `extsload`, ADR-027) and
    ///      never calls a state-changing PoolManager function. Idempotent: a call when the period is already frozen
    ///      is a no-op. The oracle read is capped at `ORACLE_GAS_CAP`; failure leaves `frozenPrice` at zero.
    ///      Reverts `OnlyHook` for any other caller and `PeriodNotEnded` before `periodEnd`.
    /// @custom:access Hook only
    /// @custom:emits PeriodFrozen
    function onBoundary() external {
        if (msg.sender != hook) revert IHoldfastVault.OnlyHook(msg.sender);
        uint64 end = periodEnd;
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < end) revert IHoldfastVault.PeriodNotEnded(end);
        if (state != PeriodState.Open) return;
        _freeze();
    }

    /// @notice Closes the running period and opens the next (SPEC.md §8). M3 covers freeze-if-needed (§8.1), price
    ///         selection and the spot guard (§8.2), the benchmark re-centre (§8.8) and the redeploy and next-period
    ///         open (§8.9). Grading (§8.3), the waterfall (§8.4) and flows (§8.5-8.6) arrive with M4-M6, so the claim
    ///         ledger `S`, `J`, `E` is unchanged here.
    /// @dev Permissionless. Reverts `NotSeeded`, `PeriodNotEnded`, `OracleUnavailable` (no frozen price and no fresh
    ///      oracle price; the degraded path of §8.7 arrives with M6) and `SpotDeviationTooHigh` (T-07; a keeper
    ///      retries next block). If several periods elapsed with no swap and no settlement this closes exactly one,
    ///      covering the whole interval (SPEC.md §5). All liquidity movement happens in one unlock.
    /// @custom:emits PeriodFrozen (if the hook did not freeze first), PeriodSettled
    /// @return record The immutable record of the period that was closed.
    function settlePeriod() external nonReentrant returns (PeriodRecord memory record) {
        // `nonReentrant` blocks re-entry, and the only external parties (PoolManager, bound hook, owner-set oracle) are
        // trusted; state is written after the unlock because the unlock reads the pre-settlement ranges.
        // Freshness is age-based by design (ADR-018), so the timestamp comparisons are intended.
        // forge-lint: disable-start(reentrancy-no-eth,block-timestamp)
        if (state == PeriodState.Uninitialized) revert IHoldfastVault.NotSeeded();
        uint64 end = periodEnd;
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < end) revert IHoldfastVault.PeriodNotEnded(end);
        if (_frozen.periodIndex != periodIndex) _freeze();

        FrozenQuantities memory f = _frozen;
        // SPEC.md §8.2: the frozen price, else the oracle now. Both absent: the degraded path (§8.7) is M6, so M3
        // refuses and a keeper retries.
        uint160 price = f.frozenPrice != 0 ? f.frozenPrice : _oraclePrice(gasleft());
        if (price == 0) revert IHoldfastVault.OracleUnavailable();

        // Spot guard: every liquidity add below happens at spot, so spot must be near the settlement price.
        (uint160 spot,,,) = POOL_MANAGER.getSlot0(poolId);
        uint256 deviation = PriceMath.deviationBps(spot, price);
        if (deviation > _params.maxOracleDeviationBps) revert IHoldfastVault.SpotDeviationTooHigh(deviation);

        (int24 newBenchLower, int24 newBenchUpper) = RangeLib.centredRange(price, tickSpacing, benchmarkHalfWidthTicks);
        // The unlock returns the callback's empty payload.
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_SETTLE, abi.encode(SettlePlan(newBenchLower, newBenchUpper))));

        record = _closeAndOpen(f, price);
        // forge-lint: disable-end(reentrancy-no-eth,block-timestamp)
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
        if (action == ACTION_SETTLE) return _onSettle(abi.decode(payload, (SettlePlan)));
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

    /// @notice The quantities frozen at the latest boundary; valid for the running period only while
    ///         `periodIndex` equals the running period's index (ADR-023).
    function frozenQuantities() external view returns (FrozenQuantities memory) {
        return _frozen;
    }

    /// @notice The immutable record of a settled period; all zero for a period that has not settled.
    /// @param index Period index.
    function periodRecord(
        uint64 index
    ) external view returns (PeriodRecord memory) {
        return _records[index];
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

    /// @dev Reads the oracle with a gas cap and returns its price, or 0 if the call failed, returned malformed data,
    ///      or the reading is stale (the vault owns staleness, ADR-018). A low-level call decodes the reply by hand
    ///      because a `try` would not catch a malformed return (an ABI decode failure reverts the caller), and the
    ///      freeze must never fail because of the oracle (ADR-027).
    function _oraclePrice(
        uint256 gasCap
    ) private view returns (uint160) {
        address target = oracle;
        bytes4 selector = IPriceOracle.latestSqrtPrice.selector;
        bool ok = false;
        uint256 price = 0;
        uint256 updatedAt = 0;
        // Copy exactly two words of the reply, and only if the reply is exactly two words: no return bomb.
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            ok := staticcall(gasCap, target, ptr, 4, 0, 0)
            if iszero(eq(returndatasize(), 64)) { ok := 0 }
            if ok {
                returndatacopy(ptr, 0, 64)
                price := mload(ptr)
                updatedAt := mload(add(ptr, 32))
            }
        }
        if (!ok || price > type(uint160).max || updatedAt > type(uint64).max) return 0;
        // forge-lint: disable-start(unsafe-typecast)
        return PriceMath.isFresh(uint160(price), uint64(updatedAt), _now64(), _params.maxOracleAge) ? uint160(price) : 0;
        // forge-lint: disable-end(unsafe-typecast)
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

    /// @dev SEED action: pull the owner's tokens into the PoolManager and park them as 6909 claims, record each
    ///      side's allotment as idle, then add both positions; what a position takes leaves idle. Net delta per
    ///      currency is zero.
    function _onSeed(
        SeedPlan memory plan
    ) private returns (bytes memory) {
        PoolKey memory key = poolKey();
        _pullToClaims(key.currency0, plan.payer, plan.amount0);
        _pullToClaims(key.currency1, plan.payer, plan.amount1);

        _buckets.strategyIdle = PairAmounts(plan.strategyAmount0.toUint128(), plan.strategyAmount1.toUint128());
        _buckets.benchmarkIdle = PairAmounts(plan.benchAmount0.toUint128(), plan.benchAmount1.toUint128());

        // `getLiquidityForAmounts` never asks for more than the allotment (the real-valued requirement is at most
        // the integer allotment, so its round-up is too); the checked conversion would revert if that ever broke.
        (int256 d0, int256 d1) =
            _modify(key, plan.vaultLower, plan.vaultUpper, int256(uint256(plan.vaultLiquidity)), VAULT_SALT);
        _applyIdle(_buckets.strategyIdle, d0, d1);
        (d0, d1) = _modify(key, plan.benchLower, plan.benchUpper, int256(uint256(plan.benchLiquidity)), BENCHMARK_SALT);
        _applyIdle(_buckets.benchmarkIdle, d0, d1);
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

    /// @dev Modifies one vault position and immediately turns the resulting delta into 6909 claims (a credit is
    ///      minted, a debt is burned), so no delta stays open. Returns the signed per-currency amounts
    ///      (`> 0` received by the vault, `< 0` paid). `callerDelta` already includes fees (V4_INTEGRATION.md §5).
    function _modify(
        PoolKey memory key,
        int24 lower,
        int24 upper,
        int256 liquidityDelta,
        bytes32 salt
    ) private returns (int256 d0, int256 d1) {
        // `feesAccrued` is part of `callerDelta` and must not be counted twice. The PoolManager is trusted and these
        // calls only happen inside the vault's own unlock, so the range writes in `_onSettle` cannot be raced.
        // forge-lint: disable-start(unused-return,reentrancy-no-eth)
        (BalanceDelta delta,) = POOL_MANAGER.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: liquidityDelta, salt: salt}),
            ""
        );
        d0 = delta.amount0();
        d1 = delta.amount1();
        _claim(key.currency0, d0);
        _claim(key.currency1, d1);
        // forge-lint: disable-end(unused-return,reentrancy-no-eth)
    }

    /// @dev Credit (`d > 0`) becomes a claim minted to the vault; debt (`d < 0`) is paid by burning a claim.
    function _claim(
        Currency currency,
        int256 d
    ) private {
        // forge-lint: disable-start(reentrancy-no-eth)
        // `d` is a PoolManager `int128` delta widened to `int256`, so `d > 0` and `-d` for `d < 0` are non-negative
        // and cannot overflow: the narrowing casts need no check.
        // forge-lint: disable-start(unsafe-typecast)
        if (d > 0) POOL_MANAGER.mint(address(this), currency.toId(), uint256(d));
        else if (d < 0) POOL_MANAGER.burn(address(this), currency.toId(), uint256(-d));
        // forge-lint: disable-end(unsafe-typecast)
        // forge-lint: disable-end(reentrancy-no-eth)
    }

    /// @dev Adds a signed per-currency change to an idle bucket. Reverts (SafeCast) if a bucket would go negative or
    ///      past `uint128`, neither of which a correct ledger can produce.
    function _applyIdle(
        PairAmounts storage idle,
        int256 d0,
        int256 d1
    ) private {
        idle.amount0 = (SafeCast.toInt256(idle.amount0) + d0).toUint256().toUint128();
        idle.amount1 = (SafeCast.toInt256(idle.amount1) + d1).toUint256().toUint128();
    }

    // ─── Internal: freeze and settlement ──────────────────────────────────────────────────────────

    /// @dev Reads both positions through one `extsload`, copies the idle buckets and the capped oracle price into the
    ///      eight frozen slots, and moves the period to `Closing` (SPEC.md §5.1).
    function _freeze() private {
        // The event is emitted last, after the one external read; a re-entrant call cannot repeat the freeze because
        // `state` leaves `Open` in this same function and `onBoundary` is hook-only.
        // forge-lint: disable-start(reentrancy-events)
        uint64 index = periodIndex;
        (FrozenPosition memory v, FrozenPosition memory b) = PoolReader.readFreeze(
            POOL_MANAGER,
            poolId,
            address(this),
            PoolReader.PositionKey(vaultLower, vaultUpper, VAULT_SALT),
            PoolReader.PositionKey(benchLower, benchUpper, BENCHMARK_SALT)
        );
        PairAmounts memory strategy = _buckets.strategyIdle;
        PairAmounts memory benchmark = _buckets.benchmarkIdle;
        uint160 price = _oraclePrice(ORACLE_GAS_CAP);
        uint64 nowTs = _now64();

        _frozen = FrozenQuantities({
            vault: v,
            bench: b,
            strategyIdle0: strategy.amount0,
            strategyIdle1: strategy.amount1,
            benchIdle0: benchmark.amount0,
            benchIdle1: benchmark.amount1,
            frozenPrice: price,
            frozenAt: nowTs,
            periodIndex: index
        });
        state = PeriodState.Closing;
        emit IHoldfastVault.PeriodFrozen(index, nowTs, price);
        // forge-lint: disable-end(reentrancy-events)
    }

    /// @dev Writes a non-zero placeholder into every frozen slot so each later freeze overwrites non-zero slots (5k gas
    ///      each, not 20k) and the cost is stable (ADR-023). The placeholder's `periodIndex` is the maximum, which is
    ///      never the running period's, so it is never mistaken for a real freeze.
    function _primeFrozenSlots() private {
        _frozen = FrozenQuantities({
            vault: FrozenPosition(vaultLower, vaultUpper, 1, 1, 1),
            bench: FrozenPosition(benchLower, benchUpper, 1, 1, 1),
            strategyIdle0: 1,
            strategyIdle1: 1,
            benchIdle0: 1,
            benchIdle1: 1,
            frozenPrice: 1,
            frozenAt: 1,
            periodIndex: type(uint64).max
        });
    }

    /// @dev SETTLE action (SPEC.md §8.8, §8.9): remove all benchmark liquidity (collecting its fees) into idle, move the
    ///      benchmark range to the new oracle-centred one and add what the idle amounts allow; collect the strategy
    ///      position's fees into idle and add what the idle amounts allow to the strategy range. Liquidity is sized at
    ///      spot (what the PoolManager charges); the spot guard already ran. No swap. Net delta per currency is zero.
    function _onSettle(
        SettlePlan memory plan
    ) private returns (bytes memory) {
        // Runs inside the vault's own unlock, called only by the PoolManager (`unlockCallback`), so the range writes
        // between PoolManager calls cannot be raced.
        // forge-lint: disable-start(reentrancy-no-eth)
        PoolKey memory key = poolKey();
        (uint160 spot,,,) = POOL_MANAGER.getSlot0(poolId);

        // §8.8: benchmark.
        (uint128 benchLiquidity,,) =
            POOL_MANAGER.getPositionInfo(poolId, address(this), benchLower, benchUpper, BENCHMARK_SALT);
        if (benchLiquidity > 0) {
            (int256 d0, int256 d1) =
                _modify(key, benchLower, benchUpper, -int256(uint256(benchLiquidity)), BENCHMARK_SALT);
            _applyIdle(_buckets.benchmarkIdle, d0, d1);
        }
        // The new range is announced by `PeriodSettled` and read back through `benchLower`/`benchUpper`.
        // forge-lint: disable-start(missing-events-arithmetic)
        benchLower = plan.benchLower;
        benchUpper = plan.benchUpper;
        // forge-lint: disable-end(missing-events-arithmetic)
        _deployIdle(key, _buckets.benchmarkIdle, plan.benchLower, plan.benchUpper, BENCHMARK_SALT, spot);

        // §8.9: strategy. A zero-delta modify collects fees; it is only legal on a non-empty position.
        (uint128 vaultLiquidity,,) =
            POOL_MANAGER.getPositionInfo(poolId, address(this), vaultLower, vaultUpper, VAULT_SALT);
        if (vaultLiquidity > 0) {
            (int256 f0, int256 f1) = _modify(key, vaultLower, vaultUpper, 0, VAULT_SALT);
            _applyIdle(_buckets.strategyIdle, f0, f1);
        }
        _deployIdle(key, _buckets.strategyIdle, vaultLower, vaultUpper, VAULT_SALT, spot);
        // forge-lint: disable-end(reentrancy-no-eth)
        return "";
    }

    /// @dev Adds the most liquidity `idle` allows to `[lower, upper)` at `spot`; the unused remainder stays idle. A
    ///      zero amount of liquidity is skipped (adding zero to an empty position reverts in the PoolManager).
    function _deployIdle(
        PoolKey memory key,
        PairAmounts storage idle,
        int24 lower,
        int24 upper,
        bytes32 salt,
        uint160 spot
    ) private {
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), idle.amount0, idle.amount1
        );
        if (liquidity == 0) return;
        (int256 d0, int256 d1) = _modify(key, lower, upper, int256(uint256(liquidity)), salt);
        _applyIdle(idle, d0, d1);
    }

    /// @dev Builds and stores the closed period's record, re-bases `V0`/`B0` on live state, and opens the next period
    ///      (SPEC.md §8.9). `V1`/`B1` come from the frozen quantities at the settlement price; grade, fee and cover are
    ///      zero until M4.
    function _closeAndOpen(
        FrozenQuantities memory f,
        uint160 price
    ) private returns (PeriodRecord memory record) {
        uint64 closed = periodIndex;
        uint64 nowTs = _now64();
        // Only the cumulative in-range seconds are needed from the hook's stats.
        // forge-lint: disable-next-line(unused-return)
        (,, uint64 cumulativeInRange) = IHoldfastHook(hook).rangeStats();
        LedgerState memory l = _ledger;

        record = PeriodRecord({
            periodIndex: closed,
            periodStart: periodStart,
            settledAt: nowTs,
            curatorLiable: false,
            degraded: false,
            sqrtPriceX96: price,
            v0Quote: l.v0Quote,
            v1Quote: PositionValuation.valueOf(f.vault, f.strategyIdle0, f.strategyIdle1, price),
            b0Quote: l.b0Quote,
            b1Quote: PositionValuation.valueOf(f.bench, f.benchIdle0, f.benchIdle1, price),
            gradeQuote: 0,
            feeQuote: 0,
            coverEscrowQuote: 0,
            coverBondQuote: 0,
            stableQuote: l.stableQuote,
            activeQuote: l.activeQuote,
            escrowQuote: l.escrowQuote,
            inRangeSeconds: cumulativeInRange - _inRangeAtOpen,
            rebalanceCount: 0
        });
        _records[closed] = record;

        l.v0Quote = _liveValue(vaultLower, vaultUpper, VAULT_SALT, _buckets.strategyIdle, price);
        l.b0Quote = _liveValue(benchLower, benchUpper, BENCHMARK_SALT, _buckets.benchmarkIdle, price);
        _ledger = l;
        _inRangeAtOpen = cumulativeInRange;

        uint64 newEnd = _now64() + _params.periodLength;
        periodIndex = closed + 1;
        periodStart = nowTs;
        periodEnd = newEnd;
        state = PeriodState.Open;
        IHoldfastHook(hook).setPeriod(closed + 1, newEnd);
        IHoldfastHook(hook).setActiveRange(vaultLower, vaultUpper);

        // forge-lint: disable-start(reentrancy-events)
        emit IHoldfastVault.PeriodSettled(
            closed,
            price,
            record.v0Quote,
            record.v1Quote,
            record.b0Quote,
            record.b1Quote,
            0,
            0,
            0,
            0,
            l.stableQuote,
            l.activeQuote,
            l.escrowQuote
        );
        // forge-lint: disable-end(reentrancy-events)
    }

    /// @dev Value at `price` of the live position plus its idle bucket (ACCOUNTING.md §3.1).
    function _liveValue(
        int24 lower,
        int24 upper,
        bytes32 salt,
        PairAmounts storage idle,
        uint160 price
    ) private view returns (uint256) {
        return PositionValuation.valueOf(
            PositionValuation.freezePosition(POOL_MANAGER, poolId, address(this), lower, upper, salt),
            idle.amount0,
            idle.amount1,
            price
        );
    }

    /// @dev The current time as `uint64`. A unix timestamp fits in 64 bits for the next 5.8e11 years, so the narrowing
    ///      needs no check; one shared definition keeps the checked-cast revert path out of every call site.
    function _now64() private view returns (uint64) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(block.timestamp);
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
