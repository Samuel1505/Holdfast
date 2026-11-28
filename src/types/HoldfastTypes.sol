// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title HoldfastTypes
/// @notice Enums and structs shared by `HoldfastHook`, `HoldfastVault`, and their interfaces.
/// @dev Field names follow SPEC.md / ACCOUNTING.md / PARAMETERS.md exactly where those documents name a
///      field; units are stated per field because several spec-defined names carry no unit suffix
///      (CONVENTIONS.md §2, ADR-016). "Quote" always means raw token1 units (ADR-013).

/// @notice The two depositor tranches (SPEC.md §6, ACCOUNTING.md §6).
enum Tranche {
    /// Senior tranche (`hfSTABLE`): coupon first from gains only, absorbs losses last.
    Stable,
    /// Junior tranche (`hfACTIVE`): absorbs market losses first, residual claimant.
    Active
}

/// @notice Lifecycle state of the current period (ARCHITECTURE.md §4).
enum PeriodState {
    /// `initialize` / `seed` have not both completed; no period is running.
    Uninitialized,
    /// Quantities are live; the curator may rebalance.
    Open,
    /// Quantities are frozen at the boundary; rebalances blocked until `settlePeriod()` completes.
    Closing
}

/// @notice Identifiers of owner-tunable parameters, in PARAMETERS.md §2 order.
enum ParamId {
    PeriodLength, // seconds
    PerformanceFeeBps, // bps of positive grade
    SeniorTargetBps, // bps per year
    MinJuniorBps, // bps of S + J
    BenchmarkBps, // bps of inflows/outflows routed to the benchmark
    MinBondBps, // bps of A
    BondUnlockPeriods, // settlements
    BondCoverCapBps, // bps of bond per period
    MaxOracleAge, // seconds
    MaxOracleOutage, // seconds
    MaxOracleDeviationBps, // bps
    MaxSwapBps, // bps of V
    MaxSwapSlippageBps, // bps
    RebalanceCooldown, // seconds
    MinRangeWidthTicks, // ticks
    MaxRangeWidthTicks, // ticks
    MaxTvlQuote, // quote units
    ParamDelay // seconds
}

/// @notice Owner-tunable parameters (PARAMETERS.md §2). All changes are queued and bounded.
struct Params {
    // seconds; [600, 30 days]; applies to the next period opened
    uint32 periodLength;
    // bps of positive grade; [0, 3000]
    uint16 performanceFeeBps;
    // bps per year, StableLP coupon paid from gains only; [0, 2000]
    uint16 seniorTargetBps;
    // bps; minimum ActiveLP share of S + J required for StableLP deposits; [1000, 5000]
    uint16 minJuniorBps;
    // bps; benchmark share of inflows/outflows; [1, 100]
    uint16 benchmarkBps;
    // bps of A; below this the curator is inactive; [50, 2000]
    uint16 minBondBps;
    // settlements; bond withdrawal delay; [1, 10]
    uint8 bondUnlockPeriods;
    // bps of bond; per-period cap on bond draw, 10_000 = uncapped; [1000, 10_000]
    uint16 bondCoverCapBps;
    // seconds; staleness threshold; [60, 86_400]
    uint32 maxOracleAge;
    // seconds; after this degraded settlement is allowed; [3600, 7 days]
    uint32 maxOracleOutage;
    // bps; spot vs oracle bound for rebalances and settlement adds; [5, 500]
    uint16 maxOracleDeviationBps;
    // bps of V; rebalance swap size cap; [0, 10_000]
    uint16 maxSwapBps;
    // bps; rebalance swap slippage vs oracle quote; [1, 300]
    uint16 maxSwapSlippageBps;
    // seconds; minimum spacing between curator rebalances; [0, 1 day]
    uint32 rebalanceCooldown;
    // ticks; global floor for curator policy width; [tickSpacing, maxRangeWidthTicks]
    uint24 minRangeWidthTicks;
    // ticks; global ceiling for curator policy width; [minRangeWidthTicks, TickMath span]
    uint24 maxRangeWidthTicks;
    // seconds; delay before a queued change may apply; [0, 14 days]
    uint32 paramDelay;
    // quote units; deposit cap; [0, 2^255]
    uint256 maxTvlQuote;
}

