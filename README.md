# Holdfast

**A curated liquidity management protocol for Uniswap v4.**
*Curators are paid only for beating the position they were handed.*

> Built for the Uniswap hackathon track **Curated Liquidity — Active Management & Curation**.
> Status: reduced demo build, deployed on Unichain Sepolia with mock tokens and a mock oracle. Not audited, not for production
> funds. See [Known limitations](#known-limitations).

---

## Overview

Holdfast turns a single Uniswap v4 pool into a **curated pool**. The only liquidity in that pool belongs to the Holdfast vault,
and a **curator** decides which tick range it sits in, under rules the contracts enforce. Next to the vault's real position,
Holdfast keeps a **dust-sized benchmark position** in the *same pool*: an untouched, rule-defined range that earns real fees from
the same real swaps.

At the end of every **period** the protocol grades the curator against that benchmark:

```
grade = vaultValueEnd − vaultValueStart × (benchmarkValueEnd / benchmarkValueStart)
```

- `grade > 0`: the curator earns a performance fee **on the excess only**, paid into escrow and released one period later,
  claw-backable.
- `grade < 0`: the shortfall is repaid to depositors, first from the curator's unvested escrow, then from the curator's **bond**.

Depositors choose a tranche, which splits **market** risk separately from **skill** risk:

| Tranche | Name | Gains | Losses |
|---|---|---|---|
| Senior | **StableLP** | Paid a fixed target return first, from period gains only | Absorbs losses **last** |
| Junior | **ActiveLP** | Takes all gains above StableLP's target | Absorbs losses **first** |

The core idea: **skill risk goes to the curator, market risk goes to the tranches**, and every loss has a named owner.

| Loss type | Definition | Who pays |
|---|---|---|
| Skill loss | The vault underperformed the benchmark | Curator escrow, then curator bond |
| Market loss | The period's depositor PnL is negative | ActiveLP, then StableLP |

---

## The problem

**1. Concentrated liquidity needs management.** In Uniswap v3/v4 an LP picks a price range. When the price leaves it, the
position stops earning fees and becomes entirely one asset. Staying productive takes monitoring, judgement, gas and timing, so
most LPs hand the job to a manager (an ALM vault).

**2. Managers are paid for activity, not results.** The going rate for a managed vault is 10–20% of gross fees, owed whether or
not the manager's moves helped. A fee on gross fees cannot tell good management from bad: it pays the most to the most active
rule, even when that rule loses money. An **illustrative, project-provided replay** of one week of Unichain ETH/USDC swaps reports
that a ±1% position re-centred on every range exit earned **$13.08 in fees per $100** but left the depositor at **−$3.19** after a
15% manager fee, while the same position left untouched ended at **+$3.05**. These figures are not independently verified or
reproducible from this repository: the source data, pool ID and analysis implementation are absent
([caveats](docs/REPLAY.md)). Treat them as motivation, not evidence.

**3. Every depositor carries the same risk.** In a typical vault the whole result lands on every depositor, whether the loss came
from the manager's decisions or from the market. There is no way to say "I accept market risk but not manager risk" or "protect me
first, I'll accept a capped return."

Full narrative: [`docs/PRODUCT.md`](docs/PRODUCT.md).

---

## The solution

Three mechanisms, each enforced on-chain:

1. **An in-pool benchmark.** Because the benchmark is a real position in the same pool, it earns the same swap fees as the vault,
   so there is no off-chain model to argue about. The pool itself records what "doing nothing" would have earned. The curator
   never chooses it: the benchmark range is derived from the oracle price and an immutable width at each settlement.
2. **Pay for the excess, with skin in the game.** The fee is a share of `grade` only when `grade > 0`. It is escrowed for a period
   (claw-backable) and the curator also posts a **bond**. A curator who loses to the benchmark repays depositors from escrow first,
   then from the bond.
3. **Risk tranches.** StableLP and ActiveLP split market risk through a deterministic waterfall, so depositors pick the risk they
   want while the curator is judged on skill alone.

---

## How it works

```
        ┌───────────────────────────────── Uniswap v4 PoolManager (singleton) ─────────────────────────────────┐
        │  Curated pool  key = (token0, token1, fee, tickSpacing, hooks = HoldfastHook)                         │
        │                                                                                                        │
        │   position(owner = Vault, salt = VAULT_SALT)      ← curator-directed range, ~99.9% of capital          │
        │   position(owner = Vault, salt = BENCHMARK_SALT)  ← rule-defined untouched range, ~0.1% of capital     │
        │                                                                                                        │
        │   ERC-6909 claims owned by Vault: idle balances, pending deposits, payouts, bond, curator payable      │
        └────────────────────────────────────────────────────────────────────────────────────────────────────────┘
                ▲ callbacks                                   ▲ unlock / modifyLiquidity / swap(ref pool) / mint / burn
                │                                             │
        ┌───────┴────────┐   onBoundary() / ranges   ┌────────┴─────────┐   price   ┌──────────────┐
        │ HoldfastHook   │ ────────────────────────► │ HoldfastVault    │ ◄──────── │ IPriceOracle │
        │ gating, period │ ◄──────────────────────── │ custody, ledger  │           └──────────────┘
        │ boundary, TIR  │   setActiveRange/period   │ books: flows + curator
        └────────────────┘                           └──────────────────┘
                                                        ▲   ▲   ▲
                                     depositors ────────┘   │   └──────── keepers (settle)
                                                      curator (rebalance, bond, policy)
```

### The lifecycle of one period

1. **Open.** Period `N` is running. The curator may rebalance (bounded). Swaps earn fees for both positions. Depositors and
   withdrawers queue requests, which are accepted only while the period is `Open`.
2. **Freeze.** Once `block.timestamp ≥ periodEnd`, the **first swap** triggers the hook's `beforeSwap`, which calls
   `vault.onBoundary()`. The vault freezes the period's quantities (liquidity, ranges, idle balances, uncollected fees computed
   from fee growth) *before* that swap's own fees land, and tries, without reverting, to read the oracle. If nobody swaps,
   `settlePeriod()` freezes the quantities itself.
