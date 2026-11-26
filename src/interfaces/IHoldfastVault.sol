// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {
    BondInfo,
    ClaimResult,
    CuratorInfo,
    CuratorPolicy,
    ParamId,
    Params,
    FrozenQuantities,
    PeriodRecord,
    PeriodState,
    RebalanceParams,
    Tranche,
    UserEpochPosition
} from "../types/HoldfastTypes.sol";

/// @title IHoldfastVault
/// @notice Custody, accounting, and policy for one curated Uniswap v4 pool: owns the vault and benchmark
///         positions, the tranche ledger, epochs, settlement, curator rebalances, bond, and escrow.
/// @dev SPEC.md §3.2, §5–§9; ARCHITECTURE.md §2–§6; PARAMETERS.md. Units: "quote" is raw token1 units
///      (ADR-013); `*Bps` is basis points out of 10_000; `*Ticks` is Uniswap ticks; times are unix seconds.
///      Where SPEC.md or PARAMETERS.md fixes a parameter name that carries no unit suffix, the name is kept
///      and the unit is stated in the parameter's NatSpec (ADR-016). The vault MUST NOT expose any function through which
///      the curator can direct assets to an arbitrary address (CLAUDE.md rule 7, I-07): no curator-callable
///      function below takes a recipient.
interface IHoldfastVault {
    // ─── Events: lifecycle ────────────────────────────────────────────────────────────────────────

    /// @notice The curated pool was initialized through the PoolManager.
    /// @param poolId Id of the curated pool.
    /// @param sqrtPriceX96 Initial pool price, Q64.96.
    event PoolInitialized(PoolId indexed poolId, uint160 sqrtPriceX96);

    /// @notice The owner seeded the vault; both positions exist and period 0 is open (ADR-019).
    /// @param owner The seeding owner, who receives the seed ActiveLP shares.
    /// @param amount0 Raw token0 units contributed.
    /// @param amount1 Raw token1 units contributed.
    /// @param activeSharesMinted ActiveLP shares minted to the owner (18 decimals).
    /// @param vaultLiquidity Liquidity added to the strategy position.
    /// @param benchmarkLiquidity Liquidity added to the benchmark position.
    event Seeded(
        address indexed owner,
        uint256 amount0,
        uint256 amount1,
        uint256 activeSharesMinted,
        uint128 vaultLiquidity,
        uint128 benchmarkLiquidity
    );

    // ─── Events: epoch flows ──────────────────────────────────────────────────────────────────────

    /// @notice A deposit was requested for an epoch.
    /// @param epoch Epoch index (equals the period index in which it will be settled).
    /// @param tranche Target tranche.
    /// @param user The depositor.
    /// @param amount0 Raw token0 units added to the user's pending deposit.
    /// @param amount1 Raw token1 units added to the user's pending deposit.
    event DepositRequested(
        uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 amount0, uint256 amount1
    );

    /// @notice A pending deposit was cancelled and its tokens returned.
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    /// @param user The depositor.
    /// @param amount0 Raw token0 units returned.
    /// @param amount1 Raw token1 units returned.
    event DepositCancelled(
        uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 amount0, uint256 amount1
    );

    /// @notice A withdrawal was requested; shares moved into vault escrow.
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    /// @param user The withdrawer.
    /// @param shares Tranche shares escrowed (18 decimals).
    event WithdrawRequested(uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 shares);

    /// @notice A pending withdrawal was cancelled and its shares returned.
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    /// @param user The withdrawer.
    /// @param shares Tranche shares returned (18 decimals).
    event WithdrawCancelled(uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 shares);

    /// @notice A settled epoch entitlement was claimed.
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    /// @param user The claimant.
    /// @param sharesMinted Tranche shares minted (18 decimals).
    /// @param refund0 Raw token0 units refunded in kind.
    /// @param refund1 Raw token1 units refunded in kind.
    /// @param payout0 Raw token0 units paid for the withdrawal.
    /// @param payout1 Raw token1 units paid for the withdrawal.
    event Claimed(
        uint64 indexed epoch,
        Tranche indexed tranche,
        address indexed user,
        uint256 sharesMinted,
        uint256 refund0,
        uint256 refund1,
        uint256 payout0,
        uint256 payout1
    );

    // ─── Events: periods and settlement ───────────────────────────────────────────────────────────

    /// @notice The period's quantities were frozen (by the hook at the first swap past the boundary, or by
    ///         `settlePeriod`).
    /// @param periodIndex The frozen period.
    /// @param frozenAt Unix timestamp of the freeze.
    /// @param frozenPrice Oracle sqrtPriceX96 read at freeze, 0 if unavailable or stale.
    event PeriodFrozen(uint64 indexed periodIndex, uint64 frozenAt, uint160 frozenPrice);

