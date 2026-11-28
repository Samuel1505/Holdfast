# CLAUDE.md — Holdfast

> This file is the entry point for any AI coding agent (Claude Code) working in this repository.
> Read it fully before writing a single line of code. It tells you **what** we are building, **why**,
> **how the repository is organised**, **which documents are authoritative**, and **the rules you
> must never break**.

---

## 1. What Holdfast is (in one minute)

**Holdfast is a curated liquidity management protocol for Uniswap v4.**
Curators are paid only for beating the position they were handed.

A single Uniswap v4 pool is turned into a *curated pool*: the only liquidity in it belongs to the
Holdfast vault. A **curator** decides where that liquidity sits (which tick range), under rules the
contracts enforce. Next to the vault's real position, Holdfast keeps a **dust-sized benchmark
position** in the *same pool* — an untouched, rule-defined range that earns real fees from the
same real swaps. At the end of every **period**, the protocol grades the curator:

```
grade = vaultValueEnd − vaultValueStart × (benchmarkValueEnd / benchmarkValueStart)
```

- `grade > 0` → the curator earns a performance fee **on the excess only**, paid into escrow and
  released one period later (in arrears, claw-backable).
- `grade < 0` → the shortfall is repaid to depositors from the curator's unvested escrow first,
  then from the curator's **bond**.

Depositors choose one of two tranches that split **market** risk:

| Tranche | Name | Gains | Losses |
|---|---|---|---|
| Senior | **StableLP** | Paid a fixed target return first, from period gains only | Absorbs losses **last** |
| Junior | **ActiveLP** | Takes all gains above StableLP's target | Absorbs losses **first** |

So every loss has an owner:

| Loss type | Definition | Who pays |
|---|---|---|
| **Skill loss** | vault underperformed the benchmark | curator escrow → curator bond |
| **Market loss** | the period's depositor PnL is negative | ActiveLP → StableLP |

That separation — *skill risk to the curator, market risk to the tranches* — is the core idea.

---

## 2. Why it exists (the problem)

- Managed liquidity vaults typically charge **10–20% of gross fees earned**, owed whether or not the
  manager's moves helped.
