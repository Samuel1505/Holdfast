# PRODUCT.md — Why Holdfast exists

> Status: **Normative for intent.** Engineering decisions that conflict with this document need an ADR.

---

## 1. One-liner

**Holdfast — a curated liquidity management protocol for Uniswap v4.**
Curators are paid only for beating the position they were handed. Their bond covers skill losses.
Depositors choose how much market risk they carry: **Senior Tranche — StableLP** or
**Junior Tranche — ActiveLP**.

Hackathon track: **Curated Liquidity — Active Management & Curation**. Holdfast covers all four
suggested directions at once:

| Track idea | How Holdfast covers it |
|---|---|
| Vault & token-gated hooks | The hook gates the pool so only the Holdfast vault can provide liquidity; LPs opt in by depositing into a tranche |
| Curated LP network hooks | Depositors follow a professional curator who directs liquidity on their behalf |
| Auto-rebalancing hooks | `afterSwap` tracks range exits; keepers execute the curator's pre-committed, oracle-bounded policy |
| Performance & strategy hooks | Performance fees on **excess over an in-pool benchmark**, with escrow, clawback, and bond |

---

## 2. The problem

### 2.1 Concentrated liquidity requires management

In Uniswap v3/v4 an LP chooses a price range. When the price leaves it, the position stops earning
fees and becomes entirely one asset. Staying productive requires monitoring, judgement, gas, and
timing. Most LPs delegate this to a manager (an ALM vault).

### 2.2 Managers are paid for activity, not results

