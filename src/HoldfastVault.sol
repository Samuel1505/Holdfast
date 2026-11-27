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
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {IExtsload} from "./interfaces/IExtsload.sol";
import {IHoldfastHook} from "./interfaces/IHoldfastHook.sol";
import {IHoldfastSettlement} from "./interfaces/IHoldfastSettlement.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {EpochMath} from "./libraries/EpochMath.sol";
import {ParamBounds} from "./libraries/ParamBounds.sol";
import {PoolReader} from "./libraries/PoolReader.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {TrancheToken} from "./tokens/TrancheToken.sol";
import {
    BenchSwapInput,
    BenchSwapPlan,
    BondWithdrawal,
    CuratorPolicy,
    CuratorState,
    FrozenPosition,
    FrozenQuantities,
    GradeInput,
    GradeResult,
    LedgerBuckets,
    LedgerState,
    PairAmounts,
    Params,
    PeriodRecord,
    PeriodState,
    ReferencePool,
    SeedInput,
    SeedPlan,
    SettleInput,
    SwapSkipReason,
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
contract HoldfastVault is IUnlockCallback, IExtsload, Ownable2Step, ReentrancyGuardTransient {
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

    /// @notice The stateless `HoldfastSettlement` engine (ADR-031a). Set once at construction; no setter.
    IHoldfastSettlement public immutable settlement;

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

    /// @notice Salt of the strategy position (SPEC.md §3.2): `bytes32(uint256(1))`. An immutable rather than a constant so the
    ///         compiler keeps one copy of the position-modifying code instead of one per literal salt (ADR-031a).
    bytes32 public immutable VAULT_SALT;

    /// @notice Salt of the benchmark position (SPEC.md §3.2): `bytes32(uint256(2))`.
    bytes32 public immutable BENCHMARK_SALT;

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

    // The slots below are appended after `_records` so every slot the lens reads keeps its number (ADR-031a).

    /// @dev Curator seat: the period's curator and liability, `curatorActive`, `retired` (ADR-033). Slot 32.
    CuratorState private _cs;

    /// @dev The pending bond withdrawal, if any (ADR-033). Slots 33-34.
    BondWithdrawal private _bw;

    /// @dev The reference pool used by the benchmark re-centre swap, set at construction (ADR-032, ADR-033); its timelocked
    ///      replacement is M8 (PARAMETERS.md §3). A zero `tickSpacing` means none. Slot 35.
    ReferencePool private _ref;

    /// @dev The bond the curator must hold, `ceil(minBondBps x A)` at the last settlement or the seed (read by the bond
    ///      withdrawal checks and by the lens). Slot 36.
    uint256 private _requiredBond1;

    // ─── Types ────────────────────────────────────────────────────────────────────────────────────

    /// @notice Gas forwarded to the oracle read inside the freeze (ADR-027). Failure of any kind leaves the frozen
    ///         price at zero and never blocks the freeze.
    uint256 public constant ORACLE_GAS_CAP = 30_000;

    /// @dev Unlock action codes. Anything else reverts `UnknownAction`.
    uint8 private constant ACTION_SEED = 1;
    uint8 private constant ACTION_SETTLE = 2;
    uint8 private constant ACTION_BOND = 3;
    uint8 private constant ACTION_PAYOUT = 4;

    /// @notice Gas forwarded to the benchmark inventory swap on the reference pool (ADR-033). Failure of any kind skips
    ///         the swap and never blocks the settlement (CLAUDE.md rule 3).
    uint256 public constant REFERENCE_SWAP_GAS_CAP = 1_000_000;

    /// @dev What the settle unlock needs besides live state: the new benchmark range and the settlement price (SPEC.md
    ///      §8.8, derived before the unlock), the share of the pool that leaves as outflows and the bond drawn to cover a
    ///      skill loss (SPEC.md §8.3-§8.5). Liquidity is sized inside the unlock at spot.
    struct SettlePlan {
        int24 benchLower;
        int24 benchUpper;
        uint160 sqrtPriceX96;
        uint256 outflowFractionE18;
        uint256 coverBond1;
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
        VAULT_SALT = bytes32(uint256(1));
        BENCHMARK_SALT = bytes32(uint256(2));
        POOL_MANAGER = IPoolManager(_nonZero(cfg.poolManager));
        hook = _nonZero(cfg.hook);
        settlement = IHoldfastSettlement(_nonZero(cfg.settlement));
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

        if (cfg.referencePool.tickSpacing != 0) {
            // A configured reference pool needs a static fee below 100%, a positive spacing and a hook that is not ours
            // (PARAMETERS.md §3); its currencies are the curated pool's by construction.
            if (cfg.referencePool.hooks == cfg.hook) revert IHoldfastVault.ReferencePoolIsHoldfast();
            if (
                LPFeeLibrary.isDynamicFee(cfg.referencePool.fee) || cfg.referencePool.fee >= LPFeeLibrary.MAX_LP_FEE
                    || cfg.referencePool.tickSpacing < 0
            ) revert IHoldfastVault.InvalidFee(cfg.referencePool.fee);
        }
        _ref = cfg.referencePool;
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

        (uint256 v0, uint256 b0, uint256 required) = settlement.values(
            FrozenPosition(plan.vaultLower, plan.vaultUpper, plan.vaultLiquidity, 0, 0),
            _buckets.strategyIdle,
            FrozenPosition(plan.benchLower, plan.benchUpper, plan.benchLiquidity, 0, 0),
            _buckets.benchmarkIdle,
            oracleSqrtPriceX96,
            _params.minBondBps
        );
        _ledger = LedgerState({stableQuote: 0, activeQuote: v0 + b0, escrowQuote: 0, v0Quote: v0, b0Quote: b0});
        _openCurator(required);

        // `EpochMath.sharesFor(value, 0, 0, virtualShares)` is `value x virtualShares` exactly (the empty-tranche price,
        // ADR-022): the seeder is never over-minted.
        activeSharesMinted = (v0 + b0) * virtualShares;
        TrancheToken(activeToken).mint(msg.sender, activeSharesMinted);

        _syncHook(0, end, plan.vaultLower, plan.vaultUpper);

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

        // Spot guard and the new benchmark range, from the engine (SPEC.md §8.2, §8.8).
        (uint160 spot,,,) = POOL_MANAGER.getSlot0(poolId);
        (int24 newBenchLower, int24 newBenchUpper) = settlement.planSettle(
            SettleInput({
                sqrtPriceX96: price,
                spotSqrtPriceX96: spot,
                tickSpacing: tickSpacing,
                benchmarkHalfWidthTicks: benchmarkHalfWidthTicks,
                maxOracleDeviationBps: _params.maxOracleDeviationBps
            })
        );

        // Grade, fee, cover and the outflow fraction, from the engine (SPEC.md §8.3-§8.5).
        LedgerState memory l = _ledger;
        GradeResult memory g = settlement.grade(_gradeInput(f, price, l));

        bytes memory vested = POOL_MANAGER.unlock(
            abi.encode(
                ACTION_SETTLE,
                abi.encode(
                    SettlePlan(newBenchLower, newBenchUpper, price, g.outflowFractionE18, g.record.coverBondQuote)
                )
            )
        );
        record = _closeAndOpen(price, l, g, abi.decode(vested, (PairAmounts)));
        // forge-lint: disable-end(reentrancy-no-eth,block-timestamp)
    }

    // ─── Bond, curator, reference pool ────────────────────────────────────────────────────────────

    /// @notice Posts bond in token1 (SPEC.md §7.5). Anyone may post; allowed before `seed`.
    /// @dev Pulls from `msg.sender`, who must have approved this vault, and parks the tokens as a 6909 claim. Reverts
    ///      `ZeroAmount` and `UnexpectedAmountSettled` (fee-on-transfer token, T-19). Takes effect on `curatorActive` at the
    ///      next settlement.
    /// @custom:access Anyone
    /// @custom:emits BondPosted
    /// @param amount1 Raw token1 units.
    function postBond(
        uint256 amount1
    ) external nonReentrant {
        if (amount1 == 0) revert IHoldfastVault.ZeroAmount();
        // The unlock returns the callback's empty payload.
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_BOND, abi.encode(msg.sender, amount1)));
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.BondPosted(msg.sender, amount1, _buckets.bond1);
    }

    /// @notice Requests a bond withdrawal, executable after `bondUnlockPeriods` settlements (SPEC.md §7.5).
    /// @dev Reverts `OnlyCurator`, `ZeroAmount`, `BondWithdrawalPending`, `InsufficientBond`, and `BondBelowMinimum` unless
    ///      retired. One request at a time; the amount is not reserved, so a loss in the delay reduces what is paid.
    /// @custom:access Curator only
    /// @custom:emits BondWithdrawalRequested
    /// @param amount1 Raw token1 units.
    function requestBondWithdrawal(
        uint256 amount1
    ) external {
        if (msg.sender != curator) revert IHoldfastVault.OnlyCurator(msg.sender);
        if (amount1 == 0) revert IHoldfastVault.ZeroAmount();
        if (_bw.amount1 != 0) revert IHoldfastVault.BondWithdrawalPending();
        uint256 bond = _buckets.bond1;
        if (amount1 > bond) revert IHoldfastVault.InsufficientBond(amount1, bond);
        if (!_cs.retired) {
            uint256 required = _requiredBond1;
            if (bond - amount1 < required) revert IHoldfastVault.BondBelowMinimum(bond - amount1, required);
        }
        uint64 ready = periodIndex + _params.bondUnlockPeriods;
        _bw = BondWithdrawal({to: msg.sender, readyPeriodIndex: ready, amount1: amount1.toUint128()});
        emit IHoldfastVault.BondWithdrawalRequested(amount1, ready);
    }

    /// @notice Pays out a matured bond withdrawal to the account that requested it (SPEC.md §7.5, ADR-033).
    /// @dev Reverts `NoPendingBondWithdrawal`, `OnlyCurator` (not the requester) and `BondWithdrawalNotReady`. Pays
    ///      `min(pending, bond1)` and, unless retired, no more than `bond1 - requiredBond`; the request is then cleared. A
    ///      skill loss covered during the delay has already reduced `bond1`, so it is deducted first.
    /// @custom:access The requester
    /// @custom:emits BondWithdrawn
    function executeBondWithdrawal() external nonReentrant {
        BondWithdrawal memory w = _bw;
        if (w.amount1 == 0) revert IHoldfastVault.NoPendingBondWithdrawal();
        if (msg.sender != w.to) revert IHoldfastVault.OnlyCurator(msg.sender);
        if (periodIndex < w.readyPeriodIndex) revert IHoldfastVault.BondWithdrawalNotReady(w.readyPeriodIndex);

        uint256 bond = _buckets.bond1;
        uint256 pay = w.amount1 < bond ? w.amount1 : bond;
        if (!_cs.retired) {
            uint256 required = _requiredBond1;
            uint256 spare = bond > required ? bond - required : 0;
            if (pay > spare) pay = spare;
        }
        delete _bw;
        _buckets.bond1 = bond - pay;
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_PAYOUT, abi.encode(w.to, uint256(0), pay)));
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.BondWithdrawn(w.to, pay);
    }

    /// @notice Sets `curatorActive = false` for future periods; liability for the running period is kept (ADR-010).
    /// @dev Reverts `OnlyCurator` and `AlreadyRetired`. The bond stays locked for `bondUnlockPeriods` more settlements.
    /// @custom:access Curator only
    /// @custom:emits CuratorRetired, CuratorStatusChanged
    function retire() external {
        if (msg.sender != curator) revert IHoldfastVault.OnlyCurator(msg.sender);
        if (_cs.retired) revert IHoldfastVault.AlreadyRetired();
        bool wasActive = _cs.active;
        _cs.retired = true;
        _cs.active = false;
        emit IHoldfastVault.CuratorRetired(msg.sender);
        if (wasActive) emit IHoldfastVault.CuratorStatusChanged(msg.sender, false);
    }

    /// @notice Replaces the curator; allowed only while `curatorActive == false` (SPEC.md §7.7, ADR-033).
    /// @dev Reverts `ZeroAddress` and `CuratorStillActive`. The running period's liability and fee stay with the curator that
    ///      opened it; the new curator is not active until the next settlement finds the bond sufficient.
    /// @custom:access Owner only
    /// @custom:emits CuratorReplaced
    /// @param newCurator The new curator.
    function replaceCurator(
        address newCurator
    ) external onlyOwner {
        if (newCurator == address(0)) revert IHoldfastVault.ZeroAddress();
        if (_cs.active) revert IHoldfastVault.CuratorStillActive();
        // The seat must hold no fee claim, so no fee can pass to the successor (ADR-033): escrow vests at the next settlement
        // of an inactive curator, and anyone may flush the vested balance with `claimCuratorFees`.
        if (_ledger.escrowQuote != 0 || _buckets.curatorPayable.amount0 != 0 || _buckets.curatorPayable.amount1 != 0) {
            revert IHoldfastVault.CuratorFeesOutstanding();
        }
        address old = curator;
        curator = newCurator;
        _cs.retired = false;
        emit IHoldfastVault.CuratorReplaced(old, newCurator);
    }

    /// @notice Pays the vested curator fees to the curator (SPEC.md §7.6).
    /// @dev Callable by anyone: the recipient is always `curator`, and there is no recipient parameter (CLAUDE.md rule 7), so
    ///      anyone may flush the balance, which lets the owner clear it before a replacement (ADR-033). Reverts `ZeroAmount`
    ///      if nothing has vested.
    /// @custom:access Anyone; pays the curator
    /// @custom:emits CuratorFeesClaimed
    function claimCuratorFees() external nonReentrant {
        PairAmounts memory p = _buckets.curatorPayable;
        if (p.amount0 == 0 && p.amount1 == 0) revert IHoldfastVault.ZeroAmount();
        delete _buckets.curatorPayable;
        address to = curator;
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_PAYOUT, abi.encode(to, uint256(p.amount0), uint256(p.amount1))));
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.CuratorFeesClaimed(to, p.amount0, p.amount1);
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
        if (action == ACTION_BOND) {
            (address payer, uint256 amount) = abi.decode(payload, (address, uint256));
            _pullToClaims(Currency.wrap(token1), payer, amount);
            _buckets.bond1 += amount;
            return "";
        }
        if (action == ACTION_PAYOUT) {
            (address to, uint256 amount0, uint256 amount1) = abi.decode(payload, (address, uint256, uint256));
            _payOut(Currency.wrap(token0), to, amount0);
            _payOut(Currency.wrap(token1), to, amount1);
            return "";
        }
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

    /// @inheritdoc IExtsload
    function extsload(
        bytes32 startSlot,
        uint256 nSlots
    ) external view returns (bytes32[] memory values) {
        assembly ("memory-safe") {
            values := mload(0x40)
            mstore(values, nSlots)
            let end := add(add(values, 0x20), shl(5, nSlots))
            mstore(0x40, end)
            let out := add(values, 0x20)
            for {} lt(out, end) {
                out := add(out, 0x20)
                startSlot := add(startSlot, 1)
            } { mstore(out, sload(startSlot)) }
        }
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

    /// @dev Prices and sizes both seed positions in the engine (ADR-031a); the vault supplies spot and the parameters.
    function _planSeed(
        uint256 amount0,
        uint256 amount1,
        uint160 oracleSqrtPriceX96
    ) private view returns (SeedPlan memory plan) {
        (uint160 spotSqrtPriceX96,,,) = POOL_MANAGER.getSlot0(poolId);
        plan = settlement.planSeed(
            SeedInput({
                amount0: amount0,
                amount1: amount1,
                oracleSqrtPriceX96: oracleSqrtPriceX96,
                spotSqrtPriceX96: spotSqrtPriceX96,
                tickSpacing: tickSpacing,
                benchmarkHalfWidthTicks: benchmarkHalfWidthTicks,
                keeperHalfWidthTicks: _policy.keeperHalfWidthTicks,
                benchmarkBps: _params.benchmarkBps,
                maxOracleDeviationBps: _params.maxOracleDeviationBps,
                minRequestQuote: minRequestQuote,
                minBenchmarkLiquidity: minBenchmarkLiquidity
            })
        );
        plan.payer = msg.sender;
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
        _buckets.strategyIdle = _buckets.strategyIdle = _applyIdle(_buckets.strategyIdle, d0, d1);
        (d0, d1) = _modify(key, plan.benchLower, plan.benchUpper, int256(uint256(plan.benchLiquidity)), BENCHMARK_SALT);
        _buckets.benchmarkIdle = _buckets.benchmarkIdle = _applyIdle(_buckets.benchmarkIdle, d0, d1);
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
        // forge-lint: disable-start(unused-return,reentrancy-no-eth,calls-loop)
        // forge-lint: disable-next-line(calls-loop)
        (BalanceDelta delta,) = POOL_MANAGER.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: liquidityDelta, salt: salt}),
            ""
        );
        d0 = delta.amount0();
        d1 = delta.amount1();
        _claim(key.currency0, d0);
        _claim(key.currency1, d1);
        // forge-lint: disable-end(unused-return,reentrancy-no-eth,calls-loop)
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
        // forge-lint: disable-next-line(calls-loop)
        if (d > 0) POOL_MANAGER.mint(address(this), currency.toId(), uint256(d));
        // forge-lint: disable-next-line(calls-loop)
        else if (d < 0) POOL_MANAGER.burn(address(this), currency.toId(), uint256(-d));
        // forge-lint: disable-end(unsafe-typecast)
        // forge-lint: disable-end(reentrancy-no-eth)
    }

    /// @dev Adds a signed per-currency change to an idle balance held in memory (one copy serves every bucket). Reverts
    ///      (SafeCast) if a bucket would go negative or past `uint128`, neither of which a correct ledger can produce.
    function _applyIdle(
        PairAmounts memory idle,
        int256 d0,
        int256 d1
    ) private pure returns (PairAmounts memory) {
        return PairAmounts(
            (SafeCast.toInt256(idle.amount0) + d0).toUint256().toUint128(),
            (SafeCast.toInt256(idle.amount1) + d1).toUint256().toUint128()
        );
    }

    // ─── Internal: curator, bond, reference pool ──────────────────────────────────────────────────

    /// @dev Captures the curator, `curatorActive` and `curatorLiable` for a period that opens needing `required` bond
    ///      (`ceil(minBondBps x A)`, SPEC.md §5.2, §8.9). A curator who retired before the first period opens is not active.
    function _openCurator(
        uint256 required
    ) private {
        bool active = !_cs.retired && _buckets.bond1 >= required;
        _requiredBond1 = required;
        // forge-lint: disable-next-line(reentrancy-events)
        if (active != _cs.active) emit IHoldfastVault.CuratorStatusChanged(curator, active);
        _cs.periodCurator = curator;
        _cs.active = active;
        _cs.liable = active;
    }

    /// @dev Burns a claim of `currency` and sends the tokens to `to`; the burn's credit pays the `take`'s debt.
    function _payOut(
        Currency currency,
        address to,
        uint256 amount
    ) private {
        if (amount == 0) return;
        POOL_MANAGER.burn(address(this), currency.toId(), amount);
        POOL_MANAGER.take(currency, to, amount);
    }

    /// @dev The engine's inputs for grading the period just frozen (SPEC.md §8.3). Only an escrow earned by the curator that
    ///      is liable now may be clawed back (ADR-033).
    function _gradeInput(
        FrozenQuantities memory f,
        uint160 price,
        LedgerState memory l
    ) private view returns (GradeInput memory i) {
        i.frozen = f;
        i.sqrtPriceX96 = price;
        i.ledger = l;
        i.liable = _cs.liable;
        // A curator replaced mid-period earns no fee for it, though a loss still falls on the bond (ADR-033).
        i.feeEligible = _cs.periodCurator == curator;
        i.bond1 = _buckets.bond1;
        i.performanceFeeBps = _params.performanceFeeBps;
        i.bondCoverCapBps = _params.bondCoverCapBps;
        i.periodIndex = periodIndex;
        i.periodStart = periodStart;
        i.settledAt = _now64();
        // Only the cumulative in-range seconds are needed from the hook's stats.
        // forge-lint: disable-next-line(unused-return)
        (,, uint64 cumulativeInRange) = IHoldfastHook(hook).rangeStats();
        i.inRangeSeconds = cumulativeInRange - _inRangeAtOpen;
    }

    /// @dev The reference pool's key: the curated currencies with the stored fee, spacing and hook.
    function _referenceKey(
        ReferencePool memory r
    ) private view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: r.fee,
            tickSpacing: r.tickSpacing,
            hooks: IHooks(r.hooks)
        });
    }

    // ─── Internal: freeze and settlement ──────────────────────────────────────────────────────────

    /// @dev Reads both positions through one `extsload`, copies the idle buckets and the capped oracle price into the
    ///      eight frozen slots, and moves the period to `Closing` (SPEC.md §5.1).
    function _freeze() private {
        // The event is emitted last, after the one external read; a re-entrant call cannot repeat the freeze because
        // `state` leaves `Open` in this same function and `onBoundary` is hook-only.
        // forge-lint: disable-start(reentrancy-events)
        uint64 index = periodIndex;
        (FrozenPosition memory v, FrozenPosition memory b) = _readPositions();
        // A non-constant cap keeps the compiler from cloning `_oraclePrice` for this call site (ADR-031a: one copy).
        uint160 price = _oraclePrice(gasleft() < ORACLE_GAS_CAP ? gasleft() : ORACLE_GAS_CAP);
        uint64 nowTs = _now64();

        // The eight words of `FrozenQuantities` (slot layout in `HoldfastTypes`), packed directly: the idle buckets are already
        // stored in the frozen layout (`amount0` low, `amount1` high), so they are copied word for word (ADR-023).
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 vaultWord = uint256(uint24(v.lower)) | (uint256(uint24(v.upper)) << 24) | (uint256(v.liquidity) << 48);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 benchWord = uint256(uint24(b.lower)) | (uint256(uint24(b.upper)) << 24) | (uint256(b.liquidity) << 48);
        uint256 vaultFees = uint256(v.fees0) | (uint256(v.fees1) << 128);
        uint256 benchFees = uint256(b.fees0) | (uint256(b.fees1) << 128);
        uint256 priceWord = uint256(price) | (uint256(nowTs) << 160);
        assembly ("memory-safe") {
            let base := _frozen.slot
            sstore(base, vaultWord)
            sstore(add(base, 1), vaultFees)
            sstore(add(base, 2), benchWord)
            sstore(add(base, 3), benchFees)
            sstore(add(base, 4), sload(_buckets.slot))
            sstore(add(base, 5), sload(add(_buckets.slot, 1)))
            sstore(add(base, 6), priceWord)
            sstore(add(base, 7), index)
        }
        state = PeriodState.Closing;
        emit IHoldfastVault.PeriodFrozen(index, nowTs, price);
        // forge-lint: disable-end(reentrancy-events)
    }

    /// @dev Writes a non-zero placeholder into every frozen slot so each later freeze overwrites non-zero slots (5k gas
    ///      each, not 20k) and the cost is stable (ADR-023). The placeholder's `periodIndex` is the maximum, which is
    ///      never the running period's, so it is never mistaken for a real freeze.
    function _primeFrozenSlots() private {
        // The eight words of `FrozenQuantities` (ACCOUNTING.md §3.4, slot layout in `HoldfastTypes`), written directly: every
        // amount is 1, so `fees1`, `strategyIdle1` and `benchIdle1` sit at bit 128 and `frozenAt` at bit 160.
        uint256 one = 1;
        uint256 pair = one | (one << 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 vaultWord = uint256(uint24(vaultLower)) | (uint256(uint24(vaultUpper)) << 24) | (one << 48);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 benchWord = uint256(uint24(benchLower)) | (uint256(uint24(benchUpper)) << 24) | (one << 48);
        uint256 priceWord = one | (one << 160);
        uint256 indexWord = type(uint64).max;
        assembly ("memory-safe") {
            let base := _frozen.slot
            sstore(base, vaultWord)
            sstore(add(base, 1), pair)
            sstore(add(base, 2), benchWord)
            sstore(add(base, 3), pair)
            sstore(add(base, 4), pair)
            sstore(add(base, 5), pair)
            sstore(add(base, 6), priceWord)
            sstore(add(base, 7), indexWord)
        }
    }

    /// @dev SETTLE action (SPEC.md §8.3-§8.9, ACCOUNTING.md §5-§8): collect both positions' fees into idle; draw the bond
    ///      the engine ordered into strategy idle; pay out the vesting escrow in kind (`f` of each position and idle bucket);
    ///      remove the rest of the benchmark, re-centre it, balance its inventory with the reference-pool swap (ADR-032) and
    ///      add what the balances allow; add what the strategy idle allows to the strategy range. Liquidity is sized at spot
    ///      (what the PoolManager charges); the spot guard already ran. Returns the amounts paid to `curatorPayable`. Net
    ///      delta per currency is zero.
    function _onSettle(
        SettlePlan memory plan
    ) private returns (bytes memory) {
        // Runs inside the vault's own unlock, called only by the PoolManager (`unlockCallback`), so the range writes
        // between PoolManager calls cannot be raced.
        // forge-lint: disable-start(reentrancy-no-eth)
        PoolKey memory key = poolKey();
        (uint160 spot,,,) = POOL_MANAGER.getSlot0(poolId);
        // One batched read of both live positions (before either is modified).
        (FrozenPosition memory live, FrozenPosition memory liveBench) = _readPositions();
        uint256 f = plan.outflowFractionE18;

        // Collect fees into idle first: a partial removal would otherwise pay out the position's whole accrued fee, not its
        // share. A zero-delta modify is only legal on a non-empty position.
        if (live.liquidity > 0) {
            (int256 f0, int256 f1) = _modify(key, vaultLower, vaultUpper, 0, VAULT_SALT);
            _buckets.strategyIdle = _applyIdle(_buckets.strategyIdle, f0, f1);
        }
        if (f > 0 && liveBench.liquidity > 0) {
            (int256 b0, int256 b1) = _modify(key, benchLower, benchUpper, 0, BENCHMARK_SALT);
            _buckets.benchmarkIdle = _applyIdle(_buckets.benchmarkIdle, b0, b1);
        }

        // Skill loss: the bond tokens enter the managed pool before the outflow fraction is applied (A1' = A1 + coverBond).
        if (plan.coverBond1 > 0) {
            _buckets.bond1 -= plan.coverBond1;
            _buckets.strategyIdle.amount1 += plan.coverBond1.toUint128();
        }

        // Vesting escrow leaves in kind (M6 adds withdrawals to the same fraction).
        PairAmounts memory vested;
        uint128 removedBench;
        if (f > 0) (vested, removedBench) = _payOutVested(key, f, live.liquidity, liveBench.liquidity);

        // §8.8: benchmark. What is left of it comes out, its range moves, its inventory is balanced and it is re-added.
        // forge-lint: disable-next-line(uninitialized-local)
        uint128 benchLeft = liveBench.liquidity - removedBench;
        if (benchLeft > 0) {
            (int256 d0, int256 d1) = _modify(key, benchLower, benchUpper, -int256(uint256(benchLeft)), BENCHMARK_SALT);
            _buckets.benchmarkIdle = _applyIdle(_buckets.benchmarkIdle, d0, d1);
        }
        // The new range is announced by `PeriodSettled` and read back through `benchLower`/`benchUpper`.
        // forge-lint: disable-start(missing-events-arithmetic)
        benchLower = plan.benchLower;
        benchUpper = plan.benchUpper;
        // forge-lint: disable-end(missing-events-arithmetic)
        _balanceBenchmark(key, plan);

        // Redeploy what the balances allow: the benchmark (§8.8) and then the strategy (§8.9). One loop keeps one copy of
        // `_deployIdle`.
        for (uint256 i; i < 2; ++i) {
            bool bench = i == 0;
            _deployIdle(key, bench, bench ? plan.benchLower : vaultLower, bench ? plan.benchUpper : vaultUpper, spot);
        }
        // forge-lint: disable-end(reentrancy-no-eth)
        return abi.encode(vested);
    }

    /// @dev Pays out the fraction `f` of both positions' liquidity and of both idle buckets, as the engine plans it, crediting the
    ///      tokens to `curatorPayable` (ACCOUNTING.md §8.3: the part of an outflow that is not withdrawers'). Returns the benchmark liquidity it removed, which the caller must not remove again.
    function _payOutVested(
        PoolKey memory key,
        uint256 f,
        uint128 vaultLiquidity,
        uint128 benchLiquidity
    ) private returns (PairAmounts memory vested, uint128 removeBench) {
        uint128 removeVault;
        PairAmounts memory takeS;
        PairAmounts memory takeB;
        (removeVault, removeBench, takeS, takeB) =
            settlement.planOutflow(f, vaultLiquidity, benchLiquidity, _buckets.strategyIdle, _buckets.benchmarkIdle);
        uint256 v0;
        uint256 v1;
        // A removal returns non-negative deltas, so the narrowing casts below cannot change a value.
        // forge-lint: disable-start(unsafe-typecast)
        if (removeVault > 0) {
            (int256 d0, int256 d1) = _modify(key, vaultLower, vaultUpper, -int256(uint256(removeVault)), VAULT_SALT);
            // forge-lint: disable-next-line(uninitialized-local)
            v0 += uint256(d0);
            // forge-lint: disable-next-line(uninitialized-local)
            v1 += uint256(d1);
        }
        if (removeBench > 0) {
            (int256 d0, int256 d1) = _modify(key, benchLower, benchUpper, -int256(uint256(removeBench)), BENCHMARK_SALT);
            v0 += uint256(d0);
            v1 += uint256(d1);
        }
        _buckets.strategyIdle =
            _applyIdle(_buckets.strategyIdle, -int256(uint256(takeS.amount0)), -int256(uint256(takeS.amount1)));
        _buckets.benchmarkIdle =
            _applyIdle(_buckets.benchmarkIdle, -int256(uint256(takeB.amount0)), -int256(uint256(takeB.amount1)));
        // forge-lint: disable-end(unsafe-typecast)
        v0 += uint256(takeS.amount0) + takeB.amount0;
        v1 += uint256(takeS.amount1) + takeB.amount1;

        vested = PairAmounts(v0.toUint128(), v1.toUint128());
        PairAmounts storage payable_ = _buckets.curatorPayable;
        payable_.amount0 += vested.amount0;
        payable_.amount1 += vested.amount1;
    }

    /// @dev ADR-032: balances `benchmarkIdle` into the ratio the new benchmark range needs, by the engine's deterministic
    ///      plan, with a swap on the reference pool. Every refusal, and any failure of the swap itself, skips it and emits
    ///      `BenchmarkSwapSkipped`; nothing here can revert a settlement (CLAUDE.md rule 3).
    function _balanceBenchmark(
        PoolKey memory key,
        SettlePlan memory plan
    ) private {
        ReferencePool memory r = _ref;
        PoolKey memory refKey = _referenceKey(r);
        uint160 refSpot;
        if (r.tickSpacing != 0) (refSpot,,,) = POOL_MANAGER.getSlot0(refKey.toId());
        PairAmounts memory idle = _buckets.benchmarkIdle;
        BenchSwapPlan memory sp = settlement.planBenchmarkSwap(
            BenchSwapInput({
                sqrtPriceX96: plan.sqrtPriceX96,
                lower: plan.benchLower,
                upper: plan.benchUpper,
                idle0: idle.amount0,
                idle1: idle.amount1,
                // forge-lint: disable-next-line(uninitialized-local)
                refSpotSqrtPriceX96: refSpot,
                refFee: r.fee,
                maxOracleDeviationBps: _params.maxOracleDeviationBps,
                maxSwapSlippageBps: _params.maxSwapSlippageBps
            })
        );
        uint64 index = periodIndex;
        uint8 reason = uint8(sp.skip);
        if (sp.skip == SwapSkipReason.None) {
            // An exact-input swap of at most the idle amount, bounded by the price limit; a reverting hook or a pool that
            // burns its gas costs only this swap.
            // forge-lint: disable-start(reentrancy-no-eth)
            try POOL_MANAGER.swap{gas: REFERENCE_SWAP_GAS_CAP}(
                refKey,
                SwapParams({
                    zeroForOne: sp.zeroForOne,
                    amountSpecified: -SafeCast.toInt256(sp.amountIn),
                    sqrtPriceLimitX96: sp.sqrtPriceLimitX96
                }),
                ""
            ) returns (
                BalanceDelta delta
            ) {
                int256 d0 = delta.amount0();
                int256 d1 = delta.amount1();
                _claim(key.currency0, d0);
                _claim(key.currency1, d1);
                _buckets.benchmarkIdle = _applyIdle(_buckets.benchmarkIdle, d0, d1);
                // forge-lint: disable-start(unsafe-typecast)
                // The input leg is a debt (negative) and the output leg a credit (non-negative).
                uint256 amountIn = uint256(-(sp.zeroForOne ? d0 : d1));
                uint256 amountOut = uint256(sp.zeroForOne ? d1 : d0);
                // forge-lint: disable-end(unsafe-typecast)
                if (amountIn != 0) {
                    // forge-lint: disable-next-line(reentrancy-events)
                    emit IHoldfastVault.BenchmarkSwapped(index, sp.zeroForOne, amountIn, amountOut);
                    return;
                }
                reason = uint8(SwapSkipReason.PriceLimitReached);
            } catch {
                reason = uint8(SwapSkipReason.SwapFailed);
            }
            // forge-lint: disable-end(reentrancy-no-eth)
        }
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.BenchmarkSwapSkipped(index, reason);
    }

    /// @dev Adds the most liquidity the idle balance of the benchmark (`bench`) or the strategy allows to `[lower, upper)` at
    ///      `spot`; the unused remainder stays idle. A zero amount of liquidity is skipped (adding zero to an empty position
    ///      reverts in the PoolManager). The liquidity is the engine's (`LiquidityAmounts`).
    function _deployIdle(
        PoolKey memory key,
        bool bench,
        int24 lower,
        int24 upper,
        uint160 spot
    ) private {
        PairAmounts memory idle = bench ? _buckets.benchmarkIdle : _buckets.strategyIdle;
        // forge-lint: disable-next-line(calls-loop)
        uint128 liquidity = settlement.liquidityFor(spot, lower, upper, idle.amount0, idle.amount1);
        if (liquidity == 0) return;
        (int256 d0, int256 d1) =
            _modify(key, lower, upper, int256(uint256(liquidity)), bench ? BENCHMARK_SALT : VAULT_SALT);
        idle = _applyIdle(idle, d0, d1);
        if (bench) _buckets.benchmarkIdle = idle;
        else _buckets.strategyIdle = idle;
    }

    /// @dev Values the live assets, reconciles the ledger with them and checks the identity (ADR-031a), stores the record,
    ///      settles the curator's escrow and status, re-bases `V0`/`B0` and opens the next period (SPEC.md §8.9). `S` is unchanged
    ///      until the waterfall (M5); `J` is the residual (ACCOUNTING.md §9.2).
    function _closeAndOpen(
        uint160 price,
        LedgerState memory l,
        GradeResult memory g,
        PairAmounts memory vested
    ) private returns (PeriodRecord memory record) {
        record = g.record;
        uint64 closed = record.periodIndex;

        (FrozenPosition memory lv, FrozenPosition memory lb) = _readPositions();
        (uint256 vLive, uint256 bLive, uint256 required) =
            settlement.values(lv, _buckets.strategyIdle, lb, _buckets.benchmarkIdle, price, _params.minBondBps);
        uint256 aLive = vLive + bLive;

        (uint256 s1, uint256 j1, uint256 shortfall) = settlement.reconcile(aLive, l.stableQuote, record.feeQuote);
        // The engine's answer must conserve the vault's own valuation, or nothing is written (ADR-031a).
        if (s1 + j1 + record.feeQuote != aLive) revert IHoldfastVault.SettlementIdentityViolated();

        record.stableQuote = s1;
        record.activeQuote = j1;
        record.escrowQuote = record.feeQuote;
        _records[closed] = record;
        _ledger = LedgerState({
            stableQuote: s1, activeQuote: j1, escrowQuote: record.feeQuote, v0Quote: vLive, b0Quote: bLive
        });
        // The in-range seconds the record holds are the period's; the next period starts counting from here.
        _inRangeAtOpen += record.inRangeSeconds;
        _settleCurator(closed, g, vested, required);

        uint64 nowTs = record.settledAt;
        uint64 newEnd = nowTs + _params.periodLength;
        periodIndex = closed + 1;
        periodStart = nowTs;
        periodEnd = newEnd;
        state = PeriodState.Open;
        _syncHook(closed + 1, newEnd, vaultLower, vaultUpper);

        // forge-lint: disable-start(reentrancy-events)
        if (shortfall != 0) emit IHoldfastVault.RoundingShortfall(closed, shortfall);
        emit IHoldfastVault.PeriodSettled(
            closed,
            price,
            record.v0Quote,
            record.v1Quote,
            record.b0Quote,
            record.b1Quote,
            record.gradeQuote,
            record.feeQuote,
            record.coverEscrowQuote,
            record.coverBondQuote,
            s1,
            j1,
            record.feeQuote
        );
        // forge-lint: disable-end(reentrancy-events)
    }

    /// @dev The curator's side of a settlement: escrow events and ownership, then `curatorActive` and `curatorLiable` for the
    ///      period that opens (ADR-033). The bond was drawn inside the unlock; the vested tokens were credited there.
    function _settleCurator(
        uint64 closed,
        GradeResult memory g,
        PairAmounts memory vested,
        uint256 required
    ) private {
        // forge-lint: disable-start(reentrancy-events)
        if (g.record.coverBondQuote > 0) emit IHoldfastVault.BondSlashed(closed, g.record.coverBondQuote);
        if (g.record.coverEscrowQuote > 0) emit IHoldfastVault.CuratorFeeClawedBack(closed, g.record.coverEscrowQuote);
        if (g.vestQuote > 0) emit IHoldfastVault.CuratorFeeVested(closed, g.vestQuote, vested.amount0, vested.amount1);
        if (g.record.feeQuote > 0) emit IHoldfastVault.CuratorFeeAccrued(closed, g.record.feeQuote);
        // forge-lint: disable-end(reentrancy-events)
        _openCurator(required);
    }

    /// @dev Both live positions (ticks, liquidity, uncollected fees) in one batched read of the PoolManager. One shared
    ///      copy serves the freeze, the settle unlock and the `V0`/`B0` re-base (ADR-027, ADR-031a).
    function _readPositions() private view returns (FrozenPosition memory v, FrozenPosition memory b) {
        return PoolReader.readFreeze(
            POOL_MANAGER,
            poolId,
            address(this),
            PoolReader.PositionKey(vaultLower, vaultUpper, VAULT_SALT),
            PoolReader.PositionKey(benchLower, benchUpper, BENCHMARK_SALT)
        );
    }

    /// @dev Mirrors the period schedule and the strategy range to the hook (SPEC.md §4.7); one copy for the seed and every
    ///      settlement.
    function _syncHook(
        uint64 index,
        uint64 end,
        int24 lower,
        int24 upper
    ) private {
        IHoldfastHook(hook).setPeriod(index, end);
        IHoldfastHook(hook).setActiveRange(lower, upper);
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