/// @notice Curator-declared rules, queued by `setPolicy`, effective at the next period open (SPEC.md §7.1).
struct CuratorPolicy {
    // ticks; >= params.minRangeWidthTicks
    uint24 minWidthTicks;
    // ticks; <= params.maxRangeWidthTicks
    uint24 maxWidthTicks;
    // ticks; half-width the keeper uses when re-centring
    uint24 keeperHalfWidthTicks;
    // seconds; continuous out-of-range time before a keeper may act
    uint32 keeperDelaySeconds;
    // when true the new range must contain the oracle tick
    bool requireInRange;
}

/// @notice Arguments of `rebalance` (SPEC.md §7.2).
struct RebalanceParams {
    // ticks; aligned to tickSpacing
    int24 newLower;
    // ticks; aligned to tickSpacing, > newLower
    int24 newUpper;
    // swap direction on the reference pool; true = sell token0 for token1
    bool swapZeroForOne;
    // raw units of the input token; 0 = no swap
    uint256 swapAmountIn;
    // raw units of the output token; the curator's own bound (the vault also enforces the oracle bound)
    uint256 minAmountOut;
    // unix seconds
    uint256 deadline;
}

/// @notice Hook-side range tracking state (ACCOUNTING.md §10).
struct RangeTracking {
    // whether the current tick is inside [activeLower, activeUpper)
    bool inRange;
    // unix seconds of the last update
    uint64 lastUpdate;
    // unix seconds; 0 while in range
    uint64 outOfRangeSince;
    // seconds accumulated while in range; the vault snapshots it at period open (ADR-017)
    uint64 cumulativeInRangeSeconds;
}

/// @notice One position's frozen quantities (ACCOUNTING.md §3.4).
/// @dev Slot layout (ADR-023): slot 0 = lower (24) | upper (24) | liquidity (128); slot 1 = fees0 (128) | fees1 (128).
struct FrozenPosition {
    // ticks
    int24 lower;
    // ticks
    int24 upper;
    // v4 liquidity units
    uint128 liquidity;
    // raw token0 units uncollected at freeze (from fee growth)
    uint128 fees0;
    // raw token1 units uncollected at freeze (from fee growth)
    uint128 fees1;
}

/// @notice Everything frozen at the period boundary, read-only with respect to the PoolManager
///         (SPEC.md §5.1, ACCOUNTING.md §3.4).
/// @dev Eight storage slots, never zeroed; validity is `periodIndex` (ADR-023). Slots: vault (2), bench (2),
///      strategyIdle pair, benchIdle pair, frozenPrice (160) | frozenAt (64), periodIndex.
struct FrozenQuantities {
    FrozenPosition vault;
    FrozenPosition bench;
    // raw token units
    uint128 strategyIdle0;
    uint128 strategyIdle1;
    uint128 benchIdle0;
    uint128 benchIdle1;
    // oracle sqrtPriceX96 at freeze, 0 if the oracle was unavailable or stale
    uint160 frozenPrice;
    // unix seconds
    uint64 frozenAt;
    // equals the current period index while these quantities are valid for it
    uint64 periodIndex;
}