- A fee on gross fees **pays most for the most active rule**, even when that rule loses money.
- Evidence (the team's replay of one week of real Unichain ETH/USDC swaps): a ±1% position re-centred
  on every range exit earned **$13.08 in fees per $100** but left the depositor at **−$3.19** after a
  15% manager fee. The same position left untouched ended at **+$3.05**.
- Every depositor today carries the same risk regardless of whether a loss came from the manager or
  from the market.

Full narrative: [`docs/PRODUCT.md`](docs/PRODUCT.md). Evidence methodology: [`docs/REPLAY.md`](docs/REPLAY.md).

---

## 3. This is not a toy

This codebase is meant to read as **production-grade protocol engineering**, not a hackathon demo.
Anyone opening a file should immediately see:

- precise NatSpec on every contract, function, event, error, and storage variable;
- explicit units in names (`valueQuote`, `amount0`, `sqrtPriceX96`, `ticks`, `bps`, `seconds`);
- explicit rounding direction on every division (see `docs/ACCOUNTING.md §9`);
- custom errors, never revert strings;
- invariants written down **and** enforced by invariant tests;
- a threat model with each mitigation pointing at the code and the test that proves it;
- gas snapshots tracked in CI;
- deterministic deployment scripts with hook-address mining;
- no dead code, no commented-out code, no TODOs without an issue reference.

If you are about to write something that would look out of place in an audited DeFi protocol,
stop and do it properly.

---

## 4. Document map — read in this order

| # | Document | Authority | What it answers |
|---|---|---|---|
| 1 | `CLAUDE.md` (this file) | Rules & orientation | How to work in this repo |
| 2 | [`docs/PRODUCT.md`](docs/PRODUCT.md) | Product intent | Why we build it, for whom, non-goals |
| 3 | [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | **Normative** | Contracts, responsibilities, custody, call flows |
| 4 | [`docs/SPEC.md`](docs/SPEC.md) | **Normative** | Exact behaviour of every state transition & function |
| 5 | [`docs/ACCOUNTING.md`](docs/ACCOUNTING.md) | **Normative** | All math: valuation, grading, escrow, bond, waterfall, epochs, rounding |
| 6 | [`docs/PARAMETERS.md`](docs/PARAMETERS.md) | **Normative** | Every parameter, default, bound, and who may change it |
| 7 | [`docs/V4_INTEGRATION.md`](docs/V4_INTEGRATION.md) | **Normative** | Uniswap v4 specifics, permissions, unlock patterns, gotchas |
| 8 | [`docs/SECURITY.md`](docs/SECURITY.md) | **Normative** | Threat model, invariants, trust assumptions |
| 9 | [`docs/TESTING.md`](docs/TESTING.md) | **Normative** | Test layout, required suites, invariant handlers, coverage gates |
| 10 | [`docs/CONVENTIONS.md`](docs/CONVENTIONS.md) | **Normative** | Solidity style, naming, NatSpec, commits |
| 11 | [`docs/ROADMAP.md`](docs/ROADMAP.md) | Plan | Milestones in build order with acceptance criteria |
| 12 | [`docs/DECISIONS.md`](docs/DECISIONS.md) | Record | Architecture Decision Records (ADRs) |
| 13 | [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) | Procedure | Local, Unichain Sepolia, verification |
| 14 | [`docs/DEMO.md`](docs/DEMO.md) | Procedure | Demo scenarios, pitch flow, dashboard spec |
| 15 | [`docs/REPLAY.md`](docs/REPLAY.md) | Evidence | How the replay numbers are produced and reproduced |
| 16 | [`docs/GLOSSARY.md`](docs/GLOSSARY.md) | Reference | Every term used anywhere in the repo |

**Precedence when documents disagree:** `SPEC.md` > `ACCOUNTING.md` > `ARCHITECTURE.md` >
`SECURITY.md` > everything else. If you find a disagreement, **do not silently pick one** — fix the
documents in the same change (and add an ADR if behaviour changes).

---

## 5. Repository layout

```
holdfast/
├── CLAUDE.md                     ← you are here
├── README.md                     ← public overview for judges / users
├── foundry.toml
├── remappings.txt
├── Makefile                      ← canonical commands (see §7)
├── .env.example
├── docs/                         ← all specifications (see §4)
├── src/
│   ├── HoldfastHook.sol          ← v4 hook: permissions, gating, boundary snapshot trigger, range tracking
│   ├── HoldfastVault.sol         ← custody, positions, ERC-6909 ledger, settlement orchestration
│   ├── HoldfastFlows.sol         ← epoch requests, waterfall, share pricing, claims; tranche-token minter
│   ├── HoldfastSettlement.sol    ← stateless computation engine: grade, cover, plans, reconcile, record (ADR-031a)
│   ├── HoldfastCurator.sol       ← stateful, non-custodial curator seat: bond/escrow books, policy, withdrawal timer (ADR-034)
│   ├── HoldfastLens.sol          ← stateless struct views decoded from vault `extsload` (ADR-031a)
│   ├── interfaces/
│   │   ├── IHoldfastHook.sol
│   │   ├── IHoldfastVault.sol
│   │   ├── IHoldfastFlows.sol
│   │   ├── IHoldfastCurator.sol
│   │   ├── IHoldfastLens.sol
│   │   ├── IHoldfastSettlement.sol
│   │   ├── IPriceOracle.sol
│   │   └── ITrancheToken.sol
│   ├── libraries/
│   │   ├── PriceMath.sol         ← sqrtPriceX96 ↔ price ↔ tick, value of (amount0, amount1) in quote
│   │   ├── PositionValuation.sol ← position amounts at a price + uncollected fees from fee growth
│   │   ├── RangeLib.sol          ← tick alignment, oracle-centred ranges, width/containment checks
│   │   ├── Grading.sol           ← benchmark-implied value, grade, performance fee
│   │   ├── Waterfall.sol         ← StableLP/ActiveLP gain & loss allocation
│   │   ├── EpochMath.sol         ← epoch share pricing, partial fills, pro-rata payouts
│   │   └── BpsMath.sol           ← basis-point helpers with explicit rounding
│   ├── types/
│   │   └── HoldfastTypes.sol     ← enums & structs shared across contracts
│   ├── tokens/
│   │   └── TrancheToken.sol      ← ERC-20 share token (one instance per tranche), flows-book-only mint/burn
│   └── oracle/
│       └── MockPriceOracle.sol   ← tests and demo scripts only
├── script/
│   ├── Deploy.s.sol
│   ├── MineHookSalt.s.sol
│   ├── Demo.s.sol
│   ├── Verify.s.sol
│   ├── Keeper.s.sol
│   ├── ci/                       ← coverage gate (shell); no logic hides in the Makefile
│   └── config/                   ← per-chain JSON configs (addresses are NEVER typed from memory)
├── deployments/                  ← written by deploy scripts (M9)
├── snapshots/                    ← per-function library gas (vm.snapshotGasLastCall), committed (ADR-025)
├── .github/workflows/ci.yml      ← CI (ADR-016)
├── test/
│   ├── unit/                     ← one file per library / contract surface
│   ├── integration/              ← real PoolManager, full flows
│   ├── invariant/                ← handlers + invariant suites
│   ├── security/                 ← one test per threat in SECURITY.md
│   ├── fork/                     ← Unichain fork tests and swap replay
│   └── utils/                    ← fixtures, deployers, mock tokens
├── analysis/                     ← replay & backtest (reproduces docs/REPLAY.md numbers)
└── app/                          ← demo dashboard (Next.js + viem), built last
```

Do not invent new top-level folders. If you need one, add an ADR.

---

## 6. Toolchain & dependencies

| Item | Value |
|---|---|
| Framework | Foundry (forge, cast, anvil) |
| Solidity | `0.8.26` exact (`pragma solidity 0.8.26;` in `src/`) |
| EVM version | `cancun` (v4 uses transient storage) |
| Optimizer | on, `via_ir = true`, runs tuned in M8 (start at 200) |
| `v4-core` | git submodule `lib/v4-core` |
| `v4-periphery` | git submodule `lib/v4-periphery` (for `LiquidityAmounts`, test `HookMiner`) |
| BaseHook | **OpenZeppelin `uniswap-hooks`** (`lib/uniswap-hooks/src/base/BaseHook.sol`). `v4-periphery` no longer ships `BaseHook`. |
| OpenZeppelin | `openzeppelin-contracts` for ERC20, Ownable, SafeERC20, SafeCast |
| Chainlink | Not wired into this reduced build; a production oracle adapter remains future work |

Reference commits observed while writing these docs (pin to these or newer, then record the exact
commit in `docs/DECISIONS.md` ADR-014):

- (Pinned and recorded in ADR-014; the commits below are what M0 installed.)
- `Uniswap/v4-core` `bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6` (2026-10-23)
- `Uniswap/v4-periphery` `c6e4754dab11bd38c6f08ac51c3c868569e93d64` (2026-10-26)
- `OpenZeppelin/uniswap-hooks` `b5f10574f943911635754dd76ed6ce95858b7d93` (2026-10-07, v1.3.0)

**Rule:** when you need a v4 type, function signature, or library path, open the pinned submodule
source and read it. Do not rely on memory or blog posts. v4 moved types between files across
releases (e.g. `ModifyLiquidityParams` / `SwapParams` now live in `src/types/PoolOperation.sol`).

---

## 7. Commands

All commands go through the `Makefile` so humans, CI, and agents run the same thing.

| Command | Does |
|---|---|
| `make install` | `forge install` pinned submodules |
| `make build` | `forge build --sizes` (fails if any contract > 24,576 bytes) |
| `make test` | full suite except fork |
| `make test-unit` / `test-integration` / `test-invariant` / `test-security` | individual suites |
| `make invariant-fast` | invariant suites at 50 runs × 100 depth for local iteration (CI keeps 256 × 500) |
| `make test-fork` | fork tests (needs `UNICHAIN_RPC_URL` / `UNICHAIN_SEPOLIA_RPC_URL`) |
| `make coverage` | `forge coverage --ir-minimum --report lcov` + gate check |
| `make snapshot` | `forge snapshot` → `.gas-snapshot` (commit it) |
| `make snapshot-check` | fails on gas regressions > 2% |
| `make fmt` / `make fmt-check` | `forge fmt` |
| `make lint` | `forge lint` / solhint per CONVENTIONS |
| `make anvil-demo` | in-process demo script with time warps (does not start Anvil) |
| `make deploy-sepolia` | Unichain Sepolia deploy + verify |
| `make replay` | runs `analysis/` and prints the REPLAY.md table |

**Before every commit:** `make fmt build test snapshot-check`. A change is not done until all pass.

---

## 8. Golden rules (non-negotiable)

1. **The spec is the source of truth.** If the code must diverge from `SPEC.md`/`ACCOUNTING.md`,
   update the doc and write an ADR in the *same* change. Never leave them out of sync.
2. **Never weaken an invariant or a test to make it pass.** A failing invariant is a bug report.
3. **Withdrawal liveness is a spec requirement, not yet met by this build.** The current reduced build
   has no oracle-free degraded-settlement path; an unavailable oracle can block settlement and delay
   queued withdrawals. Do not claim this invariant is satisfied until `SPEC.md §8.7` is implemented.
4. **Swaps can never be bricked by Holdfast.** Hook callbacks on the swap path must not revert on
   oracle failure, staleness, or vault state. They do bounded, constant-time work. The single exception is
   `InsufficientGasForBoundary`, which depends only on the gas the swapper supplied (ADR-023).
5. **Only the vault provides liquidity.** `beforeAddLiquidity` reverts for every sender except the
   vault; `beforeDonate` always reverts. This is what makes the pool curated *and* keeps the
   benchmark honest.
6. **The curator never chooses the benchmark.** Benchmark range is derived from the oracle price and
   an immutable width at each settlement.
7. **The curator cannot move depositor value out.** The curator chooses ranges only; the engine's
   balancing swap is deterministic and oracle-bounded. The curator book can pay only its own matured
   bond withdrawal and vested fees, never depositor assets or arbitrary recipients.
8. **Rounding always favours the vault / residual claimant**, never the party being paid. Junior
   (ActiveLP) is the residual claimant that absorbs rounding dust so `S + J + E == A` holds exactly.
9. **No addresses from memory.** PoolManager, tokens, oracles, and feeds come from
   `script/config/<chain>.json`, which a human fills from official sources.
10. **Every external/public function** has: NatSpec, access control stated in NatSpec, custom errors,
    an event if it changes state, a unit test for the happy path and **every** revert path.
11. **No hidden admin powers.** Every privileged function is listed in `PARAMETERS.md` with its bound
    and delay. If it is not in that table, it must not exist.
12. **Keep the hook thin.** All accounting lives in the vault and libraries. The hook stores only
    what it needs for O(1) callbacks.

---

## 9. Core mental model (keep this in your head while coding)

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
                                         depositors ────────┘   │   └──────── keepers (settle, policy rebalance)
                                                          curator (rebalance, bond, policy)
```

**Lifecycle of one period**

1. Period `N` is open. The curator may rebalance (bounded). Swaps earn fees for both positions.
2. `block.timestamp ≥ periodEnd`. The **first swap** after that triggers the hook's `beforeSwap`,
   which calls `vault.onBoundary()` → the vault **freezes period-N quantities** (liquidity, ranges,
   idle balances, uncollected fees from fee growth) and tries (non-reverting) to read the oracle.
   If no swap happens, `settlePeriod()` freezes the quantities itself.
3. Between the freeze and settlement the period is **Closing**: curator rebalances are blocked.
4. Anyone calls `settlePeriod()`:
   grade → escrow / bond → waterfall → withdrawals → deposits → benchmark re-centre →
   idle redeploy → open period `N+1`.

Details: `docs/SPEC.md §5–§8`.

The current reduced build has no keeper-rebalance, pause, timelocked parameter or reference-pool change,
or oracle-free degraded-settlement path. Requests are accepted only while the period is `Open`. The
reference pool is fixed at vault construction; see ADR-035 and `docs/SECURITY.md`.

---

## 10. How to work on a task

1. Find the milestone in `docs/ROADMAP.md`. Work on exactly one milestone at a time, in order.
2. Re-read the spec sections the milestone cites. Re-read `SECURITY.md` threats it touches.
3. Write or update the **tests first** for the behaviour you are about to implement (unit + revert
   paths). For math, write the worked examples from `ACCOUNTING.md` as tests before the library.
4. Implement in the smallest coherent commits.
5. Run `make fmt build test snapshot-check`. Fix everything.
6. Update docs if anything changed (and an ADR if behaviour changed).
7. Tick the milestone's acceptance criteria in `ROADMAP.md` only when *every* one is met.

**When unsure:** prefer the more restrictive behaviour, write the question into
`docs/DECISIONS.md` under "Open questions", and continue with the restrictive choice.

---

## 11. Things that will bite you (read before touching v4)

- **Hooks are not called for the hook's own actions** (`Hooks.noSelfCall`). Our liquidity is added
  by the *vault*, not the hook, so `beforeAddLiquidity` *is* invoked with `sender == vault` — gate on
  that. Do not move position ownership into the hook without re-reading `V4_INTEGRATION.md §4`.
- `modifyLiquidity` with `liquidityDelta == 0` on an **empty** position reverts
  (`CannotUpdateEmptyPosition`). Guard every "poke".
- `modifyLiquidity` returns `(callerDelta, feesAccrued)` where `callerDelta` **already includes**
  fees. Do not double-count.
- Every unlock must end with all currency deltas at zero. Use ERC-6909 `mint`/`burn` to park value
  inside the PoolManager instead of moving ERC-20s.
- The vault holds almost all liquidity in the curated pool. **The vault must never swap in its own
  pool during a rebalance** (it just removed the liquidity it would trade against). Rebalance swaps
  route through a configured **reference pool** inside the same unlock. See `SPEC.md §7.3`.
- Hook address low 14 bits encode permissions. Mine the CREATE2 salt; never hand-edit flags.
- `donate()` would credit the benchmark position and corrupt grading → `beforeDonate` reverts.

---

## 12. Definition of done (project level)

- All milestones M0–M9 in `ROADMAP.md` accepted.
- `make test` green, invariant suites at ≥ 256 runs × 500 depth with zero failures.
- Coverage gates met (`TESTING.md §8`).
- Deployed and verified on Unichain Sepolia; addresses recorded in `docs/DEPLOYMENT.md`.
- The three demo scenarios in `DEMO.md` reproducible from one command on anvil and executed on
  Sepolia with transaction hashes recorded.
- `README.md` explains the why before the what, and links every claim to code or evidence.
