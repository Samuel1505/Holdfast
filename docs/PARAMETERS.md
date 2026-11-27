# PARAMETERS.md — Every parameter, bound, and privileged power

> Status: **Normative.** If a privileged function or tunable is not in this file, it MUST NOT exist in code.
> Defaults below are the *demo/testnet* defaults unless marked; production values are set per deployment
> in `script/config/<chain>.json` and recorded in `DEPLOYMENT.md`.

---

## 1. Immutable (set at construction, never changeable)

| Name | Type | Default (demo) | Constraint | Why immutable |
|---|---|---|---|---|
| `poolManager` | address | from config | non-zero | trust root |
| `hook` | address | mined | flags match `SPEC.md §3.1` | 1:1 binding |
| `token0`, `token1` | address | from config | ERC-20, `token0 < token1`, not fee-on-transfer/rebasing | pool identity |
| `fee` | uint24 | 3000 (0.30%) | static (not dynamic flag) | pool identity |
| `tickSpacing` | int24 | 60 | v4 bounds | pool identity |
| `benchmarkHalfWidthTicks` | uint24 | 120 (~±1.2%) | multiple of `tickSpacing`, > 0 | benchmark definition must never change |
| `VAULT_SALT` | bytes32 | `1` | — | position identity |
| `BENCHMARK_SALT` | bytes32 | `2` | — | position identity |
| `settlement` | address | deployed first | non-zero contract; stateless engine; no setter (ADR-031a) | the audited computation the vault trusts for numbers, never for custody |
| `BOUNDARY_GAS_LIMIT` (hook) | uint256 | 450,000 | constant, 2× the measured worst-case `onBoundary` gas of about 220k (M3, ADR-030; supersedes ADR-027's 150k target and steady-state sizing) | swap-path grief bound |
| `REFERENCE_SWAP_GAS_CAP` (vault) | uint256 | 1,000,000 | constant, gas forwarded to the benchmark inventory swap on the reference pool inside the settle unlock (ADR-033); failure → `BenchmarkSwapSkipped(SwapFailed)` | a hostile reference-pool hook cannot block settlement (rule 3) |
| `ORACLE_GAS_CAP` (vault) | uint256 | 30,000 | constant, gas forwarded to the oracle read inside `onBoundary` (ADR-027) | failure → `frozenPrice = 0` |
| `BOUNDARY_GAS_RESERVE` (hook) | uint256 | 100,000 | constant, 2× headroom over the measured `afterSwap` gas of about 36k (M3, ADR-030; supersedes ADR-023's 50,000) | gas kept for the rest of the swap after the boundary call (ADR-023) |
| `minRequestQuote` | uint256 | 1 × 10^dec1 (1 quote token) | constructor arg | bounds rounding-farming (T-15) |
| `minBenchmarkLiquidity` | uint128 | set from token decimals | constructor arg | keeps benchmark fee accrual above rounding noise |
| `referencePool` | `(hooks, fee, tickSpacing)` | the deployed no-hook pool, fee 500, spacing 10 | constructor arg until M8's timelocked change; its currencies are the curated pool's | where the benchmark inventory swap and (M7) rebalance swaps trade; none = the swap is skipped |

---

## 2. Owner-tunable (bounded, queued, effective next period)

Every change is `queueParam(id, value)` → applies at the first settlement after `paramDelay` has elapsed.
Values outside bounds MUST revert at queue time. The same bounds (`ParamBounds`) are enforced on the initial
parameters and the default policy at vault construction (ADR-028).

| Name | Unit | Default | Min | Max | Notes |
|---|---|---|---|---|---|
| `periodLength` | seconds | 3600 (demo) / 86400 (prod) | 600 | 30 days | applies to the next period opened |
| `performanceFeeBps` | bps | 2000 | 0 | 3000 | on excess only |
| `seniorTargetBps` | bps / year | 500 | 0 | 2000 | StableLP coupon, from gains only |
| `minJuniorBps` | bps | 2000 | 1000 | 5000 | ActiveLP share of depositor claims required for StableLP deposits |
| `benchmarkBps` | bps | 10 | 1 | 100 | benchmark share of inflows/outflows (target size of benchmark) |
| `minBondBps` | bps of `A` | 200 | 50 | 2000 | below → `curatorActive = false` |
| `bondUnlockPeriods` | settlements | 2 | 1 | 10 | bond withdrawal delay |
| `bondCoverCapBps` | bps of bond | 10000 | 1000 | 10000 | per-period cap on bond draw (10000 = uncapped) |
| `maxOracleAge` | seconds | 3600 | 60 | 86400 | staleness threshold |
| `maxOracleOutage` | seconds | 86400 | 3600 | 3 days | after this, degraded settlement allowed (ADR-024) |
| `maxOracleDeviationBps` | bps | 50 | 5 | 500 | spot vs oracle at rebalance |
| `maxSwapBps` | bps of `V` | 5000 | 0 | 10000 | rebalance swap size cap |
| `maxSwapSlippageBps` | bps | 30 | 1 | 300 | vs oracle quote |
| `rebalanceCooldown` | seconds | 900 | 0 | 1 day | between curator rebalances |
| `minRangeWidthTicks` | ticks | 2 × tickSpacing | tickSpacing | — | global floor for curator policy |
| `maxRangeWidthTicks` | ticks | 4000 | — | `TickMath` span | global ceiling for curator policy |
| `maxTvlQuote` | quote units | 1,000,000 × 10^dec1 | 0 | 2^255 | deposit cap |
| `paramDelay` | seconds | 0 (demo) / 2 days (prod) | 0 | 14 days | can only be **increased** without delay |

---

## 3. Owner actions with timelock

| Action | Delay | Constraint |
|---|---|---|
| `queueOracle(newOracle)` → `applyOracle()` | `max(paramDelay, 2 × periodLength)` | new oracle must return a fresh price within deviation of the old one at apply time |
| `queueReferencePool(key)` → `applyReferencePool()` | `paramDelay` | same currencies; hooks may be any but MUST NOT be `HoldfastHook`. Built in M8. Until then the reference pool is the constructor argument `VaultConfig.referencePool` (validated at construction: static fee below 100%, a hook other than ours; none if `tickSpacing == 0`), used by the benchmark re-centre swap (ADR-032, ADR-033) and later by rebalances (M7) |
| `initialize(sqrtPriceX96)` | none | once; initializes the curated pool |
| `seed(amount0, amount1)` | none | once, after `initialize` and the bond, before any user deposit; mints ActiveLP to the owner and opens period 0 (`SPEC.md §5.2`, `DEPLOYMENT.md §5`) |
| `setGuardian(addr)` | none | — |
| `sweepUnaccounted(currency)` | none | credits only 6909 balance **above** the sum of ledger buckets (I-01) to `strategyIdle` (benefits ActiveLP as residual); can never touch accounted buckets |
| `replaceCurator(addr)` | none | only when `curatorActive == false` |
| `transferOwnership` / `acceptOwnership` | two-step | Ownable2Step |

---

## 4. Guardian actions

| Action | Effect | Cannot |
|---|---|---|
| `pause()` | blocks `requestDeposit`, `rebalance`, `keeperRebalance` | block withdrawals, claims, cancellations, settlement, bond posting |
| `unpause()` | lifts the pause | — |

---

## 5. Curator actions

| Action | Constraint |
|---|---|
| `rebalance(params)` | `SPEC.md §7.2` |
| `setPolicy(policy)` | within global width bounds; applies next period |
| `postBond(amount)` | token1 only |
| `requestBondWithdrawal(amount)` / `executeBondWithdrawal()` | `SPEC.md §7.5` |
| `retire()` | immediate inactive for future periods; current period liability kept |
| `claimCuratorFees()` | the caller's own vested balance only; no recipient parameter (ADR-033) |

---

## 6. Permissionless actions

`settlePeriod()`, `keeperRebalance()`, `postBond()`, all depositor functions, all views.

---

## 7. Production guidance (not enforced)

| Param | Guidance |
|---|---|
| `periodLength` | 1 day: long enough for the grade to be signal, short enough for escrow to bite |
| `benchmarkHalfWidthTicks` | match the strategy's declared "default" width (e.g. ±1% for ETH/USDC 0.05%) |
| `minBondBps` | ≥ 2% — the replay showed a 2% bond plus the forfeited fee returned 85% of losing-case shortfall |
| `maxOracleDeviationBps` | ≥ 2× typical CEX/DEX basis for the pair, else rebalances fail in volatility |
