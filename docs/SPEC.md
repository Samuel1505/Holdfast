# SPEC.md — Mechanism specification

> Status: **Normative. Highest precedence.** Every behaviour of the system is defined here. Formulas
> referenced as `A§n` live in `ACCOUNTING.md`. Parameters referenced in `monospace` are defined in
> `PARAMETERS.md`. Keywords MUST / MUST NOT / SHOULD follow RFC 2119.
>
> **Implementation status:** this is the full target specification, not a claim that the current
> reduced demo build implements every behavior. ADR-035 records intentional omissions and the places
> where deployed code currently differs (including requests during `Closing`, keeper rebalance, and
> oracle-free degraded settlement). Those acceptance gaps remain open.

---

## 1. Scope

This document specifies `HoldfastHook`, `HoldfastVault`, `TrancheToken`, and the `IPriceOracle`
contract surface. It does not specify the dashboard or keeper implementation beyond the calls they make.

---

## 2. Definitions (short form — full list in `GLOSSARY.md`)

| Symbol | Meaning | Unit |
|---|---|---|
| `P` | Oracle price of token0 in token1, expressed as `sqrtPriceX96` in raw token units | Q64.96 |
| `V` | Vault strategy value: vault position amounts + uncollected fees + `strategyIdle`, valued at `P` | quote (token1 raw units) |
| `B` | Benchmark value: benchmark position amounts + uncollected fees + `benchmarkIdle`, valued at `P` | quote |
| `A` | Total managed assets `V + B` | quote |
| `S`, `J` | StableLP and ActiveLP claims | quote |
| `E` | Curator escrow (unvested performance fee) claim | quote |
| `V0`, `B0` | `V` and `B` recorded at the start of the current period | quote |
| `V1`, `B1` | `V` and `B` at the end of the period (from frozen quantities) | quote |
| period | Interval `[periodStart, periodEnd)` of length `periodLength` | seconds |
| epoch | Deposit/withdraw batch; epoch `k` is settled at the settlement that closes period `k` | — |

Token ordering follows v4: `token0 < token1` by address. **token1 is the quote currency** for all value
accounting. Deployment config MUST choose the pair so token1 is the intended quote (e.g. USDC); if the
natural quote sorts as token0, the oracle adapter inverts and the docs/UI label accordingly
(`V4_INTEGRATION.md §9`).

---

## 3. Contracts and immutables

### 3.1 `HoldfastHook`

Immutables: `poolManager`, `initializer`.
Storage (set once): `vault`, `poolId`.
Storage (vault-updated): `periodIndex` (uint64), `periodEnd` (uint64), `boundaryFired` (bool, cleared by
`setPeriod`; ADR-017), `activeLower`, `activeUpper` (int24), range tracking (`RangeTracking` struct, `A§10`).

Permissions (MUST be exactly these; address flags mined to match):

| Flag | Value |
|---|---|
| `beforeInitialize` | true |
| `afterInitialize` | false |
| `beforeAddLiquidity` | true |
| `afterAddLiquidity` | false |
| `beforeRemoveLiquidity` | false |
| `afterRemoveLiquidity` | false |
| `beforeSwap` | true |
| `afterSwap` | true |
| `beforeDonate` | true |
| `afterDonate` | false |
| all `*ReturnDelta` | false |

`beforeRemoveLiquidity` is intentionally **not** used: positions are keyed by owner, so no other address
can remove the vault's liquidity, and nobody else can hold a position (adds are gated).

### 3.2 `HoldfastVault`