    /// @notice A period was settled; the same data is appended as an immutable `PeriodRecord`.
    /// @param periodIndex The settled period.
    /// @param sqrtPriceX96 Settlement price P.
    /// @param v0Quote V0, quote units.
    /// @param v1Quote V1, quote units.
    /// @param b0Quote B0, quote units.
    /// @param b1Quote B1, quote units.
    /// @param gradeQuote Signed grade, quote units.
    /// @param feeQuote Performance fee accrued to escrow, quote units.
    /// @param coverEscrowQuote Skill loss covered from escrow, quote units.
    /// @param coverBondQuote Skill loss covered from bond, quote units.
    /// @param stableQuote S after settlement, quote units.
    /// @param activeQuote J after settlement, quote units.
    /// @param escrowQuote E after settlement, quote units.
    event PeriodSettled(
        uint64 indexed periodIndex,
        uint160 sqrtPriceX96,
        uint256 v0Quote,
        uint256 v1Quote,
        uint256 b0Quote,
        uint256 b1Quote,
        int256 gradeQuote,
        uint256 feeQuote,
        uint256 coverEscrowQuote,
        uint256 coverBondQuote,
        uint256 stableQuote,
        uint256 activeQuote,
        uint256 escrowQuote
    );

    /// @notice A period was settled on the oracle-free path (SPEC.md §8.7).
    /// @param periodIndex The settled period.
    event DegradedSettlement(uint64 indexed periodIndex);

    /// @notice Reconciliation could not give ActiveLP a non-negative residual; StableLP absorbed the
    ///         shortfall (ACCOUNTING.md §9.2).
    /// @param periodIndex The settled period.
    /// @param shortfallQuote Quote units deducted from StableLP.
    event RoundingShortfall(uint64 indexed periodIndex, uint256 shortfallQuote);

    // ─── Events: curator, rebalance, policy ───────────────────────────────────────────────────────

    /// @notice The curator re-ranged the strategy position (also emitted for keeper rebalances).
    /// @param periodIndex The running period.
    /// @param oldLower Previous lower tick.
    /// @param oldUpper Previous upper tick.
    /// @param newLower New lower tick.
    /// @param newUpper New upper tick.
    /// @param swapIn Raw units of the input token swapped on the reference pool, 0 if none.
    /// @param swapOut Raw units of the output token received, 0 if none.
    /// @param liquidity Liquidity of the strategy position after the rebalance.
    event Rebalanced(
        uint64 indexed periodIndex,
        int24 oldLower,
        int24 oldUpper,
        int24 newLower,
        int24 newUpper,
        uint256 swapIn,
        uint256 swapOut,
        uint128 liquidity
    );

    /// @notice A permissionless keeper re-centred an out-of-range strategy position (SPEC.md §7.4).
    /// @param periodIndex The running period.
    /// @param keeper The caller.
    /// @param outOfRangeSeconds Continuous seconds the range had been out of range.
    event KeeperRebalanced(uint64 indexed periodIndex, address indexed keeper, uint256 outOfRangeSeconds);

    /// @notice The curator queued a policy; it applies at the next period open.
    /// @param policy The queued policy.
    event PolicyQueued(CuratorPolicy policy);

    /// @notice A queued policy became effective at a period open.
    /// @param periodIndex The period that opened with this policy.
    /// @param policy The applied policy.
    event PolicyApplied(uint64 indexed periodIndex, CuratorPolicy policy);

    // ─── Events: bond, escrow, curator status ─────────────────────────────────────────────────────

    /// @notice Bond was posted.
    /// @param from The payer.
    /// @param amount1 Raw token1 units posted.
    /// @param bondTotal1 Bond after posting, raw token1 units.
    event BondPosted(address indexed from, uint256 amount1, uint256 bondTotal1);

    /// @notice The curator requested a bond withdrawal.
    /// @param amount1 Raw token1 units requested.
    /// @param readyPeriodIndex Period index from which the withdrawal may be executed.
    event BondWithdrawalRequested(uint256 amount1, uint64 readyPeriodIndex);

    /// @notice Bond was paid out to the curator.
    /// @param curator The recipient.
    /// @param amount1 Raw token1 units paid.
    event BondWithdrawn(address indexed curator, uint256 amount1);

    /// @notice Bond was used to cover a skill loss; the tokens entered the managed pool.
    /// @param periodIndex The settled period.
    /// @param amount1 Raw token1 units moved from bond to strategy idle.
    event BondSlashed(uint64 indexed periodIndex, uint256 amount1);

    /// @notice A performance fee was accrued to unvested escrow.
    /// @param periodIndex The settled period.
    /// @param feeQuote Quote units added to escrow.
    event CuratorFeeAccrued(uint64 indexed periodIndex, uint256 feeQuote);

    /// @notice Unvested escrow was clawed back to depositors to cover a skill loss.
    /// @param periodIndex The settled period.
    /// @param amountQuote Quote units clawed back.
    event CuratorFeeClawedBack(uint64 indexed periodIndex, uint256 amountQuote);

    /// @notice Escrow vested and was paid out in kind into the curator's claimable buckets.
    /// @param periodIndex The settled period.
    /// @param amountQuote Quote value vested.
    /// @param amount0 Raw token0 units credited to `curatorPayable0`.
    /// @param amount1 Raw token1 units credited to `curatorPayable1`.
    event CuratorFeeVested(uint64 indexed periodIndex, uint256 amountQuote, uint256 amount0, uint256 amount1);

