# DECISIONS.md — Architecture Decision Records

> Format: each ADR has Status (Proposed / Accepted / Superseded by ADR-x), Context, Decision, Consequences.
> Never edit an accepted ADR's decision; supersede it with a new one.

---

## ADR-001 — Benchmark is a real position in the same pool
**Status:** Accepted
**Context:** Grading needs a "doing nothing" baseline that cannot be fabricated or cherry-picked. Off-chain
backtests can be chosen; a separate pool has different flow.
**Decision:** Hold a dust-sized benchmark position owned by the vault in the curated pool, distinguished by
`salt`. It earns the same fees from the same swaps.
**Consequences:** Grade is produced by the pool itself. Requires `beforeDonate` revert and gated liquidity.
Benchmark capital (`benchmarkBps`) is depositor capital and part of `A`.

## ADR-002 — Benchmark range is rule-set, not curator-handed
**Status:** Accepted
**Context:** "Keep the vault's starting range" lets the curator park in a dead range just before the boundary.
**Decision:** At each settlement, centre on the oracle tick with an immutable half-width.
**Consequences:** The benchmark represents "the declared passive strategy". The vault's inventory differs
from the benchmark's at period start; that difference is a curator decision and is graded.

## ADR-003 — Hook and vault are separate contracts; vault owns positions
**Status:** Accepted
**Context:** Contract size; v4 `noSelfCall` skips hook callbacks for the hook's own actions.
**Decision:** `HoldfastHook` (callbacks) + `HoldfastVault` (custody/accounting), bound 1:1 immutably.
**Consequences:** `beforeAddLiquidity` gate is `sender == vault` and is exercised on every vault add.

## ADR-004 — Valuation at oracle price; liquidity math at spot with a spot guard
**Status:** Accepted
**Context:** Spot is manipulable; adds must use spot because the PoolManager charges at spot.
**Decision:** `V`, `B`, flows, and grading at oracle price. Adds compute liquidity at spot and require
`|spot − oracle| ≤ maxOracleDeviationBps`.
**Consequences:** Oracle becomes a trusted input (bounded). Settlement can revert under manipulation and is retried.

## ADR-005 — Rebalance swaps route via a reference pool
**Status:** Accepted
**Context:** The vault is ~all liquidity in the curated pool; after removing its position the pool is empty.
**Decision:** Swaps go to `referencePoolKey` inside the same unlock, with oracle-bounded `minOut`.
**Consequences:** Depends on an external deep pool; timelocked config; bad pool → reverts not losses.

## ADR-006 — Freeze at first swap after boundary (beforeSwap), else at first settle
**Status:** Accepted
**Context:** Keeper-chosen settlement timing gives the curator optionality.
**Decision:** The first swap after `periodEnd` freezes quantities via `beforeSwap`; settlement prices them.
**Consequences:** Removes timing choice when trading is active. When no swaps occur, quantities don't change
anyway (except via curator, who is blocked after `periodEnd`), so residual optionality is only the oracle
price at the moment of the first `settlePeriod`, bounded by oracle cadence.

## ADR-007 — Gap fees are ungraded
**Status:** Accepted
**Context:** Fees between freeze and settlement could be attributed to either period with extra complexity.
**Decision:** They stay with depositors and are excluded from both grades.
**Consequences:** Bounded error; simpler settlement; curator cannot act in the gap.

## ADR-008 — Epoch-based async deposits/withdrawals, in-kind payouts
**Status:** Accepted
**Context:** Instant flows require continuous oracle pricing and enable timing arbitrage; per-user loops don't scale.
**Decision:** Requests batch per epoch; settlement processes aggregates; users claim O(1). Withdrawals are paid
in the vault's composition (pro-rata liquidity + idle), no swaps.
**Consequences:** UX delay of up to one period. No sandwichable withdrawal swaps. Semantics inspired by
ERC-7540 (async vaults) but not claimed compliant.

## ADR-009 — Tranche coupon paid from gains only; ActiveLP is the residual claimant
**Status:** Accepted
**Context:** Classic fixed-rate tranches let senior coupons consume junior principal.
**Decision:** StableLP's coupon comes only from positive depositor PnL; ActiveLP = `D1 − S1`.
**Consequences:** ActiveLP principal only absorbs *losses*, never subsidises coupons. Exact identity `S + J + E == A`.

## ADR-010 — Liability fixed at period open
**Status:** Accepted
**Context:** Retire/bond-lapse mid-period would let the curator dodge a losing grade.
**Decision:** `curatorLiable` captured at period open governs both fee and cover.
**Consequences:** Bond must stay locked `bondUnlockPeriods` after retirement.

## ADR-011 — Withdrawals cannot be blocked: degraded settlement
**Status:** Accepted
**Context:** Oracle outage would otherwise freeze settlement forever.
**Decision:** After `maxOracleOutage`, settle without pricing: no grade, no deposits, in-kind withdrawals using
last ledger fractions.
**Consequences:** Rare unfairness in PnL attribution during outages, in exchange for liveness.

## ADR-012 — No BeforeSwapDelta, no dynamic fees, no lending
**Status:** Accepted
**Context:** Judges reward meaningful primitive use, not coverage. These would distort the benchmark or add
non-core scope.
**Decision:** Not implemented. Explained in README.
**Consequences:** Clear thesis; smaller attack surface.

## ADR-013 — Quote currency is token1
**Status:** Accepted
**Context:** Need one value unit.
**Decision:** All value in raw token1 units; oracle adapter normalises.
**Consequences:** UI must label based on which token is token1 on the deployed pair.

## ADR-014 — Dependency pins
**Status:** Proposed (fill exact commits at M0)
- v4-core: `bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6` (observed 2026-10-23) or newer
- v4-periphery: `c6e4754dab11bd38c6f08ac51c3c868569e93d64` (observed 2026-10-26) or newer
- uniswap-hooks: `b5f10574f943911635754dd76ed6ce95858b7d93` (v1.3.0) or newer
- openzeppelin-contracts: latest v5.x release at M0

## ADR-015 — License
**Status:** Proposed — MIT unless the hackathon requires otherwise. Note v4-core is BUSL-1.1 / GPL in parts;
we only import and do not copy core contracts.

---

## Open questions

| # | Question | Current restrictive default |
|---|---|---|
| Q-1 | Does Chainlink provide an ETH/USD (or ETH/USDC) feed on Unichain Sepolia? | Use `MockPriceOracle` on Sepolia, Chainlink adapter on fork/mainnet; disclose in README |
| Q-2 | Reference pool on Sepolia for rebalance swaps | Deploy our own no-hook pool of the same mock pair with deep liquidity in the demo script |
| Q-3 | Should bond accept token0 as well? | token1 only |
| Q-4 | Per-period bond cover cap default | uncapped (`bondCoverCapBps = 10000`) |