- The going rate for a managed vault is **10–20% of fees earned**, owed whether or not the manager's
  moves helped. ([cryptotakeprofit](https://www.cryptotakeprofit.com/concentrated-liquidity-uniswap-v3-guide-2026/))
- Rebalancing as soon as a position leaves its range has been described for years as locking in
  impermanent loss — yet range-based strategies that rebalance as the market moves dominate the
  managers Gauntlet reviewed.
  ([CrocSwap](https://crocswap.medium.com/benchmarking-the-performance-of-automated-liquidity-vault-strategies-81a6facf617b),
  [Gauntlet](https://www.gauntlet.xyz/resources/uniswap-alm-analysis))
- **Replay evidence** (`docs/REPLAY.md`): one week of real Unichain ETH/USDC swaps. A ±1% position
  re-centred on every exit earned **$13.08 in fees per $100** and left the depositor at **−$3.19**
  after a 15% manager fee. The same position left untouched ended at **+$3.05**.
- A fee on gross fees cannot tell those two outcomes apart. It pays the most to the rule that did
  the worst.

### 2.3 Everyone carries the same risk

In today's vaults every depositor bears the full result — whether the loss came from the manager's
bad decisions or from the market. There is no way to choose "I accept market risk but not manager
risk", or "protect me first, I'll accept a capped return".

---

## 3. The solution

### 3.1 The benchmark lives in the pool

Holdfast keeps a dust-sized **benchmark position** in the same pool as the vault's real position.
It is owned by the same vault, distinguished only by the v4 position `salt`. It earns real fees from
the same real swaps. Its range is set by rule at the start of each period (centred on the oracle
price at a declared width), so the curator cannot choose an easy benchmark.

> The benchmark answers, on-chain and from real fills: *"what would doing nothing have earned?"*

### 3.2 Curators are graded every period

```
grade = vaultValueEnd − vaultValueStart × (benchmarkValueEnd / benchmarkValueStart)
```

- Positive grade → performance fee on the excess, escrowed for one period, then released.
- Negative grade → shortfall repaid from unvested escrow, then from the curator's bond.

### 3.3 Tranches split market risk

- **Senior Tranche — StableLP:** receives a target return first (paid from period gains only) and
  absorbs losses last.
- **Junior Tranche — ActiveLP:** absorbs market losses first and receives all gains above StableLP's
  target.
- StableLP deposits are capped by a **minimum ActiveLP ratio** so first-loss cover always exists.

### 3.4 Who pays for which loss

| Loss | Paid by |
|---|---|
| Curator lost to the benchmark (skill) | Curator escrow → curator bond |
| Market fell (depositor PnL < 0) | ActiveLP → StableLP |

---

## 4. Users and what they get

| User | Today | With Holdfast |
|---|---|---|
| **Passive LP / depositor** | Pays 10–20% of gross fees regardless of outcome | Pays only on excess over the benchmark; compensated from the bond when the curator loses |
| **Risk-averse depositor** | Same exposure as everyone | StableLP: protected from bad curators (bond) and bad markets (ActiveLP first-loss) |
| **Risk-seeking depositor** | Same exposure as everyone | ActiveLP: leveraged upside, curator skill risk removed |
| **Token team / protocol** buying liquidity management for its own token | Pays a manager on activity | Pays only for verified outperformance, backed by a bond |
| **Skilled curator** | Indistinguishable from price-chasers on fee dashboards | Earns with a period-by-period record produced by the pool that nobody can fabricate |
| **Price-chasing curator** | Paid the most | Paid nothing; bond slashed for losing periods |
| **Traders** | — | Indirect: less pointless churn; with `requireInRange`, curated liquidity stays at the active price. We do **not** claim guaranteed better execution. |

**The realistic first buyer** is a token team or protocol that already pays for liquidity
management. Holdfast gives them a contract that pays only for outperformance.

---

## 5. Impact at scale (honest version)

- **Depth:** changes the payment contract of an entire category (ALM vaults) from "% of gross fees" to
  "% of excess over an in-pool benchmark, bonded".
- **Breadth:** every managed concentrated-liquidity pool on v4, plus protocol-owned liquidity.
- **Ecosystem:** a standard baseline. Any manager running on Holdfast is comparable against the same
  kind of untouched position — something TVL and APY dashboards cannot provide.
- **Limits we state openly:**
  - Curators will not volunteer for lower pay; adoption needs depositor or protocol pull.
  - Bond size must be meaningful relative to AUM or skill-loss cover is cosmetic.
  - Trader benefit is indirect and can cut both ways.

---

## 6. What makes it a hook, not a vault wrapper

The measurement happens **inside the pool**:

| v4 primitive | Holdfast use | Load-bearing? |
|---|---|---|
| `beforeAddLiquidity` | Only the vault may add liquidity → curated pool | Yes |
| `beforeDonate` | Always reverts → benchmark cannot be gifted fees | Yes |
| Position `salt` | Vault and benchmark positions under one owner, same fee growth | Yes — core |
| `beforeSwap` | First swap after the boundary freezes the period's quantities before that swap's fees land | Yes |
| `afterSwap` | Tracks in-range/out-of-range transitions and time-in-range, O(1) | Moderate |
| Flash accounting | Remove → swap on reference pool → add → settle net, atomically | Yes |
| ERC-6909 claims | Idle balances, queues, escrow, bond held inside the PoolManager | Yes |
| `BeforeSwapDelta` / return deltas | **Not used, deliberately** — Holdfast must not alter swap pricing or skim traders | — |

---

## 7. Non-goals (do not build these)

- Lending idle capital (would raise the vault's grade without curator skill; precedent exists).
- Dynamic swap fees (not central to the thesis; adds a second pricing concern).
- Custom curves / `BeforeSwapDelta` (would invalidate benchmarking against real v4 liquidity).
- Multi-curator marketplace inside one pool (one vault = one pool = one curator; a factory is a
  post-hackathon extension).
- Native ETH pools (ERC-20 only; use WETH).
- Governance token, emissions, points.

---

## 8. The pitch (60 seconds)

1. **Why:** "This rule earned $13.08 in fees per $100 and lost the depositor $3.19. Doing nothing made
   $3.05. Today the manager gets paid more for the first outcome."
2. **What:** "Holdfast keeps a tiny untouched position in the same pool. The pool itself records what
   doing nothing earned. Curators are paid only on the excess; their bond pays when they lose."
3. **Risk split:** "Skill losses go to the curator. Market losses go to ActiveLP before StableLP."
4. **Proof:** live Unichain Sepolia demo — a winning period, a losing period (bond pays), a market drop
   (StableLP untouched).
5. **Why v4:** salt-separated benchmark, `beforeSwap` snapshot, flash-accounted rebalances, 6909
   custody, gated liquidity.