/// @notice Immutable on-chain track record of one settled period (SPEC.md §9.1).
/// @dev `periodIndex`, `periodStart`, `settledAt`, `curatorLiable`, and `degraded` are additions to the field
///      list of SPEC.md §9.1, made for the dashboard and replay tests (ADR-016). All value fields are
///      quote units (raw token1).
struct PeriodRecord {
    uint64 periodIndex;
    // unix seconds
    uint64 periodStart;
    // unix seconds
    uint64 settledAt;
    // `curatorLiable` captured at period open (ACCOUNTING.md §4.1)
    bool curatorLiable;
    // true if settled on the oracle-free path (SPEC.md §8.7); grade fields are then zero
    bool degraded;
    // P, the settlement price
    uint160 sqrtPriceX96;
    // V0
    uint256 v0Quote;
    // V1
    uint256 v1Quote;
    // B0
    uint256 b0Quote;
    // B1
    uint256 b1Quote;
    // grade = V1 - V0 * B1 / B0
    int256 gradeQuote;
    // performance fee accrued to escrow (E_new)
    uint256 feeQuote;
    // skill loss covered from the previous escrow
    uint256 coverEscrowQuote;
    // skill loss covered from the bond
    uint256 coverBondQuote;
    // S after the waterfall and flows
    uint256 stableQuote;
    // J after the waterfall and flows
    uint256 activeQuote;
    // E after settlement
    uint256 escrowQuote;
    // seconds the vault range was in range during the period
    uint64 inRangeSeconds;
    // curator and keeper rebalances during the period
    uint32 rebalanceCount;
}

/// @notice A user's open requests in one (epoch, tranche) (SPEC.md §6).
struct UserEpochPosition {
    // raw token0 units requested for deposit
    uint256 depositAmount0;
    // raw token1 units requested for deposit
    uint256 depositAmount1;
    // tranche shares escrowed for withdrawal (18 decimals)
    uint256 withdrawShares;
}

/// @notice Settled entitlement of a user in one (epoch, tranche) (SPEC.md §6.5, ACCOUNTING.md §8).
struct ClaimResult {
    // tranche shares minted for the filled part of the deposit (18 decimals)
    uint256 sharesMinted;
    // raw token0 units refunded in kind (unfilled StableLP deposit)
    uint256 refund0;
    // raw token1 units refunded in kind (unfilled StableLP deposit)
    uint256 refund1;
    // raw token0 units paid for the withdrawal
    uint256 payout0;
    // raw token1 units paid for the withdrawal
    uint256 payout1;
}

/// @notice Curator bond state (SPEC.md §7.5).
struct BondInfo {
    // raw token1 units currently held as bond1
    uint256 bond1;
    // raw token1 units requested for withdrawal, 0 if none
    uint256 pendingWithdrawal1;
    // period index from which `executeBondWithdrawal` is allowed, 0 if none
    uint64 withdrawalReadyPeriodIndex;
    // raw token1 units; minBondBps x A at the last settlement price
    uint256 requiredBond1;
}

/// @notice Curator status (SPEC.md §7).
struct CuratorInfo {
    address curator;
    // bond >= minBondBps x A and not retired/removed, as of the last settlement
    bool active;
    // `retire()` was called
    bool retired;
    // `curatorLiable` of the currently running period
    bool liableThisPeriod;
    // unix seconds of the last curator or keeper rebalance
    uint64 lastRebalanceAt;
    // raw token0 and token1 units of vested fees claimable via `claimCuratorFees`
    uint256 payable0;
    uint256 payable1;
    // quote units of unvested escrow (E)
    uint256 escrowQuote;
}

/// @notice A pair of raw token amounts packed in one storage slot (ADR-023: `uint128` is the PoolManager's own
///         ceiling, and the vault narrows with `SafeCast`).
struct PairAmounts {
    // raw token0 units
    uint128 amount0;
    // raw token1 units
    uint128 amount1;
}