    /// @notice The curator claimed vested fees.
    /// @param curator The recipient.
    /// @param amount0 Raw token0 units paid.
    /// @param amount1 Raw token1 units paid.
    event CuratorFeesClaimed(address indexed curator, uint256 amount0, uint256 amount1);

    /// @notice The curator called `retire()`; they remain liable for the running period (ADR-010).
    /// @param curator The retiring curator.
    event CuratorRetired(address indexed curator);

    /// @notice `curatorActive` changed at a settlement (bond threshold crossed, or retired/removed).
    /// @param curator The curator.
    /// @param active New status.
    event CuratorStatusChanged(address indexed curator, bool active);

    /// @notice The owner replaced the curator (only allowed while the curator is inactive).
    /// @param oldCurator Previous curator.
    /// @param newCurator New curator.
    event CuratorReplaced(address indexed oldCurator, address indexed newCurator);

    // ─── Events: owner and guardian ───────────────────────────────────────────────────────────────

    /// @notice A bounded parameter change was queued.
    /// @param id Parameter id.
    /// @param value New value, in the parameter's unit.
    /// @param effectiveAt Unix timestamp from which the next settlement may apply it.
    event ParamChangeQueued(ParamId indexed id, uint256 value, uint64 effectiveAt);

    /// @notice A queued parameter change was applied at a settlement.
    /// @param id Parameter id.
    /// @param oldValue Previous value.
    /// @param newValue New value.
    event ParamChangeApplied(ParamId indexed id, uint256 oldValue, uint256 newValue);

    /// @notice An oracle change was queued (timelocked, PARAMETERS.md §3).
    /// @param oracle The proposed oracle.
    /// @param effectiveAt Unix timestamp from which `applyOracle` is allowed.
    event OracleQueued(address indexed oracle, uint64 effectiveAt);

    /// @notice The oracle was changed.
    /// @param oldOracle Previous oracle.
    /// @param newOracle New oracle.
    event OracleApplied(address indexed oldOracle, address indexed newOracle);

    /// @notice A reference-pool change was queued (timelocked, PARAMETERS.md §3).
    /// @param referencePoolId Id of the proposed reference pool.
    /// @param effectiveAt Unix timestamp from which `applyReferencePool` is allowed.
    event ReferencePoolQueued(PoolId indexed referencePoolId, uint64 effectiveAt);

    /// @notice The reference pool was changed.
    /// @param referencePoolId Id of the new reference pool.
    event ReferencePoolApplied(PoolId indexed referencePoolId);

    /// @notice The guardian address was set.
    /// @param oldGuardian Previous guardian.
    /// @param newGuardian New guardian.
    event GuardianSet(address indexed oldGuardian, address indexed newGuardian);

    /// @notice Unaccounted 6909 balance was credited to strategy idle (I-01, T-09).
    /// @param currency The swept currency.
    /// @param amount Raw units credited.
    event UnaccountedSwept(Currency indexed currency, uint256 amount);

    /// @notice Deposits and rebalances were paused. Withdrawals, claims, and settlement are unaffected.
    /// @param guardian The caller.
    event Paused(address indexed guardian);

    /// @notice The pause was lifted.
    /// @param guardian The caller.
    event Unpaused(address indexed guardian);

    // ─── Errors: access and wiring ────────────────────────────────────────────────────────────────

    /// @notice A required address argument was zero.
    error ZeroAddress();

    /// @notice `unlockCallback` was called by an address other than the PoolManager.
    error NotPoolManager();

    /// @notice `unlockCallback` received an unknown action tag.
    error UnknownAction();

    /// @notice Caller is not the hook (`onBoundary`).
    /// @param caller The offending caller.
    error OnlyHook(address caller);

    /// @notice Caller is not the curator.
    /// @param caller The offending caller.
    error OnlyCurator(address caller);

    /// @notice Caller is not the guardian.
    /// @param caller The offending caller.
    error OnlyGuardian(address caller);

    /// @notice Deposits and rebalances are paused.
    error VaultPaused();

    /// @notice The vault is not in a state that allows the call.
    /// @param current The current period state.
    error InvalidState(PeriodState current);

    // ─── Errors: lifecycle ────────────────────────────────────────────────────────────────────────

    /// @notice `initialize` was already called.
    error AlreadyInitialized();

    /// @notice The pool has not been initialized yet.
    error NotInitialized();

    /// @notice `seed` was already called.
    error AlreadySeeded();

    /// @notice A user flow was attempted before `seed`.
    error NotSeeded();

    /// @notice `seed` contributed less than the required minimum value or liquidity.
    /// @dev Two cases share this error (SPEC.md §5.2): contributed value below `100 x minRequestQuote`
    ///      (arguments in quote units) and benchmark liquidity below `minBenchmarkLiquidity` (arguments in v4
    ///      liquidity units).
    /// @param valueQuote Contributed value in quote units, or the benchmark liquidity the contribution buys.
    /// @param requiredQuote Required minimum, in the same unit as `valueQuote`.
    error SeedTooSmall(uint256 valueQuote, uint256 requiredQuote);