3. **Closing.** Between the freeze and settlement, curator rebalances are blocked.
4. **Settle.** Anyone calls `settlePeriod()`:
   grade → escrow / bond → waterfall → withdrawals → deposits → benchmark re-centre → idle redeploy → open period `N+1`.

### Grading, escrow and bond

At settlement the engine computes the benchmark-implied value and the grade. A positive grade pays the performance fee on the
excess only (demo default 20%) into escrow, vesting one period later. A negative grade is repaid to depositors from the curator's
unvested escrow first, then from the bond. The curator's bond must stay above a minimum share of vault value
(demo default 2%), and bond withdrawals wait out a maturity delay.

### The tranche waterfall

StableLP is paid a target return first, from the period's gains only (demo default `seniorTargetBps = 500`, pro-rated by time
elapsed in the period). ActiveLP takes everything above that and absorbs losses first; StableLP is touched only once ActiveLP is
exhausted. Rounding always favours the vault: ActiveLP is the residual claimant and absorbs dust, so the exactness identity
`S + J + E == A` (StableLP + ActiveLP + curator escrow = vault assets) holds exactly after every settlement.

### Epoch flows

Deposits and withdrawals are batched per epoch and priced at the post-waterfall share price, so nobody can enter or leave at a
stale price. Shares are ERC-20 tranche tokens (`hfSTABLE`, `hfACTIVE`) minted and burned only by the flows book. Withdrawals are
paid in kind.

---

## What was built

### Contracts (`src/`)