/// @notice Constructor arguments of `HoldfastVault` that identify the pool and the roles (DEPLOYMENT.md §3).
struct VaultConfig {
    address poolManager;
    // the mined, bound-later `HoldfastHook`
    address hook;
    // the stateless `HoldfastSettlement` engine; immutable in the vault, no setter (ADR-031a)
    address settlement;
    // `token0 < token1`; token1 is the quote currency (ADR-013)
    address token0;
    address token1;
    // static LP fee in hundredths of a bip
    uint24 fee;
    // ticks
    int24 tickSpacing;
    // ticks; a non-zero multiple of `tickSpacing`; immutable benchmark definition
    uint24 benchmarkHalfWidthTicks;
    address oracle;
    address owner;
    address guardian;
    address curator;
    // the `HoldfastFlows` epoch book, deployed against this vault's predicted address (ADR-035)
    address flows;
    // quote units; `1 x 10^dec1` by default (PARAMETERS.md §1)
    uint256 minRequestQuote;
    // v4 liquidity units; non-zero
    uint128 minBenchmarkLiquidity;
    // the reference pool of the benchmark re-centre swap (ADR-032); `tickSpacing == 0` means none until M8's timelocked change
    ReferencePool referencePool;
}

/// @notice The claim ledger as of the last settlement (SPEC.md §9, ARCHITECTURE.md §3). All quote units.
struct LedgerState {
    // S
    uint256 stableQuote;
    // J
    uint256 activeQuote;
    // E (unvested escrow)
    uint256 escrowQuote;
    // V0
    uint256 v0Quote;
    // B0
    uint256 b0Quote;
}

/// @notice The ERC-6909 bucket ledger (ARCHITECTURE.md §3). Every bucket is a `(token0, token1)` pair of raw units;
///         the vault's 6909 balance of each currency equals the sum of that currency's buckets (I-01).
struct LedgerBuckets {
    // idle balances of the strategy side (part of `V`)
    PairAmounts strategyIdle;
    // idle balances of the benchmark side (part of `B`)
    PairAmounts benchmarkIdle;
    // pending deposits of the open epoch, indexed by `Tranche`
    PairAmounts[2] pendingDeposit;
    // claimable by withdrawers of settled epochs
    PairAmounts withdrawalPayout;
    // vested curator fees, claimable in kind
    PairAmounts curatorPayable;
    // unfilled StableLP deposits, claimable
    PairAmounts refund;
    // curator bond, raw token1 units
    uint256 bond1;
}

/// @notice Inputs of `HoldfastSettlement.grade`: the frozen quantities, the settlement price and the claim ledger as it
///         stood during the period (SPEC.md §8.3, ACCOUNTING.md §4-§6).
struct GradeInput {
    FrozenQuantities frozen;
    // P, the settlement price
    uint160 sqrtPriceX96;
    // S0, J0, E_prev, V0, B0
    LedgerState ledger;
    // `curatorLiable` captured at period open
    bool liable;
    // false when the curator changed during the period: no fee is earned, but a loss still counts (ADR-033)
    bool feeEligible;
    // bond in raw token1 units (1 quote unit per unit)
    uint256 bond1;
    uint16 performanceFeeBps;
    uint16 bondCoverCapBps;
    // the period being closed, for its record (SPEC.md §9.1)
    uint64 periodIndex;
    uint64 periodStart;
    uint64 settledAt;
    uint64 inRangeSeconds;
    uint32 rebalanceCount;
}

/// @notice The skill result of a period (ACCOUNTING.md §4-§6.2): the record of the period as far as grading knows it, and
///         what the settlement needs next.
struct GradeResult {
    // the period's record with `V1`, `B1`, grade, fee and covers filled in; `stableQuote`, `activeQuote` and `escrowQuote`
    // (the ledger after settlement) are left zero for the vault to fill
    PeriodRecord record;
    // E_vest = E_prev - coverEscrow: previous escrow that vests this settlement
    uint256 vestQuote;
    // A1 = V1 + B1
    uint256 a1Quote;
    // D1 = A1 + coverBond - E_new - E_vest, saturating at zero: the depositors' pool (ACCOUNTING.md §6.2)
    uint256 d1Quote;
    // f = E_vest / (A1 + coverBond), 1e18 = whole pool, rounded down (ACCOUNTING.md §8.3)
    uint256 outflowFractionE18;
}