    /// @notice `token0` is not strictly below `token1`.
    /// @param token0 Offending token0.
    /// @param token1 Offending token1.
    error TokensNotSorted(address token0, address token1);

    /// @notice The LP fee is the dynamic-fee flag or above the v4 maximum.
    /// @param fee Offending fee.
    error InvalidFee(uint24 fee);

    /// @notice The tick spacing is outside the v4 bounds.
    /// @param tickSpacing Offending spacing.
    error InvalidTickSpacing(int24 tickSpacing);

    /// @notice The benchmark half-width is zero or not a multiple of the tick spacing.
    /// @param halfWidthTicks Offending half-width.
    /// @param tickSpacing Pool tick spacing.
    error InvalidBenchmarkHalfWidth(uint24 halfWidthTicks, int24 tickSpacing);

    // ─── Errors: epoch flows ──────────────────────────────────────────────────────────────────────

    /// @notice Both deposit amounts were zero.
    error ZeroAmount();

    /// @notice A request is below `minRequestQuote` (T-15).
    /// @param valueQuote Requested value, quote units.
    /// @param minRequestQuote Minimum, quote units.
    error BelowMinRequest(uint256 valueQuote, uint256 minRequestQuote);

    /// @notice The deposit would push pending value above `maxTvlQuote`.
    /// @param pendingValueQuote Pending value after the request, quote units.
    /// @param maxTvlQuote Cap, quote units.
    error TvlCapExceeded(uint256 pendingValueQuote, uint256 maxTvlQuote);

    /// @notice The epoch is already settled, so the request can no longer be cancelled.
    /// @param epoch Epoch index.
    error EpochAlreadySettled(uint64 epoch);

    /// @notice The epoch is not settled yet, so nothing is claimable.
    /// @param epoch Epoch index.
    error EpochNotSettled(uint64 epoch);

    /// @notice The caller has nothing to claim or cancel in this (epoch, tranche).
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    error NothingToClaim(uint64 epoch, Tranche tranche);

    /// @notice The PoolManager credited a different amount than was transferred (T-19).
    /// @param currency The token.
    /// @param expected Amount transferred.
    /// @param paid Amount credited by `settle()`.
    error UnexpectedAmountSettled(Currency currency, uint256 expected, uint256 paid);

    // ─── Errors: curator and rebalance ────────────────────────────────────────────────────────────

    /// @notice The curator is not active (bond too small, retired, or removed).
    error CuratorNotActive();

    /// @notice The rebalance deadline passed.
    /// @param deadline The supplied deadline.
    error DeadlineExpired(uint256 deadline);

    /// @notice The rebalance cooldown has not elapsed.
    /// @param readyAt Unix timestamp from which a rebalance is allowed.
    error RebalanceCooldownActive(uint256 readyAt);

    /// @notice A tick is not aligned to `tickSpacing`.
    /// @param tick Offending tick.
    /// @param tickSpacing The pool's tick spacing.
    error TickNotAligned(int24 tick, int24 tickSpacing);

    /// @notice The range is empty, inverted, or outside TickMath bounds.
    /// @param lower Offending lower tick.
    /// @param upper Offending upper tick.
    error InvalidTickRange(int24 lower, int24 upper);

    /// @notice The range width is outside the curator policy bounds.
    /// @param widthTicks Requested width in ticks.
    /// @param minWidthTicks Policy minimum.
    /// @param maxWidthTicks Policy maximum.
    error RangeWidthOutOfBounds(uint256 widthTicks, uint24 minWidthTicks, uint24 maxWidthTicks);

    /// @notice `requireInRange` is set and the new range excludes the oracle tick.
    /// @param oracleTick The oracle tick.
    /// @param lower Requested lower tick.
    /// @param upper Requested upper tick.
    error RangeExcludesOracleTick(int24 oracleTick, int24 lower, int24 upper);

    /// @notice A policy violates the global width bounds.
    /// @param minWidthTicks Policy minimum.
    /// @param maxWidthTicks Policy maximum.
    error PolicyOutOfBounds(uint24 minWidthTicks, uint24 maxWidthTicks);

    /// @notice The oracle has no usable price: it reverted, or the price is older than `maxOracleAge`
    ///         (and the outage window has not yet elapsed during settlement).
    error OracleUnavailable();

    /// @notice |spot − oracle| exceeds `maxOracleDeviationBps` at rebalance (SPEC.md §7.2).
    /// @param deviationBps Measured deviation, bps, rounded up.
    error OracleDeviationTooHigh(uint256 deviationBps);

    /// @notice |spot − oracle| exceeds `maxOracleDeviationBps` during settlement; retry next block
    ///         (SPEC.md §8.2).
    /// @param deviationBps Measured deviation, bps, rounded up.
    error SpotDeviationTooHigh(uint256 deviationBps);

    /// @notice The rebalance swap is larger than `maxSwapBps` of V.
    /// @param swapValueQuote Swap input value, quote units, rounded up.
    /// @param maxSwapValueQuote Allowed maximum, quote units.
    error SwapTooLarge(uint256 swapValueQuote, uint256 maxSwapValueQuote);

