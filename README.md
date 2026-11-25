# Holdfast

**A curated liquidity management protocol for Uniswap v4.**
Curators are paid only for beating the position they were handed.

> Built for the Uniswap hackathon track **Curated Liquidity — Active Management & Curation**.
> Status: under construction — see [`docs/ROADMAP.md`](docs/ROADMAP.md).

---

## Why

Managed liquidity vaults charge 10–20% of gross fees whether or not the manager helped. In a replay of one
week of real Unichain ETH/USDC swaps, a ±1% position re-centred on every range exit earned **$13.08 in fees per
$100** but left the depositor at **−$3.19** after a 15% manager fee. Left untouched, the same position ended at
**+$3.05**. A fee on gross fees pays the most to the rule that did the worst
([evidence & method](docs/REPLAY.md)).

## What

- The Holdfast hook turns a v4 pool into a **curated pool**: only the Holdfast vault can provide liquidity.
- Next to the vault's position, a **dust-sized benchmark position** lives in the same pool, re-centred by rule
  each period. The pool itself records what doing nothing would have earned.
- Each period the curator is **graded**: `grade = V1 − V0 × B1/B0`.
  - Positive → performance fee on the excess, escrowed one period (claw-backable).
  - Negative → repaid from escrow, then the curator's **bond**.
- Depositors choose a tranche:
  - **Senior Tranche — StableLP:** coupon first (from gains only), losses last.
  - **Junior Tranche — ActiveLP:** losses first, all upside above the coupon.

| Loss | Paid by |
|---|---|
| Curator lost to the benchmark | curator escrow → bond |
| Market fell | ActiveLP → StableLP |

## How it uses Uniswap v4

| Primitive | Use |
|---|---|
| `beforeAddLiquidity` | rejects every sender except the vault → curated pool |
| `beforeDonate` | always reverts → benchmark can't be gifted fees |
| position `salt` | vault and benchmark positions, same owner, same pool, same fee growth |
| `beforeSwap` | first swap after the period boundary freezes the period's quantities before its own fees land |
| `afterSwap` | O(1) time-in-range tracking; drives keeper eligibility |
| flash accounting | rebalance = remove → reference-pool swap → add → settle net, in one unlock |
| ERC-6909 | idle balances, queues, escrow, bond all held as claims inside the PoolManager |
| `BeforeSwapDelta` | **not used, deliberately** — Holdfast never alters swap pricing or skims traders |

## Repository

- Specs: [`docs/`](docs/) — start with [`CLAUDE.md`](CLAUDE.md) for the map.
- Contracts: `src/` · Tests: `test/` · Scripts: `script/` · Evidence: `analysis/` · Dashboard: `app/`

## Quickstart

```bash
make install
make build
make test
make anvil-demo     # three graded periods: curator wins, curator loses (bond pays), market drop
```

## Security

Threat model, invariants, and the test proving each mitigation: [`docs/SECURITY.md`](docs/SECURITY.md).

## Deployments

Unichain Sepolia addresses and demo transactions: [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) §7,
[`docs/DEMO.md`](docs/DEMO.md) §5.
