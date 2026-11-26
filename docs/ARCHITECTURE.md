# ARCHITECTURE.md — System architecture

> Status: **Normative.** Precedence: below `SPEC.md` and `ACCOUNTING.md`, above everything else.

---

## 1. Design principles

1. **Thin hook, thick vault.** Hook callbacks are on every swap's hot path. They do O(1) work and
   never revert because of vault or oracle state. All accounting lives in `HoldfastVault` and pure
   libraries.
2. **One custody location.** Every asset Holdfast controls is either (a) liquidity in one of the two
   positions or (b) an ERC-6909 claim owned by the vault inside the PoolManager. The vault holds no
   ERC-20 balances between transactions (except transiently during deposit/claim flows).
3. **One vault = one pool = one curator.** No shared state across pools. Scaling is horizontal
   (deploy more instances).
4. **Ledger of claims.** Depositors, the curator's escrow, and pending flows are *claims* on a common
   pool of assets, tracked in quote-token value units and reconciled at each settlement.
5. **Epoch-based async flows.** Deposits and withdrawals are requested at any time and executed at the
   next settlement at a single price. O(1) settlement regardless of user count.
6. **Pure math in libraries.** Every formula in `ACCOUNTING.md` is a pure/internal library function with
   its own unit and fuzz tests.

---

## 2. Contracts

| Contract | Kind | Responsibility | Upgradeable |
|---|---|---|---|
| `HoldfastHook` | v4 hook (`BaseHook` from OZ uniswap-hooks) | Permissions; liquidity & donate gating; period boundary detection; snapshot trigger; vault range mirror; time-in-range tracking | No |
| `HoldfastVault` | `IUnlockCallback`, `Ownable2Step` | Owns both positions; ERC-6909 custody; tranche ledger; epochs; settlement; curator rebalances; keeper policy; bond; escrow; parameters | No |
| `HoldfastSettlement` | stateless, pure | Computation only: grade, fee, skill cover, outflow fraction, benchmark swap plan, reconciliation, period record. Holds no assets, claims or state; no privileged caller; its address is a vault immutable (ADR-031, ADR-031a) | No |
| `HoldfastLens` | stateless view | Decodes the vault's struct views (`params`, `policy`, `buckets`, `frozenQuantities`, `periodRecord`, `bondInfo`, `curatorInfo`) from raw slots read with the vault's `extsload` (ADR-031a) | No |
| `TrancheToken` ×2 | ERC-20 | Share tokens `hfSTABLE` and `hfACTIVE`; deployed by the vault's constructor; mint/burn restricted to the vault (immutable minter) | No |
| `ChainlinkOracleAdapter` | `IPriceOracle` | Chainlink feed → `(sqrtPriceX96, updatedAt)` in raw token units; validity; L2 sequencer check. The vault applies `maxOracleAge` (ADR-018) | No |
| `MockPriceOracle` | `IPriceOracle` | Testnet/demo price source, owner-settable | No (demo only) |

Libraries (internal, linked at compile time): `PriceMath`, `PositionValuation`, `RangeLib`, `Grading`,
`Waterfall`, `EpochMath`, `BpsMath`.

### 2.1 Why the hook and the vault are separate contracts

- **Contract size.** Settlement, tranches, epochs, bond, and rebalancing exceed the 24,576-byte limit
  if combined with hook boilerplate.
- **Attack surface.** The hook's external functions are only PoolManager callbacks, two vault-only setters
  (`setActiveRange`, `setPeriod`), and the one-time `bindVault`. Easy to audit (ADR-017).