    /// @notice The reference-pool swap returned less than the curator or oracle bound.
    /// @param amountOut Realised output, raw units.
    /// @param minAmountOut Binding minimum, raw units.
    error InsufficientSwapOutput(uint256 amountOut, uint256 minAmountOut);

    /// @notice No reference pool is configured but a swap was requested.
    error ReferencePoolNotSet();

    /// @notice `keeperRebalance` conditions are not met (SPEC.md §7.4).
    error KeeperNotEligible();

    // ─── Errors: bond ─────────────────────────────────────────────────────────────────────────────

    /// @notice Requested more bond than is held.
    /// @param requested1 Requested, raw token1 units.
    /// @param available1 Available, raw token1 units.
    error InsufficientBond(uint256 requested1, uint256 available1);

    /// @notice Withdrawing would leave the bond below `minBondBps x A` while the curator is not retiring.
    /// @param remaining1 Bond after withdrawal, raw token1 units.
    /// @param required1 Required bond, raw token1 units.
    error BondBelowMinimum(uint256 remaining1, uint256 required1);

    /// @notice A bond withdrawal is already pending.
    error BondWithdrawalPending();

    /// @notice There is no pending bond withdrawal.
    error NoPendingBondWithdrawal();

    /// @notice The bond withdrawal delay has not elapsed.
    /// @param readyPeriodIndex Period index from which execution is allowed.
    error BondWithdrawalNotReady(uint64 readyPeriodIndex);

    /// @notice The curator already retired.
    error AlreadyRetired();

    // ─── Errors: settlement ───────────────────────────────────────────────────────────────────────

    /// @notice `settlePeriod` was called before `periodEnd`.
    /// @param periodEnd The running period's end, unix seconds.
    error PeriodNotEnded(uint256 periodEnd);

    // ─── Errors: owner configuration ──────────────────────────────────────────────────────────────

    /// @notice A parameter value is outside its PARAMETERS.md bound.
    /// @param id Parameter id.
    /// @param value Offending value.
    /// @param min Inclusive lower bound.
    /// @param max Inclusive upper bound.
    error ParamOutOfBounds(ParamId id, uint256 value, uint256 min, uint256 max);

    /// @notice A timelocked action is not yet executable.
    /// @param readyAt Unix timestamp from which it may be applied.
    error TimelockNotElapsed(uint256 readyAt);

    /// @notice There is nothing queued to apply.
    error NothingQueued();

    /// @notice The new oracle's price deviates too far from the old oracle's at apply time (T-17).
    /// @param deviationBps Measured deviation, bps, rounded up.
    error OracleContinuityViolation(uint256 deviationBps);

    /// @notice The reference pool's currencies differ from the curated pool's (T-16).
    error ReferencePoolCurrencyMismatch();

    /// @notice The reference pool's hook is a Holdfast hook (PARAMETERS.md §3).
    error ReferencePoolIsHoldfast();

    /// @notice The curator is still active, so it cannot be replaced.
    error CuratorStillActive();

    /// @notice There is no unaccounted balance to sweep.
    /// @param currency The currency.
    error NothingToSweep(Currency currency);

    // ─── Hook-facing ──────────────────────────────────────────────────────────────────────────────

    /// @notice Freezes the period's quantities at the boundary (SPEC.md §5.1).
    /// @dev Read-only with respect to the PoolManager: runs inside a trader's unlock and MUST NOT call any
    ///      state-changing PoolManager function. Idempotent per period. The oracle read is wrapped in
    ///      `try/catch` with a gas cap; `frozenPrice` stays 0 if it fails or is stale. Sets state `Closing`.
    /// @custom:access Hook only
    /// @custom:emits PeriodFrozen
    function onBoundary() external;

    // ─── Owner: lifecycle and configuration ───────────────────────────────────────────────────────

    /// @notice Initializes the curated pool at `sqrtPriceX96` through the PoolManager (DEPLOYMENT.md §4).
    /// @dev Once. The hook's `beforeInitialize` enforces `sender == vault` and the pool-key checks.
    /// @custom:access Owner only
    /// @custom:emits PoolInitialized
    /// @param sqrtPriceX96 Initial pool price, Q64.96.
    function initialize(
        uint160 sqrtPriceX96
    ) external;

    /// @notice Seeds the vault once, before any user deposit: creates both positions, mints seed ActiveLP
    ///         shares to the owner, and opens period 0 (DEPLOYMENT.md §5, ADR-019).
    /// @dev The strategy range is the default policy's `keeperHalfWidthTicks` centred on the oracle tick;
    ///      the benchmark range follows SPEC.md §8.8. Reverts `SeedTooSmall` below
    ///      `100 x minRequestQuote` or `minBenchmarkLiquidity`. Pulls tokens from the owner.
    /// @custom:access Owner only, once
    /// @custom:emits Seeded
    /// @param amount0 Raw token0 units to contribute.
    /// @param amount1 Raw token1 units to contribute.
    /// @return activeSharesMinted ActiveLP shares minted to the owner (18 decimals).
    function seed(
        uint256 amount0,
        uint256 amount1
    ) external returns (uint256 activeSharesMinted);