| Contract | Role |
|---|---|
| `HoldfastHook` | The v4 hook. Gates liquidity to the vault, rejects donations, triggers the boundary snapshot on the first swap after `periodEnd`, tracks time-in-range. Thin by design: O(1) work in swap callbacks. |
| `HoldfastVault` | Custody and orchestration. Owns both positions and all ERC-6909 claims, runs `rebalance`, `settlePeriod` and the unlock callbacks, and enforces the ledger identities. |
| `HoldfastFlows` | The epoch book. Request aggregation, share pricing, the StableLP/ActiveLP waterfall, claims. Sole minter of the tranche tokens. Non-custodial. |
| `HoldfastSettlement` | Stateless computation engine: grade, cover plans, reconcile, record. Reads the calling vault through fixed-slot `extsload`; holds no assets. |
| `HoldfastCurator` | The curator seat: bond and escrow books, policy, withdrawal timer. Computes obligations but holds no tokens; the vault moves the assets. |
| `HoldfastLens` | Stateless struct views decoded from the vault's storage. |
| `TrancheToken` | ERC-20 share token, one instance per tranche, flows-book-only mint/burn. |
| `MockPriceOracle` | Tests and demo scripts only. |

Libraries (`src/libraries/`): `PriceMath`, `PositionValuation`, `RangeLib`, `Grading`, `Waterfall`, `EpochMath`, `BpsMath`.
Each is a pure module with its own unit tests and worked examples from [`docs/ACCOUNTING.md`](docs/ACCOUNTING.md).

### Architecture decisions worth knowing

- **Hook and vault are separate contracts.** The hook stores only what swap callbacks need; all accounting lives in the vault and
  libraries.
- **Custody lives in the PoolManager.** Idle balances, queues, escrow and bond are held as ERC-6909 claims inside the
  PoolManager, so every unlock nets to zero without shuffling ERC-20s.
- **Non-custodial books.** The flows and curator books compute and record but never hold assets. The vault moves value and
  reconciles both books before any change can commit.
- **The curator chooses a range, nothing else.** `rebalance(lower, upper)` takes range bounds only. The balancing swap is
  deterministic and oracle-bounded, and runs through a separate **reference pool** inside the same unlock, because the vault
  holds almost all liquidity in the curated pool and must never trade against itself.
- **Swaps can never be bricked by Holdfast.** Swap-path hook callbacks do bounded, constant-time work and never revert on oracle
  failure, staleness or vault state.
- **Size-driven split.** The vault sits at the EIP-170 limit, which is why the epoch book, settlement engine, curator book and
  lens exist as separate contracts ([ADR-031a](docs/DECISIONS.md), [ADR-034](docs/DECISIONS.md),
  [ADR-035](docs/DECISIONS.md)).

### Specifications

The repository is spec-first. [`CLAUDE.md`](CLAUDE.md) is the entry point and maps every document; in order of precedence:
[`SPEC.md`](docs/SPEC.md) (exact behaviour) › [`ACCOUNTING.md`](docs/ACCOUNTING.md) (all math and rounding) ›
[`ARCHITECTURE.md`](docs/ARCHITECTURE.md) › [`SECURITY.md`](docs/SECURITY.md). Also:
[`PARAMETERS.md`](docs/PARAMETERS.md), [`V4_INTEGRATION.md`](docs/V4_INTEGRATION.md), [`TESTING.md`](docs/TESTING.md),
[`DECISIONS.md`](docs/DECISIONS.md) (ADRs), [`DEPLOYMENT.md`](docs/DEPLOYMENT.md), [`DEMO.md`](docs/DEMO.md).

### Tests

574 unit, integration and security tests plus invariant suites (handlers drive random deposits, rebalances, swaps, time and
settlement; the invariants include `S + J + E == A`, only-vault-liquidity, donations never succeed, and swaps never revert).
`make fmt build test snapshot-check` passes. Gas is snapshotted per function and checked in CI.

---

## How it uses Uniswap v4

| Primitive | Use |
|---|---|
| `beforeAddLiquidity` | Rejects every sender except the vault, which is what makes the pool curated |
| `beforeDonate` | Always reverts, so the benchmark can't be gifted fees |
| Position `salt` | Vault and benchmark positions: same owner, same pool, same fee growth |
| `beforeSwap` | The first swap after the period boundary freezes the period's quantities before its own fees land |
| `afterSwap` | O(1) time-in-range tracking |
| Flash accounting | Rebalance = remove → reference-pool swap → add → settle net, in one unlock |
| ERC-6909 | Idle balances, queues, escrow and bond are all claims held inside the PoolManager |
| `BeforeSwapDelta` | **Not used, deliberately.** Holdfast never alters swap pricing or skims traders |