- **Gating works naturally.** Because the *vault* (not the hook) calls `modifyLiquidity`, v4 *does*
  invoke `beforeAddLiquidity` with `sender == vault`, and the hook can gate on it. (If the hook owned
  positions, v4's `noSelfCall` would skip the callback for its own adds.)
- **Pitch accuracy.** "The hook makes the pool curated and measures it; the vault it trusts holds the
  liquidity." Both are bound 1:1, immutably.

### 2.2 Binding

- Hook is deployed first (CREATE2, mined salt). Its constructor takes `poolManager` and an
  `initializer` address.
- Vault is deployed with `hook` address in its constructor and builds the `PoolKey`.
- `hook.bindVault(vault)` — callable once, only by `initializer`. Afterwards `initializer` has no power.
- Vault initializes the pool via `poolManager.initialize(key, sqrtPriceX96)`; period 0 opens later, at `seed` (ADR-019). Hook `beforeInitialize`
  checks: `sender == vault`, `key.hooks == this`, not already initialized, currencies are ERC-20,
  fee is static (not dynamic flag).

---

## 3. Custody model

```
Assets controlled by Holdfast
├── Liquidity
│   ├── Vault position      (owner=Vault, salt=VAULT_SALT,     range=[vaultLower, vaultUpper])
│   └── Benchmark position  (owner=Vault, salt=BENCHMARK_SALT, range=[benchLower, benchUpper])
└── ERC-6909 claims owned by Vault in PoolManager, partitioned by the vault's internal ledger:
    ├── strategyIdle0/1         part of vault strategy value V
    ├── benchmarkIdle0/1        part of benchmark value B
    ├── pendingDeposit0/1[t]    per tranche, current open epoch
    ├── withdrawalPayout0/1     aggregate claimable by withdrawers of settled epochs
    ├── curatorPayable0/1       vested escrow paid out in kind, claimable by curator
    ├── refund0/1               unfilled StableLP deposits, claimable
    └── bond1                   curator bond (quote token only)
```

**Accounting identity (enforced by invariant tests), per currency `c`:**

```
poolManager.balanceOf(vault, c.toId())
  == strategyIdle_c + benchmarkIdle_c + Σ_t pendingDeposit_c[t] + withdrawalPayout_c
     + curatorPayable_c + refund_c + (c == token1 ? bond1 : 0)
```

**Value identity (enforced at every settlement):**

```
A  := value(vault position) + strategyIdle + value(benchmark position) + benchmarkIdle   (quote units)
S + J + E == A        where S = StableLP claim, J = ActiveLP claim, E = curator escrow (unvested)
```

---

## 4. State machine

```
            ┌───────────────┐   seed()           ┌──────────┐
            │ Uninitialized │ ─────────────────► │   Open   │ ◄─────────────────────────────┐
            └───────────────┘                    └────┬─────┘                               │
                                                      │ block.timestamp ≥ periodEnd AND      │
                                                      │ (first swap → hook.beforeSwap        │
                                                      │  OR settlePeriod() called)           │
                                                      ▼                                      │
                                                 ┌──────────┐   settlePeriod()               │
                                                 │ Closing  │ ───────────────────────────────┘
                                                 └──────────┘   (grade, escrow/bond, waterfall,
                                                                 withdrawals, deposits, benchmark
                                                                 re-centre, redeploy, open N+1)
```

Orthogonal flags on the vault:

| Flag | Set when | Effect |
|---|---|---|
| `curatorActive` | bond ≥ `minBondBps × A` and curator not removed | Curator may rebalance; performance fee accrues |
| `paused` (guardian) | emergency | Blocks new deposits and curator rebalances. **Never** blocks withdrawals, claims, or settlement. |
| `degraded` (per settlement) | oracle unavailable at settlement for > `maxOracleOutage` | Settlement runs the oracle-free path (`SPEC.md §8.7`) |

---

## 5. Call flows

### 5.1 Deposit request (any time)

```
User ──approve(token0/1)──► ERC20
User ──requestDeposit(tranche, a0, a1)──► Vault
  Vault ──unlock(DEPOSIT)──► PoolManager ──unlockCallback──► Vault
     sync(c); transferFrom(user → PoolManager); settle(); mint(vault, c.id, a)   for each currency
  Vault: pendingDeposit_c[tranche] += a; userDeposit[epoch][tranche][user] += (a0, a1)
  emit DepositRequested
```

### 5.2 Withdrawal request (any time)

```
User ──requestWithdraw(tranche, shares)──► Vault
  TrancheToken.transferFrom(user → vault)   (shares escrowed, not burned until settlement)
  userWithdraw[epoch][tranche][user] += shares; epochRedeemShares[epoch][tranche] += shares
  emit WithdrawRequested
```

### 5.3 Swap (trader, via any router)

```
Router ──swap(key)──► PoolManager
  PoolManager ──beforeSwap──► Hook
     if (periodEnd != 0 && !boundaryFired && block.timestamp ≥ periodEnd):
         boundaryFired = true            ← cleared by hook.setPeriod at the next settlement
         try vault.onBoundary() {} catch { emit BoundaryCallbackFailed }   ← never reverts the swap
     return (selector, ZERO_DELTA, 0)
  ... swap executes, fees accrue to in-range positions (vault + benchmark) ...
  PoolManager ──afterSwap──► Hook
     update inRange flag / outOfRangeSince / cumulativeInRangeSeconds for vault range
     return (selector, 0)
```

### 5.4 Curator rebalance

```
Curator ──rebalance(params)──► Vault
  checks: state == Open, curatorActive, !paused, cooldown, range bounds, oracle fresh,
          |spot − oracle| ≤ maxOracleDeviationBps
  Vault ──unlock(REBALANCE)──► PoolManager ──unlockCallback──► Vault
     modifyLiquidity(vault salt, −L_old)                    → credit tokens + fees
     [optional] swap on REFERENCE pool (not the curated pool), amountIn ≤ maxSwapBps × V,
                minOut from oracle with maxSwapSlippageBps
     modifyLiquidity(vault salt, +L_new at new range)       → debit tokens
     residual deltas → mint/burn 6909 against strategyIdle
  Vault ──setActiveRange(newLower, newUpper)──► Hook
  emit Rebalanced
```

### 5.5 Settlement

```
Anyone ──settlePeriod()──► Vault
  if not frozen: freeze quantities now (same routine as onBoundary)
  price ← oracle (fresh) | snapshot price | degraded path
  Vault ──unlock(SETTLE)──► PoolManager ──unlockCallback──► Vault
     1. collect fees on both positions (poke, guarded for empty)
     2. grade, escrow/bond movements                         (ledger only + bond1 → strategyIdle1)
     3. waterfall → new S, J                                 (ledger only)
     4. withdrawals + vested curator escrow: remove fraction f of both positions + idle → payout buckets
     5. deposits: value pending at price, mint shares at post-waterfall pps, enforce min junior ratio
     6. benchmark: remove all, re-centre on oracle tick at immutable width, balance the inventory with an
        oracle-bounded swap on the reference pool (skipped, never reverted, on any guard; ADR-032), add max
        liquidity, rest idle
     7. redeploy strategyIdle into the current vault range (no swap)
     8. record period N+1 start values (V0, B0) at settlement price
  Vault ──setPeriod(periodEnd') / setActiveRange──► Hook
  Vault re-checks S + J + E == A_live from its own valuation, else reverts SettlementIdentityViolated (ADR-031a)
  emit PeriodSettled(...)
```

---

## 6. Roles

| Role | Who | Powers | Cannot |
|---|---|---|---|
| `owner` (Ownable2Step) | Protocol multisig | Queue bounded parameter changes (effective next period); queue oracle change (timelocked); set guardian; replace curator only when curator inactive | Move assets; change benchmark width; change period length mid-period; block withdrawals |
| `guardian` | Security multisig / EOA in demo | `pause()` / `unpause()` deposits & curator rebalances | Block withdrawals, settlement, or claims |
| `curator` | Strategy manager | `rebalance`, `setPolicy` (next period), `postBond`, `requestBondWithdrawal`, `claimCuratorFees` | Withdraw depositor assets; choose benchmark; rebalance in `Closing`; act when inactive |
| keeper | Anyone | `settlePeriod`, `keeperRebalance` (policy only, when eligible) | Choose ranges; anything else |
| depositor | Anyone | request/cancel deposit & withdraw, claim | — |

Full privileged-function table with bounds and delays: `PARAMETERS.md`.

---

## 7. External dependencies & trust

| Dependency | Trust | Failure handling |
|---|---|---|
| Uniswap v4 PoolManager | Full (canonical deployment) | — |
| Price oracle (Chainlink on mainnet, mock on testnet) | Bounded: used for valuation and safety bounds | Staleness/deviation checks; swaps never revert; degraded settlement path |
| Reference pool (for rebalance swaps) | Minimal: output checked against oracle `minOut` | Rebalance reverts if bound violated |
| ERC-20 tokens | Standard, non-rebasing, no fee-on-transfer | `beforeInitialize` cannot detect these; deployment config must whitelist — documented in `SECURITY.md` |

---

## 8. Upgrade & migration stance

No proxies. A new version is a new hook + vault + pool. Migration = depositors withdraw at a
settlement and deposit into the new instance. This keeps the trust model simple and the benchmark
uncontaminated.

---

## 9. Off-chain components

| Component | Purpose | Required for MVP |
|---|---|---|
| Keeper script (`script/Keeper.s.sol` or `app/keeper`) | Calls `settlePeriod` after boundary; `keeperRebalance` when eligible | Yes (demo) |
| `analysis/` replay | Reproduces evidence table | Yes (pitch) |
| `app/` dashboard | Visualises periods, grade, flows, ranges | Yes (pitch), built last |
