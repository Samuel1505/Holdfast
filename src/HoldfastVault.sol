// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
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
import {HoldfastCurator} from "./HoldfastCurator.sol";
import {IHoldfastCurator} from "./interfaces/IHoldfastCurator.sol";
import {IHoldfastSettlement} from "./interfaces/IHoldfastSettlement.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {EpochMath} from "./libraries/EpochMath.sol";
import {ParamBounds} from "./libraries/ParamBounds.sol";
import {PoolReader} from "./libraries/PoolReader.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {EpochOutput, FlowBucket, IHoldfastFlows} from "./interfaces/IHoldfastFlows.sol";
import {BpsMath} from "./libraries/BpsMath.sol";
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
    SettlementRecord,
    SettleInput,
    SwapSkipReason,
    VaultConfig
} from "./types/HoldfastTypes.sol";

/// @title HoldfastVault
/// @notice Custody and settlement orchestration for one curated Uniswap v4 pool. The vault owns both positions and every
///         ERC-6909 claim; `HoldfastFlows` manages epoch accounting and `HoldfastCurator` manages curator-seat books.
/// @dev SPEC.md §3.2, §5.2; ARCHITECTURE.md §2–§3; V4_INTEGRATION.md §6. Every asset the vault controls is a
///      liquidity position in the curated pool or an ERC-6909 claim owned by the vault inside the PoolManager;
///      it holds no ERC-20 balance between transactions (ARCHITECTURE.md §1.2). Value moves only inside
///      `unlockCallback`, and every unlock ends with all currency deltas at zero (`CurrencyNotSettled`
///      otherwise). The settlement engine, curator book, and lens decode this contract's fixed storage layout;
///      changes to storage order or packed structs require synchronized reader and layout-test updates (ADR-035).
contract HoldfastVault is IUnlockCallback, IExtsload, Ownable, ReentrancyGuardTransient {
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

    /// @notice The epoch book of deposits and withdrawals and minter of both tranche tokens (ADR-035). Created by this
    ///         constructor; the address is immutable and there is no setter. It holds no assets.
    IHoldfastFlows public immutable flows;

    /// @notice The StableLP share token (`hfSTABLE`), deployed by `flows`.
    address public immutable stableToken;

    /// @notice The ActiveLP share token (`hfACTIVE`), deployed by `flows`.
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

    /// @dev Slot 1 was `Ownable2Step._pendingOwner`; it stays reserved so every later slot keeps its place (the engine and the lens
    ///      read this contract's storage by slot, ADR-035). Ownership transfer is single-step: after the seed the owner holds no power
    ///      over assets, and M8's timelocked parameter changes are cut.
    address private _reserved;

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

    /// @notice Price oracle. Set at construction and not replaceable in this build (ADR-035).
    address public oracle;

    /// @notice Guardian address reserved by the deployment config; guardian actions are not implemented in this build.
    address public guardian;

    /// @notice The curator seat (ADR-034): the curator, the seat state, the policy, the bond-withdrawal timer and the books of the
    ///         bond, the escrow and the vested balance. Created by this constructor; the address is immutable and there is no
    ///         setter. It holds no tokens: this vault is the sole holder of every claim.
    IHoldfastCurator public immutable curatorBook;

    LedgerBuckets private _buckets;

    LedgerState private _ledger;
    Params private _params;

    /// @dev Everything frozen at the latest boundary. Eight slots, written whole at every freeze and never zeroed;
    ///      valid for the running period only while `_frozen.periodIndex == periodIndex` (ADR-023).
    FrozenQuantities private _frozen;

    /// @dev Immutable per-period track record (SPEC.md §9.1), keyed by period index.
    mapping(uint64 index => PeriodRecord record) private _records;

    /// @dev The reference pool used by the benchmark and curator re-centre swaps, fixed at construction (ADR-035).
    ///      A zero `tickSpacing` means none. Appended after `_records` (ADR-031a).
    ReferencePool private _ref;

    // ─── Types ────────────────────────────────────────────────────────────────────────────────────

    /// @notice Gas forwarded to the oracle read inside the freeze (ADR-027). Failure of any kind leaves the frozen
    ///         price at zero and never blocks the freeze.
    uint256 public constant ORACLE_GAS_CAP = 30_000;

    /// @dev Unlock action codes. Anything else reverts `UnknownAction`.
    uint8 private constant ACTION_SEED = 1;
    uint8 private constant ACTION_SETTLE = 2;
    uint8 private constant ACTION_PAYOUT = 4;
    uint8 private constant ACTION_DEPOSIT = 5;
    uint8 private constant ACTION_REBALANCE = 6;

    /// @notice Gas forwarded to the benchmark inventory swap on the reference pool (ADR-033). Failure of any kind skips
    ///         the swap and never blocks the settlement (CLAUDE.md rule 3).
    uint256 public constant REFERENCE_SWAP_GAS_CAP = 1_000_000;

    /// @dev What the settle unlock needs besides live state: the new benchmark range and the settlement price (SPEC.md
    ///      §8.8, derived before the unlock), the share of the pool that leaves as outflows, the bond drawn to cover a
    ///      skill loss, the values that split an outflow between the curator and the withdrawers and the accepted share of
    ///      StableLP deposits (SPEC.md §8.3-§8.6). Liquidity is sized inside the unlock at spot.
    struct SettlePlan {
        int24 benchLower;
        int24 benchUpper;
        uint160 sqrtPriceX96;
        uint256 outflowFractionE18;
        uint256 coverBond1;
        uint256 vestQuote;
        uint256 withdrawQuote;
        uint256 fillRatioE18;
    }

    // ─── Construction ─────────────────────────────────────────────────────────────────────────────

    /// @param cfg Pool identity and roles (`VaultConfig`).
    /// @param params_ Initial owner-tunable parameters; every field is checked against `ParamBounds`.
    /// @param policy_ Default curator policy (SPEC.md §7.1), checked against `params_`.
    /// @dev Reverts `ZeroAddress`, `TokensNotSorted`, `InvalidFee`, `InvalidTickSpacing`,
    ///      `InvalidBenchmarkHalfWidth`, `ZeroAmount` (zero `minRequestQuote` or `minBenchmarkLiquidity`),
    ///      `ParamOutOfBounds`, `PolicyOutOfBounds`, and `EpochMath.QuoteDecimalsTooLarge`. The supplied flows book
    ///      owns and mints both tranche tokens (ADR-035); this constructor deploys the curator book.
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
        curatorBook = IHoldfastCurator(address(new HoldfastCurator(address(this), _nonZero(cfg.curator), policy_)));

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

        // The flows book is deployed first, against this vault's predicted address, to keep this contract's creation code under
        // the EIP-3860 limit; it must name this vault as its only caller (ADR-035).
        flows = IHoldfastFlows(_nonZero(cfg.flows));
        if (flows.vault() != address(this)) revert IHoldfastVault.FlowsNotBound(cfg.flows);
        stableToken = flows.stableToken();
        activeToken = flows.activeToken();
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
    ///      The curator book records the required bond before this call, so the opening period captures liability.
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

        uint160 price = _oraclePrice(gasleft());
        // forge-lint: disable-next-line(block-timestamp)
        if (price == 0) revert IHoldfastVault.OracleUnavailable();
        // The same spot guard and benchmark range as every settlement (T-07, SPEC.md §8.8); the strategy range is the keeper's
        // default width, centred on the oracle price.
        (int24 benchLo, int24 benchHi, int24 vaultLo, int24 vaultHi) = settlement.planSeedFromVault(price);
        // The contribution, valued at the oracle price, must be at least 100 minimum requests (SPEC.md §5.2).
        uint256 contributed = PriceMath.valueInQuote(amount0, amount1, price);
        if (contributed < 100 * minRequestQuote) {
            revert IHoldfastVault.SeedTooSmall(contributed, 100 * minRequestQuote);
        }

        // Effects before interactions: `state` leaves `Uninitialized` before any external call, so a re-entrant `seed`
        // (for example from a hostile token) reverts `AlreadySeeded`; no separate reentrancy guard is needed here.
        uint64 end = _now64() + _params.periodLength;
        state = PeriodState.Open;
        periodIndex = 0;
        periodStart = _now64();
        periodEnd = end;
        vaultLower = vaultLo;
        vaultUpper = vaultHi;
        benchLower = benchLo;
        benchUpper = benchHi;
        _primeFrozenSlots();

        // The unlock returns the settle callback's payload, which a seed has no use for.
        // forge-lint: disable-start(unused-return)
        POOL_MANAGER.unlock(
            abi.encode(
                ACTION_SEED,
                abi.encode(msg.sender, amount0, amount1, SettlePlan(benchLo, benchHi, price, 0, 0, 0, 0, 0))
            )
        );
        // forge-lint: disable-end(unused-return)
        (FrozenPosition memory lv, FrozenPosition memory lb) = _readPositions();
        (uint128 vaultLiquidity, uint128 benchLiquidity) = (lv.liquidity, lb.liquidity);
        if (benchLiquidity < minBenchmarkLiquidity) {
            revert IHoldfastVault.SeedTooSmall(benchLiquidity, minBenchmarkLiquidity);
        }
        if (vaultLiquidity == 0) revert IHoldfastVault.SeedTooSmall(0, 1);

        (uint256 v0, uint256 b0, uint256 required) = settlement.valuesFromVault(price);
        _ledger = LedgerState({stableQuote: 0, activeQuote: v0 + b0, escrowQuote: 0, v0Quote: v0, b0Quote: b0});
        curatorBook.recordSeed(required);
        _reconcileBooks();

        // `EpochMath.sharesFor(value, 0, 0, virtualShares)` is `value x virtualShares` exactly (the empty-tranche price,
        // ADR-022): the seeder is never over-minted.
        activeSharesMinted = (v0 + b0) * virtualShares;
        flows.mintSeed(msg.sender, activeSharesMinted);

        _syncHook(0, end, vaultLo, vaultHi);

        // All external parties are trusted (owner-only, once, bound hook and PoolManager), and `state` was set to
        // `Open` before any call, so re-entry cannot repeat the seed.
        // forge-lint: disable-start(reentrancy-events)
        emit IHoldfastVault.Seeded(msg.sender, amount0, amount1, activeSharesMinted, vaultLiquidity, benchLiquidity);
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

    /// @notice Closes the running period and opens the next (SPEC.md §8): freezes if needed, grades the curator, applies
    ///         the waterfall and epoch flows, moves assets, re-centres the benchmark, and writes the period record.
    ///         The record is read from `HoldfastLens.periodRecord`; this function returns no struct to preserve vault size.
    /// @dev Permissionless. Reverts `NotSeeded`, `PeriodNotEnded`, `OracleUnavailable` (no frozen price and no fresh
    ///      oracle price), and `SpotDeviationTooHigh`. There is no degraded-settlement fallback in this build, so an
    ///      oracle outage can delay settlement and queued withdrawals (ADR-035). If several periods elapsed with no
    ///      swap and no settlement this closes exactly one, covering the whole interval (SPEC.md §5). All liquidity
    ///      movement happens in one unlock.
    /// @custom:emits PeriodFrozen (if the hook did not freeze first), PeriodSettled
    function settlePeriod() external nonReentrant {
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
        // The frozen price is preferred; otherwise use the current oracle. Both absent: settlement reverts.
        uint160 price = f.frozenPrice != 0 ? f.frozenPrice : _oraclePrice(gasleft());
        if (price == 0) revert IHoldfastVault.OracleUnavailable();

        // Spot guard and the new benchmark range, from the engine (SPEC.md §8.2, §8.8).
        (int24 newBenchLower, int24 newBenchUpper) = settlement.planSettleFromVault(price);

        // Grade, fee, cover and the outflow fraction, from the engine (SPEC.md §8.3-§8.5).
        GradeResult memory g = settlement.gradeFromVault(price);

        // Waterfall, withdrawals and deposits of the epoch (SPEC.md §8.4-§8.6), before any asset moves.
        EpochOutput memory eo = flows.settleEpoch(price, g.d1Quote, g.vestQuote, g.a1Quote + g.record.coverBondQuote);

        bytes memory unlocked = POOL_MANAGER.unlock(
            abi.encode(
                ACTION_SETTLE,
                abi.encode(
                    SettlePlan(
                        newBenchLower,
                        newBenchUpper,
                        price,
                        eo.outflowFractionE18,
                        g.record.coverBondQuote,
                        g.vestQuote,
                        eo.withdrawQuote,
                        eo.fillRatioE18
                    )
                )
            )
        );
        (PairAmounts memory vested, bool benchStarved, PairAmounts memory withdrawn) =
            abi.decode(unlocked, (PairAmounts, bool, PairAmounts));
        if (withdrawn.amount0 != 0 || withdrawn.amount1 != 0) {
            flows.recordPayout(periodIndex, withdrawn.amount0, withdrawn.amount1);
        }
        _closeAndOpen(price, g, vested, benchStarved, eo.stableQuote);
        // forge-lint: disable-end(reentrancy-no-eth,block-timestamp)
    }

    // ─── Bond, curator, reference pool ────────────────────────────────────────────────────────────

    // ─── Curator ──────────────────────────────────────────────────────────────────────────────────

    /// @notice Moves the strategy position to `[newLower, newUpper)` (SPEC.md §7.2, reduced: the swap is the engine's deterministic
    ///         balancing swap on the reference pool, not curator-chosen, and there is no deadline, ADR-035). The whole position comes
    ///         out, fees included, and everything idle, balanced for the new range, is added to it.
    /// @dev The curator book authorizes (curator, active, `Open` before the boundary, oracle fresh, spot within bounds, cooldown,
    ///      range rules); the vault never moves value anywhere but into its own position (CLAUDE.md rule 7). Reverts as
    ///      `HoldfastCurator.authorizeRebalance`.
    /// @custom:access The active curator
    /// @custom:emits Rebalanced
    /// @param newLower New lower tick, aligned to the tick spacing.
    /// @param newUpper New upper tick, aligned to the tick spacing.
    function rebalance(
        int24 newLower,
        int24 newUpper
    ) external nonReentrant {
        uint160 price = _oraclePrice(gasleft());
        (uint160 spot,,,) = POOL_MANAGER.getSlot0(poolId);
        curatorBook.authorizeRebalance(msg.sender, newLower, newUpper, price, spot);
        int24 oldLower = vaultLower;
        int24 oldUpper = vaultUpper;
        (uint128 liquidity, uint256 swapIn, uint256 swapOut) = abi.decode(
            POOL_MANAGER.unlock(abi.encode(ACTION_REBALANCE, abi.encode(newLower, newUpper, spot, price))),
            (uint128, uint256, uint256)
        );
        IHoldfastHook(hook).setActiveRange(newLower, newUpper);
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.Rebalanced(periodIndex, oldLower, oldUpper, newLower, newUpper, swapIn, swapOut, liquidity);
    }

    // ─── Book primitives (ADR-035) ────────────────────────────────────────────────────────────────

    /// @notice Pulls a payer's tokens into the vault as 6909 claims and books them in `bucket`: a pending deposit (flows book)
    ///         or the bond (curator book, token1 only).
    /// @dev Reverts `NotBook` for any other caller and `UnexpectedAmountSettled` (fee-on-transfer token, T-19). The payer must
    ///      have approved this vault. The calling book has already recorded the amount; a bond post re-validates the books.
    /// @custom:access The flows book (pending buckets) or the curator book (`Bond`)
    /// @param payer The account tokens are pulled from.
    /// @param bucket Destination bucket.
    /// @param amount0 Raw token0 units.
    /// @param amount1 Raw token1 units.
    function pullDeposit(
        address payer,
        FlowBucket bucket,
        uint256 amount0,
        uint256 amount1
    ) external nonReentrant {
        _onlyBook(bucket);
        // The unlock returns the callback's empty payload.
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_DEPOSIT, abi.encode(payer, bucket, amount0, amount1)));
        if (bucket == FlowBucket.Bond) _reconcileBooks();
    }

    /// @notice Pays tokens out of a bucket: a cancelled deposit, a refund, a withdrawal payout, the bond or vested curator fees.
    /// @dev Reverts `NotBook` for any other caller, and on underflow if the book asks for more than the bucket holds.
    ///      Re-validates the books (I-13).
    /// @custom:access The flows book or the curator book (`Bond`, `CuratorPayable`)
    /// @param bucket The bucket to draw from.
    /// @param to Recipient.
    /// @param amount0 Raw token0 units.
    /// @param amount1 Raw token1 units.
    function payFromBucket(
        FlowBucket bucket,
        address to,
        uint256 amount0,
        uint256 amount1
    ) external nonReentrant {
        _onlyBook(bucket);
        if (bucket == FlowBucket.Bond) {
            _buckets.bond1 -= amount1;
        } else {
            PairAmounts storage p = bucket == FlowBucket.Withdrawal
                ? _buckets.withdrawalPayout
                : bucket == FlowBucket.Refund
                    ? _buckets.refund
                    : bucket == FlowBucket.CuratorPayable
                        ? _buckets.curatorPayable
                        : _buckets.pendingDeposit[uint8(bucket)];
            p.amount0 -= amount0.toUint128();
            p.amount1 -= amount1.toUint128();
        }
        _payOutAndReconcile(to, amount0, amount1);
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
        if (action == ACTION_SEED) {
            // The seed is a settlement of an empty vault: the owner's tokens enter as one ActiveLP deposit, and the settle
            // unlock splits them between the idle buckets and adds both positions (one copy of that code, ADR-035).
            (address payer, uint256 amount0, uint256 amount1, SettlePlan memory plan) =
                abi.decode(payload, (address, uint256, uint256, SettlePlan));
            _pullToClaims(Currency.wrap(token0), payer, amount0);
            _pullToClaims(Currency.wrap(token1), payer, amount1);
            _buckets.pendingDeposit[1] = PairAmounts(amount0.toUint128(), amount1.toUint128());
            return _onSettle(plan);
        }
        if (action == ACTION_SETTLE) return _onSettle(abi.decode(payload, (SettlePlan)));
        if (action == ACTION_REBALANCE) {
            (int24 lower, int24 upper, uint160 spot, uint160 price) =
                abi.decode(payload, (int24, int24, uint160, uint160));
            return _onRebalance(lower, upper, spot, price);
        }
        if (action == ACTION_DEPOSIT) {
            (address payer, FlowBucket bucket, uint256 amount0, uint256 amount1) =
                abi.decode(payload, (address, FlowBucket, uint256, uint256));
            _pullToClaims(Currency.wrap(token0), payer, amount0);
            _pullToClaims(Currency.wrap(token1), payer, amount1);
            if (bucket == FlowBucket.Bond) {
                _buckets.bond1 += amount1;
            } else {
                PairAmounts storage p = _buckets.pendingDeposit[uint8(bucket)];
                p.amount0 += amount0.toUint128();
                p.amount1 += amount1.toUint128();
            }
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

    /// @dev REBALANCE action: the strategy position comes out in full (fees included in the delta), its range moves, the idle balance
    ///      is balanced for the new range by the deterministic reference-pool swap and added to it. Returns the liquidity added
    ///      and the swap's input and output. Net delta per currency is zero.
    function _onRebalance(
        int24 lower,
        int24 upper,
        uint160 spot,
        uint160 price
    ) private returns (bytes memory) {
        PoolKey memory key = poolKey();
        (FrozenPosition memory live,) = _readPositions();
        if (live.liquidity > 0) {
            (int256 d0, int256 d1) = _modify(key, vaultLower, vaultUpper, -int256(uint256(live.liquidity)), VAULT_SALT);
            _buckets.strategyIdle = _applyIdle(_buckets.strategyIdle, d0, d1);
        }
        // forge-lint: disable-next-line(missing-events-arithmetic)
        vaultLower = lower;
        // forge-lint: disable-next-line(missing-events-arithmetic)
        vaultUpper = upper;
        (uint256 swapIn, uint256 swapOut) = _balanceIdle(key, false, price, lower, upper);
        return abi.encode(_deployIdle(key, false, lower, upper, spot), swapIn, swapOut);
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

        // Vesting escrow and withdrawals leave in kind, in one fraction of everything the vault holds (SPEC.md §8.5).
        PairAmounts memory vested;
        PairAmounts memory withdrawn;
        uint128 removedBench;
        if (f > 0) (vested, withdrawn, removedBench) = _payOutVested(key, plan, live.liquidity, liveBench.liquidity);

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
        _absorbDeposits(plan.fillRatioE18);
        // forge-lint: disable-next-line(unused-return)
        _balanceIdle(key, true, plan.sqrtPriceX96, plan.benchLower, plan.benchUpper);

        // Redeploy what the balances allow: the benchmark (§8.8) and then the strategy (§8.9). One loop keeps one copy of
        // `_deployIdle`.
        bool benchStarved;
        for (uint256 i; i < 2; ++i) {
            bool bench = i == 0;
            uint128 liquidity = _deployIdle(
                key, bench, bench ? plan.benchLower : vaultLower, bench ? plan.benchUpper : vaultUpper, spot
            );
            if (bench) benchStarved = liquidity == 0;
        }
        // forge-lint: disable-end(reentrancy-no-eth)
        // forge-lint: disable-next-line(uninitialized-local)
        return abi.encode(vested, benchStarved, withdrawn);
    }

    /// @dev Pays out the fraction `f` of both positions' liquidity and of both idle buckets, as the engine plans it, crediting the
    ///      tokens to `curatorPayable` (ACCOUNTING.md §8.3: the part of an outflow that is not withdrawers'). Returns the benchmark liquidity it removed, which the caller must not remove again.
    function _payOutVested(
        PoolKey memory key,
        SettlePlan memory plan,
        uint128 vaultLiquidity,
        uint128 benchLiquidity
    ) private returns (PairAmounts memory vested, PairAmounts memory withdrawn, uint128 removeBench) {
        uint128 removeVault;
        PairAmounts memory takeS;
        PairAmounts memory takeB;
        (removeVault, removeBench, takeS, takeB) =
            settlement.planOutflowFromVault(plan.outflowFractionE18, vaultLiquidity, benchLiquidity);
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

        // The tokens leave in one basket; the curator's part is the escrow's share of the value leaving, rounded down, and
        // the withdrawers get the rest (ACCOUNTING.md §8.3).
        uint256 leaving = plan.vestQuote + plan.withdrawQuote;
        vested = PairAmounts(
            EpochMath.proRata(v0, plan.vestQuote, leaving).toUint128(),
            EpochMath.proRata(v1, plan.vestQuote, leaving).toUint128()
        );
        withdrawn = PairAmounts(v0.toUint128() - vested.amount0, v1.toUint128() - vested.amount1);
        PairAmounts storage payable_ = _buckets.curatorPayable;
        payable_.amount0 += vested.amount0;
        payable_.amount1 += vested.amount1;
        PairAmounts storage owed = _buckets.withdrawalPayout;
        owed.amount0 += withdrawn.amount0;
        owed.amount1 += withdrawn.amount1;
    }

    /// @dev Moves the epoch's accepted deposits from the pending buckets into the idle buckets, `benchmarkBps` of each side
    ///      to the benchmark (SPEC.md §8.6), and the refused part of StableLP deposits into the refund bucket. ActiveLP
    ///      deposits are always accepted whole.
    function _absorbDeposits(
        uint256 fillRatioE18
    ) private {
        PairAmounts memory stable_ = _buckets.pendingDeposit[0];
        PairAmounts memory active_ = _buckets.pendingDeposit[1];
        uint256 in0 = EpochMath.portion(stable_.amount0, fillRatioE18);
        uint256 in1 = EpochMath.portion(stable_.amount1, fillRatioE18);
        _buckets.refund.amount0 += (stable_.amount0 - in0).toUint128();
        _buckets.refund.amount1 += (stable_.amount1 - in1).toUint128();
        in0 += active_.amount0;
        in1 += active_.amount1;
        uint256 bench0 = BpsMath.mulBpsDown(in0, _params.benchmarkBps);
        uint256 bench1 = BpsMath.mulBpsDown(in1, _params.benchmarkBps);
        _buckets.benchmarkIdle.amount0 += bench0.toUint128();
        _buckets.benchmarkIdle.amount1 += bench1.toUint128();
        _buckets.strategyIdle.amount0 += (in0 - bench0).toUint128();
        _buckets.strategyIdle.amount1 += (in1 - bench1).toUint128();
        delete _buckets.pendingDeposit[0];
        delete _buckets.pendingDeposit[1];
    }

    /// @dev Reverts `NotBook` unless the caller is the book that owns `bucket`: the curator book for the bond and the vested
    ///      fees, the flows book for the rest.
    function _onlyBook(
        FlowBucket bucket
    ) private view {
        address book = bucket >= FlowBucket.Bond ? address(curatorBook) : address(flows);
        if (msg.sender != book) revert IHoldfastVault.NotBook(msg.sender);
    }

    /// @dev ADR-032: balances the benchmark's (`bench`) or the strategy's idle balance into the ratio the range `[lower, upper)` needs,
    ///      by the engine's deterministic plan, with a swap on the reference pool. The curator chooses the range only, never the
    ///      swap (CLAUDE.md rule 7). Every refusal, and any failure of the swap itself, skips it, and for the benchmark emits
    ///      `BenchmarkSwapSkipped`; nothing here can revert a settlement (CLAUDE.md rule 3). Returns what was swapped.
    function _balanceIdle(
        PoolKey memory key,
        bool bench,
        uint160 price,
        int24 lower,
        int24 upper
    ) private returns (uint256 swapIn, uint256 swapOut) {
        PoolKey memory refKey = _referenceKey(_ref);
        BenchSwapPlan memory sp = settlement.planBenchmarkSwapFromVault(price, lower, upper, !bench);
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
                if (bench) _buckets.benchmarkIdle = _applyIdle(_buckets.benchmarkIdle, d0, d1);
                else _buckets.strategyIdle = _applyIdle(_buckets.strategyIdle, d0, d1);
                // forge-lint: disable-start(unsafe-typecast)
                // The input leg is a debt (negative) and the output leg a credit (non-negative).
                swapIn = uint256(-(sp.zeroForOne ? d0 : d1));
                swapOut = uint256(sp.zeroForOne ? d1 : d0);
                // forge-lint: disable-end(unsafe-typecast)
                if (swapIn != 0) {
                    // forge-lint: disable-next-line(reentrancy-events)
                    if (bench) emit IHoldfastVault.BenchmarkSwapped(periodIndex, sp.zeroForOne, swapIn, swapOut);
                    return (swapIn, swapOut);
                }
                reason = uint8(SwapSkipReason.PriceLimitReached);
            } catch {
                reason = uint8(SwapSkipReason.SwapFailed);
            }
            // forge-lint: disable-end(reentrancy-no-eth)
        }
        // forge-lint: disable-next-line(reentrancy-events)
        if (bench) emit IHoldfastVault.BenchmarkSwapSkipped(periodIndex, reason);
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
    ) private returns (uint128 liquidity) {
        PairAmounts memory idle = bench ? _buckets.benchmarkIdle : _buckets.strategyIdle;
        // forge-lint: disable-next-line(calls-loop)
        liquidity = settlement.liquidityFor(spot, lower, upper, idle.amount0, idle.amount1);
        if (liquidity == 0) {
            // T-21 backstop (ADR-032a): a benchmark that earns nothing makes any grade against it meaningless, so the period
            // it opens earns no fee (a loss still counts). Only the benchmark's failure is reported.
            // forge-lint: disable-next-line(reentrancy-events)
            if (bench) emit IHoldfastVault.BenchmarkRedeployFailed(periodIndex);
            return 0;
        }
        (int256 d0, int256 d1) =
            _modify(key, lower, upper, int256(uint256(liquidity)), bench ? BENCHMARK_SALT : VAULT_SALT);
        idle = _applyIdle(idle, d0, d1);
        if (bench) _buckets.benchmarkIdle = idle;
        else _buckets.strategyIdle = idle;
    }

    /// @dev Values the live assets, reconciles the ledger with them and checks the identity, stores the record, settles
    ///      the curator's books, re-bases `V0`/`B0` and opens the next period (SPEC.md §8.9).
    function _closeAndOpen(
        uint160 price,
        GradeResult memory g,
        PairAmounts memory vested,
        bool benchStarved,
        uint256 stableAfterQuote
    ) private {
        PeriodRecord memory record = g.record;
        uint64 closed = record.periodIndex;

        (uint256 vLive, uint256 bLive, uint256 required) = settlement.valuesFromVault(price);
        uint256 aLive = vLive + bLive;

        (uint256 s1, uint256 j1, uint256 shortfall) = settlement.reconcile(aLive, stableAfterQuote, record.feeQuote);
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
        _settleCurator(closed, g, vested, required, benchStarved);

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
        uint256 required,
        bool benchStarved
    ) private {
        // The book is this vault's own immutable contract, only this vault may call it, and `settlePeriod` is `nonReentrant`.
        // forge-lint: disable-start(reentrancy-no-eth)
        curatorBook.recordSettlement(
            SettlementRecord({
                periodIndex: closed,
                coverBond1: g.record.coverBondQuote,
                coverEscrowQuote: g.record.coverEscrowQuote,
                vestQuote: g.vestQuote,
                feeQuote: g.record.feeQuote,
                vested0: vested.amount0,
                vested1: vested.amount1,
                requiredBond1: required,
                benchRedeployFailed: benchStarved
            })
        );
        // forge-lint: disable-end(reentrancy-no-eth)
        _reconcileBooks();
    }

    /// @dev Pays `amount0` and `amount1` out of this vault's claims to `to` in one unlock, then re-validates the books.
    function _payOutAndReconcile(
        address to,
        uint256 amount0,
        uint256 amount1
    ) private {
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ACTION_PAYOUT, abi.encode(to, amount0, amount1)));
        _reconcileBooks();
    }

    /// @dev Re-validates, after assets moved and before the transaction can commit (ADR-034): the accounting identity
    ///      `S + J + E == A` (I-02) and I-13, the curator contract's books of the bond, the escrow and the vested balance
    ///      against this vault's own buckets. A mismatch reverts both contracts' writes.
    function _reconcileBooks() private view {
        LedgerState storage l = _ledger;
        uint256 escrow = l.escrowQuote;
        if (l.stableQuote + l.activeQuote + escrow != l.v0Quote + l.b0Quote) {
            revert IHoldfastVault.SettlementIdentityViolated();
        }
        PairAmounts storage vested = _buckets.curatorPayable;
        if (!curatorBook.reconciles(_buckets.bond1, escrow, vested.amount0, vested.amount1)) {
            revert IHoldfastVault.BooksMismatch();
        }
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