The hook address encodes its permissions in its low bits, so deployment mines a CREATE2 salt (`script/MineHookSalt.s.sol`).
Details and gotchas: [`docs/V4_INTEGRATION.md`](docs/V4_INTEGRATION.md).

---

## Security model

Every loss has an owner and every privileged power is listed. Full threat model, invariants, and the test proving each
mitigation: [`docs/SECURITY.md`](docs/SECURITY.md). Highlights:

- **Only the vault provides liquidity** (T-01) and donations always revert, so neither depositors nor outsiders can distort the
  benchmark.
- **The curator cannot move depositor value out.** They choose ranges only; the curator book can pay only its own matured bond
  withdrawal and vested fees (T-10 bond escape, T-11 escrow escape, T-22 curator-book desync).
- **The curator never chooses the benchmark** (T-21 benchmark starvation).
- **Rounding favours the vault**, with the residual absorbed by ActiveLP, so the ledger identity is exact.
- **No hidden admin powers.** Every privileged function is in [`docs/PARAMETERS.md`](docs/PARAMETERS.md) with its bound; if it
  isn't listed, it doesn't exist.

This build is **unaudited**.

---

## Deployment proof

**Demo deployment — Unichain Sepolia (chain ID 1301), mock tokens and mock oracle, not production.**