    /// @notice Queues a bounded parameter change (PARAMETERS.md §2).
    /// @dev Reverts `ParamOutOfBounds` at queue time. Applies at the first settlement after `paramDelay`
    ///      has elapsed. `paramDelay` itself can only be increased without delay.
    /// @custom:access Owner only
    /// @custom:emits ParamChangeQueued
    /// @param id Parameter id.
    /// @param value New value, in the unit stated on `ParamId`.
    function queueParam(
        ParamId id,
        uint256 value
    ) external;

    /// @notice Queues an oracle change, timelocked by `max(paramDelay, 2 x periodLength)`.
    /// @custom:access Owner only
    /// @custom:emits OracleQueued
    /// @param newOracle The proposed `IPriceOracle`.
    function queueOracle(
        address newOracle
    ) external;

    /// @notice Applies the queued oracle after the timelock, if its price is within deviation of the old
    ///         oracle's price (T-17).
    /// @custom:access Owner only
    /// @custom:emits OracleApplied
    function applyOracle() external;

    /// @notice Queues a reference-pool change for rebalance swaps, timelocked by `paramDelay` (ADR-005).
    /// @dev Same currencies as the curated pool; hooks must not be a Holdfast hook.
    /// @custom:access Owner only
    /// @custom:emits ReferencePoolQueued
    /// @param key The proposed reference pool key.
    function queueReferencePool(
        PoolKey calldata key
    ) external;

    /// @notice Applies the queued reference pool after the timelock.
    /// @custom:access Owner only
    /// @custom:emits ReferencePoolApplied
    function applyReferencePool() external;

    /// @notice Sets the guardian, who may pause deposits and rebalances only.
    /// @custom:access Owner only
    /// @custom:emits GuardianSet
    /// @param newGuardian The guardian address.
    function setGuardian(
        address newGuardian
    ) external;

    /// @notice Credits 6909 balance above the sum of all ledger buckets to strategy idle (I-01, T-09).
    /// @dev Can never touch an accounted bucket. Benefits ActiveLP as residual claimant.
    /// @custom:access Owner only
    /// @custom:emits UnaccountedSwept
    /// @param currency The currency to sweep.
    function sweepUnaccounted(
        Currency currency
    ) external;

    /// @notice Replaces the curator; allowed only while `curatorActive == false` (SPEC.md §7.7).
    /// @dev The previous curator's bond remains subject to `bondUnlockPeriods`.
    /// @custom:access Owner only
    /// @custom:emits CuratorReplaced
    /// @param newCurator The new curator.
    function replaceCurator(
        address newCurator
    ) external;

    // ─── Guardian ─────────────────────────────────────────────────────────────────────────────────

    /// @notice Blocks `requestDeposit`, `rebalance`, and `keeperRebalance`.
    /// @dev Never blocks withdrawals, claims, cancellations, settlement, or bond posting (CLAUDE.md rule 3).
    /// @custom:access Guardian only
    /// @custom:emits Paused
    function pause() external;

    /// @notice Lifts the pause.
    /// @custom:access Guardian only
    /// @custom:emits Unpaused
    function unpause() external;

    // ─── Depositors ───────────────────────────────────────────────────────────────────────────────

    /// @notice Requests a deposit into a tranche, executed at the next settlement (SPEC.md §6.1).
    /// @dev Reverts if paused, both amounts zero, value below `minRequestQuote`, or pending value would
    ///      exceed `maxTvlQuote`. Requests made while `Closing` go to the next epoch. Tokens move into the
    ///      PoolManager as ERC-6909 claims owned by the vault.
    /// @custom:access Anyone
    /// @custom:emits DepositRequested
    /// @param tranche Target tranche.
    /// @param amount0 Raw token0 units to deposit.
    /// @param amount1 Raw token1 units to deposit.
    /// @return epoch The epoch in which the request will be settled.
    function requestDeposit(
        Tranche tranche,
        uint256 amount0,
        uint256 amount1
    ) external returns (uint64 epoch);

    /// @notice Cancels the caller's whole pending deposit in an unsettled epoch (SPEC.md §6.2).
    /// @custom:access Anyone with a pending deposit; not blocked by pause
    /// @custom:emits DepositCancelled
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    function cancelDeposit(
        uint64 epoch,
        Tranche tranche
    ) external;

    /// @notice Requests a withdrawal of tranche shares, executed at the next settlement (SPEC.md §6.3).
    /// @dev Moves `shares` into vault escrow; burned at settlement. MUST NOT be blocked by `paused`.
    ///      Requests made while `Closing` go to the next epoch.
    /// @custom:access Any shareholder; never blocked
    /// @custom:emits WithdrawRequested
    /// @param tranche Tranche.
    /// @param shares Tranche shares (18 decimals).
    /// @return epoch The epoch in which the request will be settled.
    function requestWithdraw(
        Tranche tranche,
        uint256 shares
    ) external returns (uint64 epoch);

    /// @notice Cancels the caller's pending withdrawal in an unsettled epoch and returns the shares
    ///         (SPEC.md §6.4).
    /// @custom:access Anyone with a pending withdrawal; never blocked
    /// @custom:emits WithdrawCancelled
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    function cancelWithdraw(
        uint64 epoch,
        Tranche tranche
    ) external;

