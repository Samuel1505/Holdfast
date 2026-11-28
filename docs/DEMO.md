# DEMO.md — Demo scenarios, pitch flow, dashboard

> Status: Local in-process scenarios are implemented. The live Unichain Sepolia scenarios and transaction
> hashes are not implemented/recorded; do not present this file as evidence of a testnet run.

---

## 1. What the judges must see

1. A curated pool where only the vault provides liquidity (a rejected external add, live).
2. A benchmark position in the same pool, earning from the same swaps.
3. Three graded periods with visibly different outcomes, each settled on-chain:
   - **A — Curator beats the benchmark:** fee escrowed, StableLP receives its coupon.
   - **B — Curator loses to the benchmark:** escrow clawed, bond pays depositors.
   - **C — Market drop:** ActiveLP absorbs the loss; StableLP untouched.
4. The period record (grade, fee, cover, S, J) readable from the contract and shown on the dashboard.

## 2. Actors

`Demo.s.sol` uses deterministic addresses for `deployer/owner`, `curator`, `alice` (StableLP), `bob`
(ActiveLP), and `trader`; `vm.prank` simulates their calls in one process. It does not sign or broadcast
transactions. A keeper and live oracle operator are not part of this script.

## 3. Script — `script/Demo.s.sol`

Shared setup: deploy in-process (DEPLOYMENT §4) with `periodLength = 3600` and time warps,
`alice` deposits StableLP, `bob` deposits ActiveLP, settle once so deposits are live.

### Scenario A — curator wins
- Curator selects the configured narrow range.
- Trader runs alternating swaps that oscillate price inside ±0.5% (fees accrue, little drift); oracle tracks.
- Benchmark (±1.2%) earns fewer fees per unit capital than the tighter vault range → `grade > 0`.
- Settle → assert `CuratorFeeAccrued`, StableLP coupon paid, `PeriodRecord.grade > 0`.

### Scenario B — curator chases the price and loses
- Trader pushes price in a choppy sequence crossing the vault's tight range edges repeatedly.
- Curator re-centres after every exit (via range-only `rebalance`; the reference-pool balancing swap is deterministic).
- Benchmark stays put.
- Settle → `grade < 0` → `CuratorFeeClawedBack` (escrow from A) then `BondSlashed` for the remainder.

### Scenario C — market drop
- Oracle and spot move −8% over the period in steps; curator keeps a sensible range.
- Settle → depositor PnL negative → ActiveLP claim falls; StableLP claim unchanged.
- Show `alice` withdraw request in the same epoch: paid in kind at the post-waterfall price, StableLP value intact.

Each scenario prints: `P, V0, V1, B0, B1, grade, fee, coverEscrow, coverBond, S, J, E, bond`.
The in-process run has no transaction hashes.

## 4. Local recording (`make anvil-demo`)

`make anvil-demo` runs `forge script script/Demo.s.sol:Demo` directly. It deploys a local PoolManager
inside the script simulation and uses `vm.warp`; it does not start Anvil, broadcast transactions, or write
`demo-output.md`. The script asserts the grade outcomes and `S + J + E == A`.

## 5. Sepolia execution log

| Step | Tx hash | Note |
|---|---|---|
| External add rejected | — | Not run |
| Scenario A settle | — | Not run |
| Scenario B settle | — | Not run |
| Scenario C settle | — | Not run |

The current deployment script is a mock-token/mock-oracle demo deployment only. There is no phased
live scenario runner; each on-chain scenario would need to be submitted separately across real
600-second periods.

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

1. **Why (30s):** if using the replay figures, label them as unverified, illustrative project-provided claims
   until `docs/REPLAY.md` has pinned inputs and a passing reproduction.
2. **What (30s):** one diagram — curated pool, vault position + benchmark position, period grade.
3. **Risk split (20s):** table — skill loss → curator; market loss → ActiveLP → StableLP.
4. **How it uses v4 (30s):** gated `beforeAddLiquidity`, salt-separated benchmark, `beforeSwap` freeze,
   flash-accounted rebalance via reference pool, 6909 custody, `beforeDonate` block; why no BeforeSwapDelta.
5. **Live demo (60s):** dashboard + Sepolia tx links for A, B, C.
6. **Proof of craft (10s):** invariants, threat tests, coverage, gas overhead per swap.