/// @notice Why the benchmark's inventory swap was not (fully) made (ADR-032). `None` means it ran.
enum SwapSkipReason {
    None,
    NoReferencePool,
    ReferenceDeviation,
    PriceLimitReached,
    NothingToSwap,
    SwapFailed
}

/// @notice Inputs of `HoldfastSettlement.planBenchmarkSwap` (ADR-032).
struct BenchSwapInput {
    // P, the settlement price
    uint160 sqrtPriceX96;
    // the new benchmark range
    int24 lower;
    int24 upper;
    // benchmark idle balances after its liquidity was removed
    uint256 idle0;
    uint256 idle1;
    // the reference pool's current price, 0 if there is no usable reference pool
    uint160 refSpotSqrtPriceX96;
    // the reference pool's LP fee, hundredths of a bip
    uint24 refFee;
    uint16 maxOracleDeviationBps;
    uint16 maxSwapSlippageBps;
}

/// @notice The deterministic inventory swap of the benchmark re-centre (ADR-032).
struct BenchSwapPlan {
    SwapSkipReason skip;
    // true = sell token0 for token1
    bool zeroForOne;
    // raw units of the input token
    uint256 amountIn;
    // price limit that keeps `amountOut >= oracleMinOut` by construction
    uint160 sqrtPriceLimitX96;
}

/// @notice Inputs of `HoldfastSettlement.planSettle`: what the settle unlock needs besides the vault's own reads.
struct SettleInput {
    // P, the settlement price
    uint160 sqrtPriceX96;
    // the curated pool's spot, for the guard on every liquidity add (SPEC.md §8.2)
    uint160 spotSqrtPriceX96;
    int24 tickSpacing;
    uint24 benchmarkHalfWidthTicks;
    uint16 maxOracleDeviationBps;
}

/// @notice Curator seat state, one storage slot (ADR-033).
struct CuratorState {
    // the curator when the running period opened: holds its liability and earns its fee
    address periodCurator;
    // `curatorActive`: not retired and bond at or above `ceil(minBondBps x A)` as of the last settlement
    bool active;
    // `retire()` was called by the current curator
    bool retired;
    // `curatorLiable` of the running period, captured at its open
    bool liable;
    // unix seconds of the last curator or keeper rebalance (M7)
    uint64 lastRebalanceAt;
    // the settlement that opened the running period could not put liquidity back into the benchmark (T-21 backstop): the
    // period is graded for losses only and earns no fee (ADR-032a)
    bool benchRedeployFailed;
}

/// @notice What one settlement did to the curator seat, handed by the vault to `HoldfastCurator` (ADR-034).
struct SettlementRecord {
    // the period just settled
    uint64 periodIndex;
    // bond drawn to cover a skill loss, raw token1 units
    uint256 coverBond1;
    // skill loss covered from the previous escrow, quote units
    uint256 coverEscrowQuote;
    // escrow that vested to the curator, quote units
    uint256 vestQuote;
    // the new escrow (this period's performance fee), quote units
    uint256 feeQuote;
    // the vested escrow as raw tokens credited to the curator's payable balance
    uint128 vested0;
    uint128 vested1;
    // `ceil(minBondBps x A)` at the settlement, raw token1 units
    uint256 requiredBond1;
    // the benchmark could not be redeployed (T-21)
    bool benchRedeployFailed;
}

/// @notice A pending bond withdrawal (ADR-033); two storage slots.
struct BondWithdrawal {
    // the account that requested it and may execute it
    address to;
    // period index from which it may execute
    uint64 readyPeriodIndex;
    // raw token1 units requested, 0 if none
    uint128 amount1;
}

/// @notice A reference pool's identity apart from its currencies, which are the curated pool's (ADR-032); one slot.
struct ReferencePool {
    address hooks;
    // hundredths of a bip
    uint24 fee;
    // ticks; 0 means "not set"
    int24 tickSpacing;
}