    /// @notice Claims the caller's entitlement for a settled epoch: mints shares for the filled deposit,
    ///         refunds the unfilled StableLP part in kind, and pays out the withdrawal (SPEC.md §6.5).
    /// @dev Each (epoch, tranche, user, side) is claimable once. Rounds down (ACCOUNTING.md §8.2–§8.3).
    ///      Never blocked by pause or by the oracle.
    /// @custom:access Anyone with an entitlement
    /// @custom:emits Claimed
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    /// @return result The amounts minted, refunded, and paid.
    function claim(
        uint64 epoch,
        Tranche tranche
    ) external returns (ClaimResult memory result);

    // ─── Curator ──────────────────────────────────────────────────────────────────────────────────

    /// @notice Queues a policy that takes effect at the next period open (SPEC.md §7.1).
    /// @custom:access Curator only
    /// @custom:emits PolicyQueued
    /// @param newPolicy The policy; widths must lie within the global bounds.
    function setPolicy(
        CuratorPolicy calldata newPolicy
    ) external;

    /// @notice Re-ranges the strategy position, optionally swapping on the reference pool (SPEC.md §7.2).
    /// @dev All eight conditions of SPEC.md §7.2 apply. Executes inside one unlock: remove liquidity,
    ///      optional reference-pool swap (never the curated pool, ADR-005), add liquidity, net deltas into
    ///      strategy idle, mirror the range to the hook. No parameter names a recipient (CLAUDE.md rule 7).
    /// @custom:access Curator only; state `Open`; not paused
    /// @custom:emits Rebalanced
    /// @param p The rebalance parameters.
    function rebalance(
        RebalanceParams calldata p
    ) external;

    /// @notice Lossless re-centre of an out-of-range position by anyone (SPEC.md §7.4).
    /// @dev Eligible only after `policy.keeperDelaySeconds` continuously out of range, with a fresh oracle
    ///      within deviation, cooldown elapsed, state `Open`, not paused. No swap. Works in passive mode.
    /// @custom:access Anyone, when eligible
    /// @custom:emits Rebalanced, KeeperRebalanced
    function keeperRebalance() external;

    /// @notice Posts bond in token1 (SPEC.md §7.5).
    /// @dev Pulls from `msg.sender`; anyone may post. Never blocked by pause.
    /// @custom:access Anyone
    /// @custom:emits BondPosted
    /// @param amount1 Raw token1 units.
    function postBond(
        uint256 amount1
    ) external;

    /// @notice Requests a bond withdrawal, executable after `bondUnlockPeriods` settlements.
    /// @dev Reverts `BondBelowMinimum` if the remainder is below `minBondBps x A` unless retiring.
    /// @custom:access Curator only
    /// @custom:emits BondWithdrawalRequested
    /// @param amount1 Raw token1 units.
    function requestBondWithdrawal(
        uint256 amount1
    ) external;

    /// @notice Pays out a matured bond withdrawal to the curator; bond used for shortfalls during the
    ///         delay is deducted first (SPEC.md §7.5).
    /// @custom:access Curator only
    /// @custom:emits BondWithdrawn
    function executeBondWithdrawal() external;

    /// @notice Sets `curatorActive = false` for future periods; liability for the running period is kept
    ///         and the bond stays locked for `bondUnlockPeriods` more settlements (ADR-010).
    /// @custom:access Curator only
    /// @custom:emits CuratorRetired
    function retire() external;

    /// @notice Pays vested curator fees to the curator (SPEC.md §7.6).
    /// @dev The recipient is always the curator; there is no recipient parameter (CLAUDE.md rule 7).
    /// @custom:access Curator only
    /// @custom:emits CuratorFeesClaimed
    function claimCuratorFees() external;

    // ─── Permissionless ───────────────────────────────────────────────────────────────────────────

    /// @notice Settles the current period: grades the curator, applies escrow/bond, runs the tranche
    ///         waterfall, processes queued flows, re-centres the benchmark, and opens the next period.
    /// @dev Permissionless. Reverts `PeriodNotEnded` before `periodEnd`. Executes entirely inside one
    ///      PoolManager unlock, in the order of SPEC.md §8. Has an oracle-free fallback (SPEC.md §8.7) so
    ///      withdrawals can never be blocked (CLAUDE.md rule 3). Changing the order is a spec change.
    /// @custom:access Anyone
    /// @custom:emits PeriodSettled, DegradedSettlement, PeriodFrozen, BondSlashed, CuratorFeeAccrued,
    ///         CuratorFeeClawedBack, CuratorFeeVested, CuratorStatusChanged, RoundingShortfall,
    ///         PolicyApplied, ParamChangeApplied
    /// @return record The immutable `PeriodRecord` appended for the settled period.
    function settlePeriod() external returns (PeriodRecord memory record);

    // ─── Views: immutables and wiring ─────────────────────────────────────────────────────────────

    /// @notice The v4 PoolManager.
    function poolManager() external view returns (address);