| Contract | Address |
|---|---|
| HoldfastVault | [`0x74ee86D64fFA8f236C0F326a286De651F9f18919`](https://unichain-sepolia.blockscout.com/address/0x74ee86D64fFA8f236C0F326a286De651F9f18919) |
| HoldfastHook | [`0x1a1066fa2b591bc3B1FAa25731505738c2c628E0`](https://unichain-sepolia.blockscout.com/address/0x1a1066fa2b591bc3B1FAa25731505738c2c628E0) |
| HoldfastSettlement | [`0x10DFa1F36FEDB68DC59aF38E26bbD5B92C937A0F`](https://unichain-sepolia.blockscout.com/address/0x10DFa1F36FEDB68DC59aF38E26bbD5B92C937A0F) |
| HoldfastFlows | [`0x3562F06CE90f15b3BcbE66CE27e6DC646e594f5d`](https://unichain-sepolia.blockscout.com/address/0x3562F06CE90f15b3BcbE66CE27e6DC646e594f5d) |
| HoldfastCurator (book) | [`0xb128B0C50Fb92A10c7746F366aC604b95e320b6d`](https://unichain-sepolia.blockscout.com/address/0xb128B0C50Fb92A10c7746F366aC604b95e320b6d) |
| HoldfastLens | [`0x38f7e312dc426c15fd5D0ad2840810DB25a9be36`](https://unichain-sepolia.blockscout.com/address/0x38f7e312dc426c15fd5D0ad2840810DB25a9be36) |
| Uniswap v4 PoolManager | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://unichain-sepolia.blockscout.com/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Curated pool ID | `0x46aa655379b1b08b6a66cda7ea157088bcfe3035fc20dad72bf3474031189af8` |

All 13 deployed contracts have Sourcify full matches (readable source against the deployed bytecode). Blockscout's own
verification submission was rate-limited and is unconfirmed. Full address list and deployment transactions:
[`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) §7.

**The three scenarios, executed on-chain** over real 600-second periods ([`docs/DEMO.md`](docs/DEMO.md) §5). Each settlement
asserted `S + J + E == A` and the scenario's outcome:

| Settlement | Tx | Result |
|---|---|---|
| Setup (period 0) | [`0xe50c4250…`](https://unichain-sepolia.blockscout.com/tx/0xe50c4250ef213ae19efdc0c3244175cb797219ec0f906ce5c6f0913fb5a81cc6) | StableLP 200 and ActiveLP 400 live |
| A: curator beats benchmark (period 1) | [`0x047d314a…`](https://unichain-sepolia.blockscout.com/tx/0x047d314aedc489215e4ed516565090bf19f1eedb3ac92668a4de263e6062594b) | Positive grade; fee escrowed |
| B: curator chases price (period 2) | [`0x7701d55e…`](https://unichain-sepolia.blockscout.com/tx/0x7701d55e71b1ff79d25f50db3c205376d57dfd8a22e5f4c8107214460209013d) | Negative grade; escrow clawed back, bond pays the rest (100 → 65.77) |
| C: market drop (period 3) | [`0x2ad41a67…`](https://unichain-sepolia.blockscout.com/tx/0x2ad41a6749163cf87fb26f5db8a58c8ae734d443c11d850af409b4e7af4cdc99) | ActiveLP absorbs; StableLP withdrawal paid in kind, value intact |

Read this as a **demo deployment**: one owner key plays the depositor, trader and oracle roles (the curator key is separate), the
price is moved by the demo's own swaps and a mock oracle, and the external-liquidity rejection was not exercised on Sepolia (it is
covered by test T-01).

---

## Quickstart

```bash
make install
make build
make test
make anvil-demo     # in-process script: curator wins, curator loses (bond pays), market drop
```

`make anvil-demo` uses a local PoolManager created inside the Forge script simulation and time warps; it does not launch Anvil
or broadcast transactions.

The same scenarios run against a live deployment with `script/demo-live.sh` (needs `UNICHAIN_SEPOLIA_RPC_URL`, `PRIVATE_KEY`,
`CURATOR_PRIVATE_KEY` and `deployments/<chain>.json`; each phase waits for a real period boundary). Deploying and verifying:
`make deploy-sepolia`, `make verify-sepolia` ([`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md)).

**Toolchain:** Foundry, Solidity 0.8.26 (exact), EVM `cancun`, `via_ir`. Dependencies are pinned git submodules (`v4-core`,
`v4-periphery`, OpenZeppelin `uniswap-hooks` for `BaseHook`, OpenZeppelin contracts). Contract and hook addresses come from
`script/config/<chain>.json`, never from memory.

### Repository layout

```
src/         contracts, libraries, interfaces, tranche token, mock oracle
test/        unit · integration · invariant · security (one test per threat) · fork · utils
script/      Deploy, Verify, MineHookSalt, Demo (in-process), DemoLive + demo-live.sh (on-chain), Keeper, config/
docs/        specifications, ADRs, security, testing, deployment, demo
snapshots/   per-function gas, committed
deployments/ addresses written by the deploy script
```

---

## Known limitations

This is a reduced demo build. These are stated plainly because they matter:

- **Mock tokens and a mock oracle.** The deployment and demo scripts are demonstration-only, even when connected to the Sepolia
  PoolManager. No production oracle or token configuration is implemented.
- **Oracle failure can delay settlement.** There is no oracle-free degraded-settlement path, so an unavailable oracle can block
  settlement and delay queued withdrawals. The spec requires withdrawal liveness (`SPEC.md §8.7`); **this build does not yet meet
  it.**
- **The reference pool is fixed at vault construction.** If it becomes unusable, the remedy is a new vault.
- **Not implemented:** keeper rebalance, pause controls, timelocked parameter and oracle updates, unaccounted-asset sweep.
  Requests are accepted only while the period is `Open`.
- **No TVL cap** on user flows.
- **Vault size.** The vault is right at the EIP-170 limit, so further vault code needs another split.
- **Single-key demo.** One owner key plays depositor, trader and oracle updater in the Sepolia run; the external-add rejection
  was not run on Sepolia.
- **The replay figures are illustrative only.** `make replay` is not implemented, and the dashboard and `analysis/` are out of
  scope for this build.
- **Unaudited.**

Omissions are recorded in [ADR-035](docs/DECISIONS.md) and [`docs/SECURITY.md`](docs/SECURITY.md); the roadmap acceptance
criteria for them remain open in [`docs/ROADMAP.md`](docs/ROADMAP.md).