Immutables: `poolManager`, `hook`, `settlement` (the `HoldfastSettlement` engine; ADR-031a), `token0`, `token1`, `fee`,
`tickSpacing`, `benchmarkHalfWidthTicks`, `stableToken`, `activeToken` (deployed by the vault's constructor),
`minRequestQuote`, `minBenchmarkLiquidity`, `VAULT_SALT = bytes32(uint256(1))`,
`BENCHMARK_SALT = bytes32(uint256(2))`. The oracle and reference pool are *not* immutable (`PARAMETERS.md §3`).

`HoldfastSettlement` is a stateless, pure computation contract (grade, fee, cover, outflow fraction, benchmark swap
plan, reconciliation, period record). It holds no assets and no claims and has no privileged caller. The vault passes
it values and applies what it returns, and re-checks `S + J + E == A_live` itself before committing (§8.4,
`SettlementIdentityViolated`). `HoldfastLens` is a stateless view contract that decodes the vault's struct views
from raw slots (`extsload`); it is not part of custody.

`benchmarkHalfWidthTicks` is immutable for the life of the vault: the benchmark definition MUST NOT change.

### 3.3 `TrancheToken`

ERC-20, 18 decimals, created by `HoldfastFlows` with the flows book as immutable minter; `mint`/`burn` callable only
by the flows book; `burn(amount)` burns only the flows book's own balance (the withdrawal escrow; ADR-035).
Names: "Holdfast StableLP" (`hfSTABLE`),
"Holdfast ActiveLP" (`hfACTIVE`). Standard transfers allowed (shares are composable).

---

## 4. Hook behaviour

### 4.1 `bindVault(address vault_)`
- MUST revert unless `msg.sender == initializer` and `vault == address(0)`.
- Sets `vault`. Emits `VaultBound(vault_)`.

### 4.2 `beforeInitialize(sender, key, sqrtPriceX96)`
MUST revert unless all hold:
- `sender == vault`;
- `key.hooks == address(this)`;
- `poolId` not yet set (one pool per hook);
- `key.currency0` and `key.currency1` are not native (`!Currency.isAddressZero()`);
- `key.fee` is not the dynamic-fee flag.
Sets `poolId = key.toId()`.

### 4.3 `beforeAddLiquidity(sender, key, params, hookData)`
- MUST revert with `OnlyVaultLiquidity()` unless `sender == vault`.
- Returns selector.

### 4.4 `beforeDonate(...)`
- MUST always revert with `DonationsDisabled()`. (A donation would credit the benchmark and distort
  grading.)

### 4.5 `beforeSwap(sender, key, params, hookData)`
- If `periodEnd != 0`, `!boundaryFired`, and `block.timestamp >= periodEnd`:
  - require `gasleft() >= BOUNDARY_GAS_LIMIT * 64 / 63 + BOUNDARY_GAS_RESERVE`, else revert
    `InsufficientGasForBoundary()` (T-20, ADR-023). This is the only revert on the swap path and depends solely
    on the gas the swapper supplied;
  - set `boundaryFired = true` **before** the external call;
  - `try IHoldfastVault(vault).onBoundary{gas: BOUNDARY_GAS_LIMIT}()` — on failure emit
    `BoundaryCallbackFailed(periodIndex, reason)` and continue.
- MUST NOT revert for any reason originating in the vault or oracle; the gas check above is the sole exception.
- Returns `(selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0)`.

`BOUNDARY_GAS_LIMIT` is a constant set to 2× the measured worst-case `onBoundary` gas (450,000 for a worst case of about 220k; typical about 130k-190k; ADR-027, ADR-030; the oracle read is capped at `ORACLE_GAS_CAP`), so a misbehaving
vault cannot grief swappers with unbounded gas. `BOUNDARY_GAS_RESERVE` (100,000 after M3) covers the rest of the
swap. Both were sized in M3 (ADR-023, ADR-030).

### 4.6 `afterSwap(sender, key, params, delta, hookData)`
- Reads current tick via `StateLibrary.getSlot0`.
- Updates range tracking against `[activeLower, activeUpper)` per `A§10` (O(1), no external calls).
- Returns `(selector, 0)`.

### 4.7 Vault-only setters
- `setActiveRange(int24 lower, int24 upper)` — updates mirror and re-evaluates `inRange` at current tick.
- `setPeriod(uint64 periodIndex, uint64 periodEnd)` — called at seed (period 0) and at every settlement;
  stores both values and clears `boundaryFired`. MUST revert `InvalidPeriod` unless `newPeriodEnd > block.timestamp`
  and, after the first call, both the index and the end strictly advance (ADR-028).
- Both MUST revert unless `msg.sender == vault`. These are the hook's only vault-only setters; `bindVault`
  (§4.1) is the only other non-callback state change (ADR-017).
- `rangeStats()` (view) returns `inRange`, `outOfRangeSince`, and cumulative in-range seconds accrued to
  now. In-range seconds are never reset; the vault snapshots the value at each period open.

---

## 5. Periods

- Period 0 starts at vault `seed` (ADR-019), not at `initialize`: `V0`/`B0` and `curatorLiable` are defined
  only once the positions and bond exist. `initialize` only creates the pool. `periodEnd = periodStart + periodLength`.
- `periodLength` changes queued by owner apply from the **next** period opened after the change is due.
- A period is **Open** until its quantities are frozen; then **Closing** until `settlePeriod()` completes.
- Freezing happens exactly once per period, by whichever comes first:
  1. hook `beforeSwap` on the first swap with `block.timestamp >= periodEnd` → `onBoundary()`;
  2. `settlePeriod()` called with `block.timestamp >= periodEnd` and no freeze yet.
- If several periods elapse with no swap and no settlement, the next settlement closes **one** period
  covering the whole elapsed interval (period index increments by one; `periodStart` of the next period
  is the settlement timestamp). No empty periods are created.

### 5.1 `onBoundary()` (vault)
- MUST revert unless `msg.sender == hook`.
- MUST be idempotent per period (second call is a no-op).
- Freezes `FrozenQuantities` (`A§3.4`), never zeroing storage; validity is the stored `periodIndex` (ADR-023): for each position — liquidity, ticks, uncollected fees computed
  from `getFeeGrowthInside` minus position `feeGrowthInsideLast` (`A§3.2`); and `strategyIdle0/1`,
  `benchmarkIdle0/1`; and `frozenAt = block.timestamp`.
- Attempts `oracle.latestSqrtPrice()` via `try/catch` with a gas cap; it returns `(sqrtPriceX96, updatedAt)`
  (ADR-018). If `block.timestamp − updatedAt ≤ maxOracleAge`, stores `frozenPrice`; otherwise leaves it zero.
- MUST NOT call any state-changing PoolManager function (we are inside the trader's unlock).
- Sets state `Closing`. Emits `PeriodFrozen(periodIndex, frozenAt, frozenPrice)`.

### 5.2 `initialize(sqrtPriceX96)` and `seed(amount0, amount1)` — owner, once each (ADR-019)
- `initialize` MUST revert `AlreadyInitialized` on a second call. It calls `poolManager.initialize(key, sqrtPriceX96)`
  (the hook's `beforeInitialize` enforces §4.2) and leaves the state `Uninitialized`. Emits `PoolInitialized`.
- `postBond` is allowed while `Uninitialized`; the deployment posts the bond before `seed` (`DEPLOYMENT.md §4`).
- `seed` MUST revert `NotInitialized` before `initialize`, `AlreadySeeded` on a second call, and `SeedTooSmall`
  if the contributed value is below `100 × minRequestQuote` or the benchmark liquidity is below
  `minBenchmarkLiquidity`. It pulls the tokens from the owner, then in one unlock: creates the benchmark position
  (`§8.8` range, `benchmarkBps` of the amounts) and the strategy position (range = the default policy's
  `keeperHalfWidthTicks` centred on the oracle tick, aligned to `tickSpacing`), mints seed ActiveLP shares to the
  owner at the empty-tranche price (`EpochMath.sharesFor(A, 0, 0)`, ADR-022/026), records `V0`/`B0` at the oracle
  price and sets `J = A = V0 + B0` (ADR-028), computes `curatorActive` and captures
  `curatorLiable`, sets `periodStart = block.timestamp`, calls `hook.setPeriod(0, periodEnd)` and
  `hook.setActiveRange`, and sets the state to `Open`. Emits `Seeded`.
- The §6 flows MUST revert `NotSeeded` before `seed`.

---

## 6. Deposits and withdrawals

All flows are asynchronous and batched by epoch. The current epoch index equals the current period index.

### 6.1 `requestDeposit(Tranche t, uint256 amount0, uint256 amount1) → uint64 epoch`
- MUST revert if `paused`, if both amounts are zero, or if the resulting pending value would exceed
  `maxTvlQuote` at the last settlement price.
- Pulls tokens into the PoolManager and mints 6909 claims to the vault (`ARCHITECTURE.md §5.1`).
- Records `deposits[epoch][t][msg.sender] += (amount0, amount1)` and aggregates.
- Emits `DepositRequested(epoch, t, user, amount0, amount1)`.
- Deposits requested while the period is `Closing` go to the **next** epoch.

### 6.2 `cancelDeposit(uint64 epoch, Tranche t)`
- Allowed only while `epoch` is unsettled. Burns the 6909 claims and returns the tokens.

### 6.3 `requestWithdraw(Tranche t, uint256 shares) → uint64 epoch`
- Transfers `shares` of the tranche token from the user to the vault. MUST NOT be blocked by `paused`.
- Emits `WithdrawRequested(epoch, t, user, shares)`. Same Closing rule as deposits.

### 6.4 `cancelWithdraw(uint64 epoch, Tranche t)` — returns escrowed shares while unsettled.

### 6.5 `claim(uint64 epoch, Tranche t)`
For a settled epoch, settles the caller's entitlement (`A§8`):
- deposit → mints shares for the filled part and credits a refund for the unfilled StableLP part;
- withdrawal → pays `token0`/`token1` out of `withdrawalPayout` by burning 6909 and calling `take`.
Each (epoch, tranche, user, side) is claimable once. Emits `Claimed`.

---

## 7. Curator

### 7.1 Policy

```solidity
struct CuratorPolicy {
    uint24  minWidthTicks;         // ≥ params.minRangeWidthTicks
    uint24  maxWidthTicks;         // ≤ params.maxRangeWidthTicks
    uint24  keeperHalfWidthTicks;  // width the keeper uses when re-centring
    uint32  keeperDelaySeconds;    // continuous out-of-range time before keeper may act
    bool    requireInRange;        // new range must contain the oracle tick
}
```
- `setPolicy` (curator only) queues a policy that takes effect at the next period open.
- A default policy is set at construction so the vault is functional without a curator.

### 7.2 `rebalance(RebalanceParams calldata p)` — curator only

> **Reduced build (ADR-035 §5):** the shipped signature is `rebalance(int24 lower, int24 upper)`. The curator chooses the range
> only; the swap direction and amount are computed by the engine (deterministic, oracle-bounded, on the reference pool), and
> there is no `minAmountOut` or `deadline`. The struct below is the full-spec target.

```solidity
struct RebalanceParams {
    int24   newLower;
    int24   newUpper;
    bool    swapZeroForOne;
    uint256 swapAmountIn;     // 0 = no swap
    uint256 minAmountOut;     // curator's own bound; the vault also enforces the oracle bound
    uint256 deadline;
}
```
MUST revert unless:
1. state `Open`, `curatorActive`, `!paused`, `block.timestamp ≤ deadline`;
2. `block.timestamp ≥ lastRebalanceAt + rebalanceCooldown`;
3. ticks aligned to `tickSpacing`, `newLower < newUpper`, within `TickMath` bounds;
4. width within `[policy.minWidthTicks, policy.maxWidthTicks]`;
5. if `policy.requireInRange`: oracle tick ∈ `[newLower, newUpper)`;
6. oracle fresh (`maxOracleAge`) and `|spot − oracle| ≤ maxOracleDeviationBps` (`A§2.3`);
7. `swapAmountIn × valueOf(input token) ≤ maxSwapBps × V` (`A§7`);
8. realised swap output ≥ `max(minAmountOut, oracleMinOut)` where
   `oracleMinOut = oracleQuote(swapAmountIn) × (1 − maxSwapSlippageBps)` (round up).

Execution inside one unlock (`V4_INTEGRATION.md §6.2`):
1. remove all vault-position liquidity (fees included in the returned delta);
2. if `swapAmountIn > 0`, swap on `referencePoolKey` — **never on the curated pool**;
3. compute the max liquidity for the new range from available amounts (`LiquidityAmounts`), add it;
4. net residual deltas into `strategyIdle` via 6909 `mint`/`burn`;
5. `hook.setActiveRange(newLower, newUpper)`; `lastRebalanceAt = block.timestamp`.

Emits `Rebalanced(periodIndex, oldLower, oldUpper, newLower, newUpper, swapIn, swapOut, liquidity)`.

### 7.3 Why the reference pool
The vault is (almost) the only liquidity in the curated pool. After removing its position the pool is
empty apart from the dust benchmark, so a swap there would execute at a catastrophic price. Rebalance
swaps MUST route through `referencePoolKey` (a deep pool of the same pair, e.g. the canonical no-hook
v4 pool), set by the owner with timelock, and verified to have the same currencies. Until the timelocked change exists (M8)
the reference pool is the vault's constructor argument (ADR-033); the benchmark re-centre swap (§8.8) already uses it.

### 7.4 `keeperRebalance()` — permissionless
Eligible only when all hold: state `Open`, `!paused`; the hook reports the vault range out of range
continuously for ≥ `policy.keeperDelaySeconds`; the oracle is fresh and within deviation; cooldown elapsed.
Executes `rebalance` with: range centred on the oracle tick at `policy.keeperHalfWidthTicks`; no swap
(lossless re-centre — excess token remains in `strategyIdle`). Works even when `curatorActive == false`
(passive mode). Emits `KeeperRebalanced`.

### 7.5 Bond
*Where these live (ADR-034): `postBond`, `executeBondWithdrawal` and `claimCuratorFees` are on the vault (they move assets);
`requestBondWithdrawal`, `retire` and `replaceCurator` are on `HoldfastCurator` (`vault.curatorBook()`). Every asset movement
ends with the vault re-validating `S + J + E == A` and I-13.*
- `postBond(uint256 amount1)` — anyone may post (typically the curator); held as 6909 `bond1`. Allowed before `seed`.
- `requestBondWithdrawal(uint256 amount1)` — curator only; executable once `periodIndex ≥ requestPeriodIndex +
  bondUnlockPeriods`, and only if the remaining bond ≥ `⌈minBondBps × A⌉` (`A = S + J + E` at the last settlement), or the
  curator is retiring (`retire()` sets `curatorActive = false` immediately; the bond stays locked for
  `bondUnlockPeriods` more settlements to cover losses already incurred). One request at a time.
- `executeBondWithdrawal()` — callable by the address that requested; pays `min(pending, bond1)` and, unless retired, no more
  than `bond1 − ⌈minBondBps × A⌉`, then clears the request (ADR-033). Bond used for shortfalls during the delay is
  deducted first, because the payout reads the bond after every settlement's cover.
- The bond belongs to the curator seat, not to an address; a pending withdrawal keeps its recipient across a replacement
  (ADR-033).
- `curatorActive` is recomputed at `seed` and at every settlement: `bond1 ≥ ⌈minBondBps × A_live⌉` (bond after any cover) and
  not retired.

### 7.6 Curator fees
- Performance fee accrues to `E` (escrow, unvested) at settlement when `grade > 0` and `curatorLiable`
  (`curatorLiable` is `curatorActive` captured at period open together with the curator's address, `periodCurator`;
  `A§4.1`, ADR-010). The fee is capped at what remains of the pool after the vesting escrow and the bond cover (ADR-033).
- Escrow from period `N` is clawable during period `N+1`'s settlement, by a loss of the curator who earned it only;
  whatever remains vests and is paid in kind into `curatorPayable0/1`, credited to the account that earned it (`A§6`).
- `claimCuratorFees()` transfers the caller's own vested balance to the caller. It has no recipient parameter, and any
  account with a balance may call it, so a replaced curator can still collect (ADR-033).

### 7.7 Curator replacement
- Owner may set a new curator only when `curatorActive == false` (retired, or bond below minimum).
- A bond withdrawal the old curator already requested remains subject to `bondUnlockPeriods` and keeps its recipient; the
  rest of the bond stays for the successor. The new curator is not active until the next settlement finds the bond
  sufficient (ADR-033).
- The running period's liability, and any fee it earns, stay with the curator who was active when it opened.

---

## 8. Settlement — `settlePeriod()`

Permissionless. MUST revert if `block.timestamp < periodEnd`. Executes the following **in order**, in a
single transaction, inside a single unlock.

### 8.1 Freeze (if not already frozen)
Same routine as `onBoundary()` (`§5.1`), executed by the vault itself.

### 8.2 Price selection
1. If `frozenPrice != 0` → `P = frozenPrice`.
2. Else read the oracle; if fresh → `P = oracle`.
3. Else if `block.timestamp − frozenAt ≤ maxOracleOutage` → revert `OracleUnavailable()` (try again later).
4. Else → **degraded settlement** (`§8.7`).

**Spot guard.** Any step that *adds* liquidity (benchmark re-centre §8.8, redeploy §8.9) requires
`deviationBps(spot, P) ≤ maxOracleDeviationBps`; otherwise `settlePeriod()` reverts with
`SpotDeviationTooHigh` (manipulation cannot be held across blocks cheaply, so a keeper retries next block).
If the deviation persists beyond `maxOracleOutage` since `frozenAt`, settlement takes the degraded path,
which adds no liquidity. Removing liquidity pro-rata (outflows) is price-independent in liquidity terms and
needs no spot guard.

### 8.3 Grade and skill result (`A§4`, `A§5`)
- `V1`, `B1` from frozen quantities at `P`.
- `grade = V1 − V0 × B1 / B0` (signed; `B0 == 0` → grade 0).
- Liability is fixed at period open: `curatorLiable = curatorActive` when the period opened (`A§4.1`).
  Retiring mid-period does not escape the current period's grade.
- If `grade > 0` and `curatorLiable`: `fee = grade × performanceFeeBps` (round down) → new escrow `E_new`.
- If `grade < 0` and `curatorLiable`: `loss = −grade`; cover from previous escrow `E_prev` first, then
  from `bond1` (converted to quote 1:1 since bond is token1); bond tokens move `bond1 → strategyIdle1`.
- If `!curatorLiable` (passive mode: keeper-run default policy), no fee and no cover.

### 8.4 Waterfall (`A§6`)
- Remaining previous escrow vests: `E_vest = E_prev − coverFromEscrow`.
- Depositor pool `D1 = A1 + bondIn − E_new − E_vest`, where `A1 = V1 + B1`.
- Depositor PnL `G = D1 − (S0 + J0)`.
- Allocate per `A§6.2`: StableLP target from gains first, ActiveLP residual; losses to ActiveLP first.

After the unlock the vault values its live positions and idle buckets at `P` (`A_live`) and asks the engine to
reconcile (`A§9.2`). It MUST revert `SettlementIdentityViolated()` unless the returned `S + J + E == A_live`, before
writing any ledger, record or period state (ADR-031a).

### 8.5 Outflows (`A§8.3`)
Total outflow value `O = withdrawValue(S) + withdrawValue(J) + E_vest`. Fraction `f = O / (A1 + coverBond)`
(round down; `A§8.3`).
Remove `f` of vault-position liquidity, `f` of benchmark liquidity, `f` of each idle bucket; credit to
`withdrawalPayout` (pro-rata between withdrawers by value) and `curatorPayable`. Burn escrowed shares.
Update `S`, `J`.

### 8.6 Inflows (`A§8.2`)
- Value pending deposits at `P`. Mint shares with the virtual-offset formula (`A§8.1`) at post-waterfall,
  post-outflow `claim`/`supply` (ADR-022). A wiped tranche (`claim == 0`, `supply > 0`) accepts deposits like any
  other, so ActiveLP can be recapitalised. Settlement MUST NOT revert for `claim == 0` or `supply == 0`.
- Enforce `J / (S + J) ≥ minJuniorBps` after inflows: ActiveLP deposits fill first, then StableLP deposits
  up to the cap; unfilled StableLP value is refunded (`fillRatio` stored per epoch).
- Move filled deposit tokens: `benchmarkBps` share to `benchmarkIdle`, the rest to `strategyIdle`.

### 8.7 Degraded settlement (oracle-free)
Used only when the oracle has been unavailable for longer than `maxOracleOutage`. Guarantees rule 3
(withdrawals are never blocked).
- No grading, no performance fee, no bond movement, no waterfall PnL allocation.
- Deposits for the epoch are **not** processed. They roll to the next epoch through `rolledTo[epoch]`, an alias
  that claims and cancels follow; per-user records are never rewritten (ADR-021).
- Withdrawals are paid **in kind**: tranche claim fractions use the last settled ledger
  (`f = Σ shares × ppsLast / (S0 + J0 + E0)`), applied to liquidity and idle buckets.
- Escrow neither vests nor is clawed (carried).
- The benchmark is **not** re-centred (no oracle); `V0`/`B0` are recomputed at the next healthy settlement.
- Emits `DegradedSettlement(periodIndex)`.

### 8.8 Benchmark re-centre (`A§3.3`, ADR-032)
- Remove all benchmark liquidity (collect fees) into `benchmarkIdle`.
- New range: centre = `RangeLib.alignDown(TickMath.getTickAtSqrtPrice(P), tickSpacing)`,
  `[centre − benchmarkHalfWidthTicks, centre + benchmarkHalfWidthTicks]`.
- **Balance the inventory (deterministic swap).** A range containing `P` needs both tokens, but after a one-directional
  move the benchmark's inventory is single-sided. `HoldfastSettlement.planBenchmarkSwap` computes, from `P`, the new
  range and `benchmarkIdle` alone, the direction and amount that bring `benchmarkIdle` to the ratio the range needs at `P`
  (`A§3.3`). If the plan is non-zero the vault swaps that amount on the **reference pool** (never the curated pool;
  §7.3) inside the same unlock, with `sqrtPriceLimitX96` derived from `P` and `maxSwapSlippageBps` so that
  `amountOut ≥ oracleMinOut` holds by construction (`A§7`). No curator, keeper or caller input is involved.
- The swap is skipped, not reverted, if: no reference pool is configured; the reference pool's spot is more than
  `maxOracleDeviationBps` from `P`; its spot is already beyond the price limit; or the plan is zero. Settlement MUST NOT
  fail because of the reference pool (rule 3). A skip emits `BenchmarkSwapSkipped(periodIndex, reason)`; a swap emits
  `BenchmarkSwapped`.
- Add max liquidity for `benchmarkIdle` amounts at the curated pool's spot; leftover stays in `benchmarkIdle`.
- **Backstop (ADR-032a).** If that adds no liquidity (the swap was skipped or failed and the inventory is still single-sided),
  the vault emits `BenchmarkRedeployFailed(periodIndex)` and the period that opens is not fee-eligible: a positive grade
  accrues no fee; a loss is still covered in full. The next settlement that redeploys the benchmark clears the condition.
- Rebalance the benchmark's size towards `benchmarkBps × A` only via inflows/outflows and this inventory swap. The
  strategy redeploy (§8.9) remains swap-free.

### 8.9 Redeploy and open next period
- Add max liquidity from `strategyIdle` into the current vault range (no swap), if the range is valid.
- Recompute `V0`, `B0` at `P` from live state (post all movements).
- Recompute `curatorActive`; apply queued parameters/policy whose time has come.
- `periodIndex += 1`, `periodStart = block.timestamp`, `periodEnd = periodStart + periodLength`.
- `hook.setPeriod(periodIndex, periodEnd)`; `hook.setActiveRange(...)`.
- Emits `PeriodSettled(periodIndex, P, V0, V1, B0, B1, grade, fee, coverEscrow, coverBond, S, J, E)`.

### 8.10 Gap fees
Fees accrued between `frozenAt` and settlement (including the fees of the swap that triggered the
freeze) belong to depositors (they are in `A`) but are counted in **neither** period's grade, because
`V0`/`B0` for the next period are measured after them. This is bounded by the settlement delay and is an
accepted approximation (ADR-007). Curator rebalances are blocked during `Closing`, so the curator cannot
act in the gap.

---

## 9. Views (non-exhaustive, all MUST exist)

`currentPeriod()` → `(periodIndex, periodStart, periodEnd)`, `state()`, `previewValuation()` → `(V, B, A, P)` at the
current oracle price, `keeperEligible()`,
`ledger()` → `(S, J, E, V0, B0)`, `sharePrice(Tranche)`, `pendingOf(user, epoch, tranche)`,
`claimableOf(user, epoch, tranche)`, `bondInfo()`, `curatorInfo()`, `policy()`, `params()`,
`periodRecord(uint64)` (historical grade record), `rangeStats()` (from hook: time in range).

### 9.1 Period records
Every settlement appends an immutable `PeriodRecord` (price, V0, V1, B0, B1, grade, fee, escrow cover,
bond cover, S, J, E, inRangeSeconds, rebalanceCount, plus `periodIndex`, `periodStart`, `settledAt`,
`curatorLiable`, `degraded`; ADR-016). This is the curator's on-chain track record and the dashboard's data source.

---

## 10. Events and errors

Every state change emits an event. The canonical list lives in `IHoldfastVault.sol` / `IHoldfastHook.sol`
and MUST include at least: `VaultBound`, `PoolInitialized`, `DepositRequested`, `DepositCancelled`,
`WithdrawRequested`, `WithdrawCancelled`, `Claimed`, `PeriodFrozen`, `BoundaryCallbackFailed`,
`PeriodSettled`, `DegradedSettlement`, `Rebalanced`, `KeeperRebalanced`, `PolicyQueued`, `PolicyApplied`,
`BondPosted`, `BondWithdrawalRequested`, `BondWithdrawn`, `BondSlashed`, `CuratorFeeAccrued`,
`CuratorFeeClawedBack`, `CuratorFeeVested`, `CuratorFeesClaimed`, `CuratorStatusChanged`, `CuratorReplaced`,
`ParamChangeQueued`, `ParamChangeApplied`, `Paused`, `Unpaused`. Also required by other documents and present in
the interfaces: `RoundingShortfall` (`A§9.2`), `Seeded`, `CuratorRetired`, `OracleQueued`, `OracleApplied`,
`ReferencePoolQueued`, `ReferencePoolApplied`, `GuardianSet`, `UnaccountedSwept` (vault); `PoolRegistered`,
`PeriodSet`, `ActiveRangeSet` (hook).

Errors are custom, named for the violated condition (`RebalanceCooldownActive(uint256 readyAt)`,
`OracleDeviationTooHigh(uint256 deviationBps)`, ...). No revert strings. The canonical error list is the set of
errors declared in `IHoldfastVault`, `IHoldfastHook`, and `ITrancheToken`; each MUST-revert clause in this
document maps to one of them (ADR-016).