    /// @notice The bound `HoldfastHook`.
    function hook() external view returns (address);

    /// @notice The curated pool's key.
    function poolKey() external view returns (PoolKey memory);

    /// @notice The sum of every ledger bucket denominated in `currency` (ARCHITECTURE.md §3, I-01). Equals the
    ///         vault's ERC-6909 balance of `currency` in the PoolManager outside of an unlock.
    /// @param currency token0 or token1 of the curated pool.
    /// @return amount Raw token units accounted to the vault.
    function accountedBalance(
        Currency currency
    ) external view returns (uint256 amount);

    /// @notice The StableLP share token (`hfSTABLE`).
    function stableToken() external view returns (address);

    /// @notice The ActiveLP share token (`hfACTIVE`).
    function activeToken() external view returns (address);

    /// @notice Half-width of the benchmark range, in ticks. Immutable (SPEC.md §3.2).
    function benchmarkHalfWidthTicks() external view returns (uint24);

    /// @notice Minimum request value, quote units (PARAMETERS.md §1).
    function minRequestQuote() external view returns (uint256);

    /// @notice The current price oracle.
    function oracle() external view returns (address);

    /// @notice The configured reference pool, or an empty key if none.
    function referencePoolKey() external view returns (PoolKey memory);

    /// @notice The guardian address.
    function guardian() external view returns (address);

    /// @notice Whether deposits and rebalances are paused.
    function paused() external view returns (bool);

    // ─── Views: SPEC.md §9 ────────────────────────────────────────────────────────────────────────

    /// @notice The running period.
    /// @return periodIndex Index of the running period (equals the open epoch index).
    /// @return periodStart Unix timestamp at which it opened.
    /// @return periodEnd Unix timestamp at which its boundary fires.
    function currentPeriod() external view returns (uint64 periodIndex, uint64 periodStart, uint64 periodEnd);

    /// @notice Lifecycle state of the running period.
    function state() external view returns (PeriodState);

    /// @notice Valuation of live state at the current oracle price. Reverts `OracleUnavailable` if none.
    /// @return vQuote V, quote units.
    /// @return bQuote B, quote units.
    /// @return aQuote A = V + B, quote units.
    /// @return sqrtPriceX96 P, the oracle price used.
    function previewValuation()
        external
        view
        returns (uint256 vQuote, uint256 bQuote, uint256 aQuote, uint160 sqrtPriceX96);

    /// @notice The ledger as of the last settlement.
    /// @return stableQuote S, quote units.
    /// @return activeQuote J, quote units.
    /// @return escrowQuote E (unvested), quote units.
    /// @return v0Quote V0, quote units.
    /// @return b0Quote B0, quote units.
    function ledger()
        external
        view
        returns (uint256 stableQuote, uint256 activeQuote, uint256 escrowQuote, uint256 v0Quote, uint256 b0Quote);

    /// @notice Price per share of a tranche as of the last settlement.
    /// @dev Rounds down. Quote units per 1e18 shares, scaled by 1e18 (`PPS_SCALE`).
    /// @param tranche Tranche.
    /// @return ppsE18 Share price.
    function sharePrice(
        Tranche tranche
    ) external view returns (uint256 ppsE18);

    /// @notice A user's open requests in an (epoch, tranche).
    /// @param user The user.
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    function pendingOf(
        address user,
        uint64 epoch,
        Tranche tranche
    ) external view returns (UserEpochPosition memory);

    /// @notice A user's claimable entitlement in a settled (epoch, tranche); zeros if not settled or
    ///         already claimed.
    /// @param user The user.
    /// @param epoch Epoch index.
    /// @param tranche Tranche.
    function claimableOf(
        address user,
        uint64 epoch,
        Tranche tranche
    ) external view returns (ClaimResult memory);

    /// @notice Curator bond state.
    function bondInfo() external view returns (BondInfo memory);

    /// @notice Curator status and claimables.
    function curatorInfo() external view returns (CuratorInfo memory);

    /// @notice The policy in force for the running period.
    function policy() external view returns (CuratorPolicy memory);

    /// @notice The parameters in force.
    function params() external view returns (Params memory);

    /// @notice The quantities frozen at the latest period boundary. Valid for the running period only while
    ///         `periodIndex` equals the running period's index (ADR-023); the slots are never zeroed.
    function frozenQuantities() external view returns (FrozenQuantities memory);

    /// @notice The immutable record of a settled period.
    /// @param periodIndex Index of a settled period.
    function periodRecord(
        uint64 periodIndex
    ) external view returns (PeriodRecord memory);

    /// @notice Time-in-range stats of the strategy position, read from the hook.
    /// @return inRange Whether the strategy range contains the current tick.
    /// @return outOfRangeSince Unix timestamp since which it has been out of range, 0 if in range.
    /// @return inRangeSecondsThisPeriod Seconds in range during the running period.
    function rangeStats() external view returns (bool inRange, uint64 outOfRangeSince, uint64 inRangeSecondsThisPeriod);

    /// @notice Whether `keeperRebalance()` would succeed now (DEPLOYMENT.md §8).
    function keeperEligible() external view returns (bool);
}
