# DEMO.md — Demo scenarios, pitch flow, dashboard

> Status: Procedure. The demo must show the hook behaving correctly end to end, on Unichain Sepolia, with
> transaction hashes — the Functionality criterion.

---

## 1. What the judges must see

1. A curated pool where only the vault provides liquidity (a rejected external add, live).
2. A benchmark position in the same pool, earning from the same swaps.
3. Three graded periods with visibly different outcomes, each settled on-chain:
   - **A — Curator beats the benchmark:** fee escrowed, StableLP receives its coupon.
   - **B — Curator loses to the benchmark:** escrow clawed, bond pays depositors.
   - **C — Market drop:** ActiveLP absorbs the loss; StableLP untouched.
4. The period record (grade, fee, cover, S, J) readable from the contract and shown on the dashboard.

## 2. Actors (separate keys)

`deployer/owner`, `curator`, `keeper`, `alice` (StableLP), `bob` (ActiveLP), `trader` (generates swaps),
`oracleOperator` (mock oracle on testnet).

## 3. Script — `script/Demo.s.sol`

Shared setup: deploy (DEPLOYMENT §4) with `periodLength = 600` on Sepolia (3600 on anvil with warps),
`alice` deposits StableLP, `bob` deposits ActiveLP, settle once so deposits are live.

### Scenario A — curator wins
- Curator sets a ±0.6% range around price.
- Trader runs alternating swaps that oscillate price inside ±0.5% (fees accrue, little drift); oracle tracks.
- Benchmark (±1.2%) earns fewer fees per unit capital than the tighter vault range → `grade > 0`.
- Settle → assert `CuratorFeeAccrued`, StableLP coupon paid, `PeriodRecord.grade > 0`.

### Scenario B — curator chases the price and loses
- Trader pushes price in a choppy sequence crossing the vault's tight range edges repeatedly.
- Curator re-centres after every exit (via `rebalance` with reference-pool swaps), locking in losses.
- Benchmark stays put.
- Settle → `grade < 0` → `CuratorFeeClawedBack` (escrow from A) then `BondSlashed` for the remainder.

### Scenario C — market drop
- Oracle and spot move −8% over the period in steps; curator keeps a sensible range.
- Settle → depositor PnL negative → ActiveLP claim falls; StableLP claim unchanged.
- Show `alice` withdraw request in the same epoch: paid in kind at the post-waterfall price, StableLP value intact.

Each scenario prints: `P, V0, V1, B0, B1, grade, fee, coverEscrow, coverBond, S, J, E, bond` and tx hashes.

## 4. Local recording (`make anvil-demo`)

Anvil with `--block-time 1`; script uses `vm.warp`/`evm_increaseTime` between steps; outputs a markdown table
to `demo-output.md` used in the README and slides.

## 5. Sepolia execution log (fill at M9)

| Step | Tx hash | Note |
|---|---|---|
| External add rejected | | |
| Scenario A settle | | |
| Scenario B settle | | |
| Scenario C settle | | |

## 6. Dashboard spec (`app/`)

Stack: Next.js (App Router) + TypeScript + viem + wagmi; read-only by default, write actions for deposit /
withdraw / claim in a side panel. Data from contract views and `PeriodSettled` logs (no indexer required for
the demo; add Ponder later if needed).

Views:
1. **Vault overview:** A, S, J, E, pps(S), pps(J), bond, curator status, current period countdown, state (Open/Closing).
2. **Grade history (hero chart):** per period, two lines — vault value vs benchmark-implied value
   (`V0 × B1/B0`), and bars for grade; annotations for fee (green), escrow claw (amber), bond slash (red).
3. **Tranche chart:** S and J over time, stacked; loss events highlighted.
4. **Ranges:** current tick, vault range, benchmark range on a price axis; time-in-range % this period.
5. **Flows:** pending deposits/withdrawals for the open epoch; user's claimables.

Visual rules: the "why" chart (grade history) is first on the page; numbers always labelled with units.

## 7. Pitch flow (≤ 3 minutes)

1. **Why (30s):** the replay numbers. "$13.08 in fees, −$3.19 for the depositor; doing nothing +$3.05."
2. **What (30s):** one diagram — curated pool, vault position + benchmark position, period grade.
3. **Risk split (20s):** table — skill loss → curator; market loss → ActiveLP → StableLP.
4. **How it uses v4 (30s):** gated `beforeAddLiquidity`, salt-separated benchmark, `beforeSwap` freeze,
   flash-accounted rebalance via reference pool, 6909 custody, `beforeDonate` block; why no BeforeSwapDelta.
5. **Live demo (60s):** dashboard + Sepolia tx links for A, B, C.
6. **Proof of craft (10s):** invariants, threat tests, coverage, gas overhead per swap.
