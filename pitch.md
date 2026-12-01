# Holdfast — Pitch Content (`pitch.md`)

> **What this is:** the complete written slide content (the spoken script and transitions are in [`pitch-script.md`](pitch-script.md)) for a 13-slide hackathon pitch. It is *not* the deck. Every number below was taken from this repository, from a test run on 2026-12-01, or from a cited external source.
> **Track:** Uniswap hackathon — *Curated Liquidity: Active Management & Curation*.
> **Target length:** 6 min 30 s (inside the 5–7 min window). The hackathon time limit was not stated in the repo, so check it. Section "Time budget" below shows where to cut if the limit is shorter.
> **Judging lens:** *"How clearly does the team communicate the problem, the solution, and the technical implementation? Judges reward presentations that explain the why before the what, use clear visuals, and keep within the time limit."* Slides 2–5 carry the why, slides 6–8 the how, and the remaining slides prove and extend it.

---

## 0. Read this first: honesty rules for the pitch

Judges include protocol engineers. One overclaim costs more than any strong slide earns. These are the facts you must not blur.

| Topic | What is actually true | Say this |
|---|---|---|
| Deployment | Live on **Unichain Sepolia (testnet)** with **mock tokens and a mock oracle**. Not audited. | "Deployed and exercised on testnet." Never "live on mainnet". |
| The "$13.08 / −$3.19 / +$3.05" replay | `docs/REPLAY.md` and the README say these are **project-provided, unverified, not reproducible** from the repo. `make replay` is a stub. `analysis/` is empty. | **Do not use as the headline fact.** If shown, label it "illustrative, project-provided, not yet reproduced." This pitch leads with verifiable evidence instead. |
| Scenario results on Sepolia | Real transactions, but a single owner key plays depositor, trader and oracle. The price is moved by the demo's own swaps and a mock oracle. | "Executed on-chain to show the mechanism", not "performance". |
| Withdrawal liveness | **Not met.** There is no oracle-free degraded-settlement path, so an oracle outage can delay queued withdrawals (SECURITY T-13: open finding). | State it on the roadmap slide. Do not claim "funds can never be trapped". |
| Missing features | No keeper rebalance, no pause, no timelocked params or oracle change, no TVL cap, no `sweepUnaccounted`, no production oracle adapter, no dashboard (`app/` is empty), no fork tests (`test/fork/` is empty). | Put them on the roadmap as not built. |
| Market numbers | Holdfast has no users or TVL. Market figures describe the *category*, not Holdfast traction. | Never imply Holdfast captures any of them. |

---

## 1. Research summary

### 1.1 What the repository actually contains (verified by reading it)

- **Six deployed contract types plus a token:** `HoldfastHook`, `HoldfastVault`, `HoldfastFlows`, `HoldfastSettlement`, `HoldfastCurator`, `HoldfastLens`, and `TrancheToken` (×2 instances). Plus `MockPriceOracle` (demo only).
- **Seven pure libraries:** `PriceMath`, `PositionValuation`, `RangeLib`, `Grading`, `Waterfall`, `EpochMath`, `BpsMath` (+ `ParamBounds`, `PoolReader` helpers).
- **Docs:** 16 specification files. `SPEC`, `ACCOUNTING`, `ARCHITECTURE`, `PARAMETERS`, `SECURITY` etc. are normative, plus a 757-line ADR log.
- **Scripts:** `Deploy`, `MineHookSalt`, `Demo` (in-process), `DemoLive` + `demo-live.sh` (on-chain), `Verify`, `Keeper`.
- **Not present:** `app/` dashboard, `analysis/` replay, `test/fork/` tests. All three directories are empty.
- **Toolchain:** Foundry, Solidity 0.8.26 exact, EVM cancun, `via_ir`. Built on v4-core, v4-periphery, OpenZeppelin `uniswap-hooks` `BaseHook`.

### 1.2 Test run (executed 2026-12-01, `forge test`, default profile)

| Metric | Result |
|---|---|
| Test suites (contracts that contain tests) | **45** |
| Individual tests | **578 passed, 0 failed, 0 skipped** |
| Layout | 24 unit files, 5 integration files, 8 security files (one per threat), 3 invariant files |
| Invariant tests inside the 578 | 25 `invariant_*` functions across 4 invariant suites. Each is run with random handler sequences. |
| Fuzz runs | 256 per fuzz test (default profile) |
| Invariant depth in *this* run | Default profile (32 runs × 100 depth). The repo's CI profile specifies **256 × 500** (`make test-invariant`), which was **not** run for this document. |

Caveats on the numbers:
- The README says "574 … tests"; the run today gives 578. Use **578** (counted today) and say "578 passing tests across 45 suites."
- "Suites" means test *contracts*. There are about 40 test files, but a file can hold more than one suite (e.g. `HoldfastHook.t.sol` holds the hook test contract and a fuzz contract).
- `lcov.info` in the repo dates from 2026-11-26. The coverage gate (`script/ci/coverage_gate.sh`: libraries 100% line, Vault/Hook ≥95% line, overall branch ≥90%) reported OK against that stale file. **Re-run `make coverage` before quoting any percentage.** This pitch gives no coverage percentage.
- `docs/ROADMAP.md` has M8 (hardening) unticked, and the README notes full invariant/threat coverage is incomplete. The test slide says so.

### 1.3 Design guidance used

- **Emil Kowalski's design-engineering skill is not installed** in this environment (no matching skill under `~/.claude/skills` or the plugin store). I did not fake it. The visual direction instead follows the installed `dataviz` and `artifact-design` guidance and general principles Emil Kowalski is known for: restraint, one idea per screen, purposeful motion, and craft in small details. If you have the skill, run it over the Visual Direction blocks.
- **Principles applied:** one claim per slide; headline states the takeaway; hierarchy through size and weight, not decoration; at most 3 colours with a fixed semantic meaning (see §3); numbers always carry units; diagrams show the real mechanism; no more than ~35 words of body text per slide, with depth moved to speaker notes; light/dark parity.

---

## 2. Narrative spine and time budget

`WHY IT MATTERS → WHAT'S BROKEN → WHY EXISTING FIXES FAIL → SOLUTION → HOW IT WORKS → HOW WE BUILT IT → PROOF → MARKET → ECONOMICS → IMPACT`

| # | Slide | Time | Cumulative |
|---|---|---|---|
| 1 | Introduction | 0:15 | 0:15 |
| 2 | Overview | 0:25 | 0:40 |
| 3 | Problem | 0:50 | 1:30 |
| 4 | Solution | 0:35 | 2:05 |
| 5 | How it works | 0:50 | 2:55 |
| 6 | Technical implementation | 0:45 | 3:40 |
| 7 | Test coverage and proof | 0:40 | 4:20 |
| 8 | Architecture | 0:40 | 5:00 |
| 9 | Market | 0:25 | 5:25 |
| 10 | Economics | 0:35 | 6:00 |
| 11 | Impact | 0:15 | 6:15 |
| 12 | Roadmap | 0:25 | 6:40 |
| 13 | Closing | 0:15 | 6:55 |

That totals 6:55, near the top of the window. **If the limit is 5 minutes:** drop slide 2 (fold its one line into slide 1), merge slides 9 and 11 into one 20-second slide, and shorten 8. **If it is 7 minutes flat**, rehearse to 6:30 so you have margin. Practise with a timer; do not read the notes verbatim.

---

## Slide 1 — Project Introduction

**Purpose**
Name the project, state the promise in one line, and anchor the hackathon track. Set the frame: this is about *accountability*.

**Headline**
**Holdfast**

**Slide Content**
- Tagline: **Curators are paid only for beating the position they were handed.**
- Subtitle: A curated liquidity protocol for Uniswap v4.
- Footer chips: *Track: Curated Liquidity — Active Management & Curation* · *Live on Unichain Sepolia* · *Samuel Owen*

**Visual Direction**
Mostly empty. Wordmark large, tagline underneath in a lighter weight. One small motif to the side: two thin horizontal bars of slightly different length (vault vs. benchmark), a quiet hint of the core idea. No gradients, no stock imagery. Footer chips small and muted. Hold this slide for no more than 15 seconds.

**Estimated Speaking Time**
0:15

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 2 — Project Overview

**Purpose**
Give non-technical judges the entire product in one picture before any problem detail. After this slide they can follow everything else.

**Headline**
**Grade the manager against doing nothing, then pay only for the difference.**

**Slide Content**
Three short statements:
1. **A curated pool.** Only the Holdfast vault can add liquidity to one Uniswap v4 pool.
2. **A benchmark inside it.** A dust-sized position the curator can't touch earns real fees from the same swaps.
3. **A grade every period.** Beat the benchmark and earn a fee on the excess. Lose to it and your escrow, then your bond, pays depositors.

Value proposition line: *Skill risk goes to the curator. Market risk goes to the depositors, in the order they choose.*

**Visual Direction**
One horizontal timeline of a single period: a thick bar labelled "Vault position (~99.9% of capital)" above a thin bar labelled "Benchmark (~0.1%)". At the end, an arrow to a single number "grade". Beneath, two small outcome chips: green "grade > 0 → fee on the excess", red "grade < 0 → escrow, then bond pays". This is the first appearance of the colour code (§3). Keep it a diagram, not a paragraph.

**Estimated Speaking Time**
0:25

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 3 — Problem Statement

**Purpose**
Establish why this matters. Lead with a claim every judge can verify by reasoning, back it with external evidence of the category's size and difficulty, and end with the three structural failures. This is the most heavily weighted slide.

**Headline**
**Managed liquidity pays the manager for activity, whoever it costs.**

**Slide Content**
*Evidence strip (top, three tiles):*
- **10–20% of fees** — typical manager fee on managed concentrated-liquidity vaults, charged on *gross fees*, win or lose. *(Source: cryptotakeprofit, cited in docs/PRODUCT.md; a secondary source, see §Source References.)*
- **49.5% of Uniswap v3 LPs** had negative returns vs. holding, in a Nov 2021 study of 17 pools. *(Topaz Blue/Bancor report; funded by Bancor, a competing AMM; see caveat.)*
- **$2.2B** total Uniswap TVL across v2/v3/v4 per Blockworks; v4 about a third of it. *(The size of what needs managing.)*

*Three failures (below):*
1. **Concentrated liquidity needs constant management.** Leave your range and you earn nothing and hold one asset.
2. **The fee can't tell skill from churn.** A 15% fee on gross fees pays most to the most active rule, even when its re-centring loses money.
3. **All depositors carry the same risk.** A loss caused by the manager and a loss caused by the market land on you identically.

**Visual Direction**
Top third: the three big numbers as large type with tiny captions and a source line under each. Bottom two thirds: a three-column layout, each column an icon-free numbered heading plus one sentence. Use the *negative* colour sparingly, only on the "same risk" collision: a small diagram showing two arrows, "manager error" and "market move", both pointing into one box "you". Put the small print "Study funded by a competing AMM" on the Bancor tile; honesty here earns trust.

**Estimated Speaking Time**
0:50

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 4 — Solution

**Purpose**
Answer the problem point by point: three mechanisms, each mapped to a failure on slide 3. Show *why the approach is valuable*, not just what it is.

**Headline**
**Three mechanisms, each answering one failure.**

**Slide Content**
| Failure | Holdfast mechanism | Enforced by |
|---|---|---|
| Fee can't tell skill from churn | **In-pool benchmark.** A real position, same pool, same swaps, range set by oracle + immutable width. The curator never picks it. | Salt-separated positions; oracle-centred re-centre each settlement |
| Manager keeps the upside, not the downside | **Pay for the excess, with skin in the game.** Fee only if `grade > 0`; escrowed one period; **bond** covers shortfalls. | Escrow + bond books, claw-back |
| Everyone carries the same risk | **Two tranches.** StableLP: fixed target first, losses last. ActiveLP: all excess gains, losses first. | Deterministic waterfall |

Formula (single line): `grade = vaultValueEnd − vaultValueStart × (benchmarkValueEnd ÷ benchmarkValueStart)`

**Visual Direction**
A three-row table that reads left to right as cause → answer → mechanism. Highlight the formula in a monospace block at the bottom, large enough to read from the back of the room. Below it, a tiny two-line "who pays" legend: skill loss → curator escrow then bond; market loss → ActiveLP then StableLP. Use the colour code consistently.

**Estimated Speaking Time**
0:35

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 5 — How It Works

**Purpose**
Walk through one period end to end, from both the user's and the protocol's side, so the mechanism feels concrete.

**Headline**
**One period: open, freeze, settle, repeat.**

**Slide Content**
Five steps:
1. **Deposit.** A depositor requests a deposit into StableLP or ActiveLP (accepted while the period is Open). Requests batch into an epoch.
2. **Curate.** During the period the curator may call `rebalance(lower, upper)`: a range and nothing else. Swaps earn fees for vault and benchmark alike.
3. **Freeze.** Once the period ends, the first swap triggers the hook, which freezes the period's quantities *before that swap's own fees land*. If nobody swaps, `settlePeriod()` freezes them itself.
4. **Grade and settle.** Anyone calls `settlePeriod()`: grade → escrow/bond → tranche waterfall → withdrawals → deposits → benchmark re-centre → open the next period.
5. **Claim.** Depositors claim tranche shares or in-kind withdrawals at the post-waterfall price.

Demo defaults: performance fee 20%, StableLP target 5%/yr, min bond 2%, min ActiveLP ratio 20%.

**Visual Direction**
A horizontal five-node flow with the period state machine drawn under it: `Open → Closing → Open (N+1)`. Mark who acts at each step with a small label (depositor / curator / swapper / anyone / depositor). Highlight step 3 (the freeze) with the accent colour, because it is the most non-obvious design choice. Keep text to a verb and a clause per node.

**Estimated Speaking Time**
0:50

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 6 — Technical Implementation

**Purpose**
Show real engineering depth: which v4 primitives are load-bearing and which design decisions were non-obvious. Tailored to engineers, kept legible for everyone else.

**Headline**
**Built on v4 primitives, not around them.**

**Slide Content**
*v4 primitives used (what each does for Holdfast):*
| Primitive | Use |
|---|---|
| `beforeAddLiquidity` | Rejects every sender but the vault → the pool is curated |
| `beforeDonate` | Always reverts → the benchmark can't be gifted fees |
| Position `salt` | Vault and benchmark share an owner, pool and fee growth |
| `beforeSwap` | First swap after the boundary freezes the period |
| `afterSwap` | O(1) time-in-range tracking |
| Flash accounting | Rebalance = remove → reference-pool swap → add → net settle, one unlock |
| ERC-6909 | Idle balances, queues, escrow, bond held as claims inside the PoolManager |
| `BeforeSwapDelta` | **Deliberately unused**: Holdfast never alters swap pricing |

*Engineering decisions:*
- Swaps can never be bricked by Holdfast: the hook uses bounded, constant-time work, caps oracle read gas at 30k, and bounds the boundary call at 450k gas (the one exception, `InsufficientGasForBoundary`, depends only on gas the swapper supplied).
- Hook address low bits encode permissions → CREATE2 salt mined in `MineHookSalt`.
- Rebalance swaps go through a separate **reference pool**: the vault holds almost all liquidity in its own pool and must not trade against itself.
- Solidity 0.8.26, via_ir, custom errors only, explicit rounding direction on every division, ActiveLP absorbs rounding dust so `S + J + E == A` holds exactly.

**Visual Direction**
Left two thirds: the primitives table, with the first column in monospace. Right third: three "decision" callouts, each a bold phrase and one line. Emphasise `salt` and `beforeSwap` freeze rows with a subtle highlight; they are the unique ideas. A small badge "BeforeSwapDelta: unused on purpose" in a neutral tone shows restraint.

**Estimated Speaking Time**
0:45

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 7 — Test Coverage and Implementation Proof

**Purpose**
Convert the technical claims into verifiable evidence, with honest scoping. Show the test counts, what categories prove which promises, and the on-chain run.

**Headline**
**578 passing tests across 45 suites. 0 failing.**

**Slide Content**
| Category | Files | What it proves |
|---|---|---|
| Unit (libraries + contracts) | 24 | Every accounting formula; the six worked examples in `ACCOUNTING.md` run verbatim as `AccountingExamplesTest` |
| Integration (real PoolManager) | 5 | Bond, escrow, flows, rebalance, multi-period gaps |
| Security (one per threat) | 8 | T-01 external liquidity, T-02 donation, T-10 bond escape, T-11 escrow escape, T-12 swap DoS, T-20 gas griefing, T-21 benchmark starvation, T-22 curator-book desync |
| Invariant (random handler sequences) | 3 files / 4 suites | Ledger reconciles; only the vault ever holds liquidity; donations never succeed; swaps never revert; curator books reconcile with the vault |

Plus: fuzz tests at 256 runs; per-function gas snapshots committed; a mutation check noted in the repo (removing the curator re-validation made 4+1 tests fail).

On-chain proof: **13 contracts, Sourcify full match** on Unichain Sepolia; **three scenarios settled on-chain** over real 600-second periods.

Honest footer: *Fork tests, a replay harness, and full threat/invariant coverage (milestone M8) are not done.*

**Visual Direction**
Hero: the real terminal output of the test run as a screenshot with the totals visible (see capture instructions below). Beside it, a four-row category table as above. Put "578 / 45 / 0" as three large figures on the left. Keep the footer in a muted, small but legible style: do not hide it.

**Screenshot evidence to capture (do not fabricate):**
1. Run `forge test --summary` in the repo root and capture the **bottom of the output**: the summary table showing suites and the final totals. The suite table must show `HoldfastVaultTest`, `HoldfastHookTest`, `EpochMathTest`, the `T01…T22` suites and the invariant suites, with Failed = 0. *If the tall table doesn't fit, crop to the T-xx and Invariant rows and add a second screenshot with the last "Suite result" lines.*
2. Run `forge test --match-contract HoldfastInvariants -vv` and capture the `[PASS] invariant_donationsNeverSucceed`, `invariant_swapsNeverRevert` and `invariant_I03_noForeignAddSucceeded` lines.
3. Open one Sepolia scenario transaction on the explorer (Scenario B settle, `0x7701d55e…`, link in §Source References) and capture the transaction page and event logs.
4. Before presenting, **re-run `make test-invariant`** (256 runs × 500 depth) and, if you want to cite it, capture that too. This document did not run it.

**Estimated Speaking Time**
0:40

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 8 — System Architecture & Schematic Design

**Purpose**
Show the real contract topology, custody boundaries and call flows, so engineers see a coherent, auditable design.

**Headline**
**One vault, one pool, one curator, with custody and computation kept apart.**

**Slide Content**

Diagram A is the main slide visual: components, custody and who calls whom. It is drawn from the contracts in `src/` (call sites: `HoldfastVault.sol` `settlePeriod`/`rebalance`/`onBoundary`, `HoldfastHook.sol` `beforeSwap`, `HoldfastFlows.sol` `requestDeposit`).

**Diagram A: components and custody**

```mermaid
flowchart TB
    subgraph USERS["Actors"]
        DEP["Depositors<br/>StableLP or ActiveLP"]
        CUR["Curator<br/>range and bond only"]
        KEEP["Anyone / keeper<br/>settlePeriod"]
        TRD["Traders"]
    end

    subgraph HF["Holdfast contracts"]
        FLOWS["HoldfastFlows<br/>epoch requests, share pricing,<br/>waterfall, claims<br/>mints hfSTABLE / hfACTIVE<br/>NON-CUSTODIAL"]
        CBOOK["HoldfastCurator<br/>bond, escrow, policy,<br/>withdrawal timer<br/>NON-CUSTODIAL"]
        VAULT["HoldfastVault<br/>sole custodian and position owner<br/>rebalance, settlePeriod, unlockCallback<br/>re-checks S + J + E = A"]
        SETTLE["HoldfastSettlement<br/>stateless engine<br/>grade, cover, plans, reconcile<br/>reads vault via extsload"]
        LENS["HoldfastLens<br/>stateless views"]
        HOOK["HoldfastHook<br/>gate adds, reject donate,<br/>boundary trigger, range tracking"]
    end

    ORACLE["IPriceOracle<br/>MockPriceOracle in this build"]

    subgraph PM["Uniswap v4 PoolManager (singleton)"]
        subgraph POOL["Curated pool, hooks = HoldfastHook"]
            VP["Vault position<br/>salt 1, curator range<br/>about 99.9% of capital"]
            BP["Benchmark position<br/>salt 2, oracle-centred, fixed width<br/>about 0.1% of capital"]
        end
        CLAIMS["ERC-6909 claims owned by Vault<br/>idle, pending deposits, payouts,<br/>escrow payable, refunds, bond"]
        REF["Reference pool<br/>rebalance and benchmark swaps<br/>fixed at construction"]
    end

    DEP -->|requestDeposit / requestWithdraw / claim| FLOWS
    CUR -->|rebalance lower, upper| VAULT
    CUR -->|postBond / policy| CBOOK
    KEEP -->|settlePeriod| VAULT
    TRD -->|swap| HOOK
    HOOK -->|first swap after periodEnd: onBoundary| VAULT
    VAULT -->|setActiveRange / setPeriod| HOOK
    FLOWS -->|pullDeposit / recordPayout| VAULT
    VAULT -->|settleEpoch / mintSeed| FLOWS
    VAULT -->|authorizeRebalance / recordSettlement / reconciles| CBOOK
    VAULT -->|gradeFromVault / plan*FromVault / reconcile| SETTLE
    LENS -.->|extsload reads| VAULT
    ORACLE -->|latestSqrtPrice, gas-capped read| VAULT
    VAULT ==>|modifyLiquidity, mint, burn| POOL
    VAULT ==>|holds| CLAIMS
    VAULT -->|swap inside same unlock| REF
    HOOK -.->|beforeAddLiquidity: vault only<br/>beforeDonate: always reverts| POOL
```

*How to read it:* thick arrows are the only paths that move value (all of them originate in the vault). Thin arrows carry requests, numbers or bookkeeping. Dotted arrows are read-only or gating. The two "NON-CUSTODIAL" books and the stateless engine never hold tokens; the vault moves assets and then re-validates the books before any change commits.

**Diagram B: one settlement, in order (use as a build-up or a second slide beat)**

```mermaid
sequenceDiagram
    autonumber
    participant T as Trader
    participant H as HoldfastHook
    participant V as HoldfastVault
    participant S as HoldfastSettlement
    participant F as HoldfastFlows
    participant C as HoldfastCurator
    participant P as PoolManager
    participant R as Reference pool

    T->>H: swap (period has ended)
    H->>V: onBoundary() with gas cap
    V->>P: read pool state via extsload
    Note over V: freeze liquidity, ranges, idle,<br/>uncollected fees BEFORE this swap's fees land
    Note over V: anyone now calls settlePeriod()
    V->>S: planSettleFromVault(price), gradeFromVault(price)
    S-->>V: new benchmark range, grade, fee, cover
    V->>F: settleEpoch(price, D1, vest, A1 + cover)
    F-->>V: waterfall result, fill ratio, withdraw amount
    V->>P: unlock: remove liquidity, pay withdrawals in kind
    V->>R: benchmark re-centre swap, oracle-bounded
    V->>P: re-add vault and benchmark liquidity
    V->>F: recordPayout
    V->>C: recordSettlement (escrow accrue or claw, bond cover)
    Note over V: open period N+1, then revert unless<br/>S + J + E == A and books reconcile
```

**Key facts to put on the slide, next to the diagram**
- **One vault, one pool, one curator.** Scale by deploying more instances.
- **Custody lives in exactly one place:** two liquidity positions and ERC-6909 claims owned by the vault. No ERC-20 balances sit in the vault between transactions.
- **Why the split into five contracts:** the vault is at 24,563 B of the 24,576 B EIP-170 limit (13 B margin), which forced settlement maths, epoch logic and curator books into separate contracts (ADR-031a, ADR-034, ADR-035). This makes the design less upgradeable-by-accident too: the engine, curator book and flows book are immutable, with no setters.
- **Trust boundary:** the settlement engine is trusted for *numbers*, never for *custody*.

**Visual Direction**
Use Diagram A as the slide; redraw it in your own style, do not paste the raw Mermaid render. Layout: PoolManager as a wide container across the lower half holding the two positions side by side, the claims strip, and the reference pool as a dashed neighbour. Hook and Vault sit directly above it, with the Vault in the centre and slightly larger. Flows, Curator and Settlement sit left, right and above the Vault with a small "no custody" tag. The oracle is a small box at the far right. Actors sit along the top. Use a single accent for value-moving arrows and grey for the rest. Number the settlement arrows 1 to 4 and use Diagram B as a build-up (reveal the sequence on click) rather than showing it at once, or keep it as a backup slide. Omit the Lens on the slide, or show it small. Keep every label to one short line; the rest is in the script.

**Estimated Speaking Time**
0:40

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 9 — Market Opportunity

**Purpose**
Define the real, adjacent market without inflating it. Name the first buyer, size the category with sourced figures, and state assumptions.

**Headline**
**The first buyer already pays for liquidity management. We change what they pay for.**

**Slide Content**
- **Category size (sourced):** Uniswap total TVL ≈ **$2.2B**, v4 ≈ **33.5%** (≈ $0.74B) per Blockworks dashboard primer; DefiLlama's v4 page showed **$642M–$809M** across captured snapshots. The sources disagree by capture date. *Check the live DefiLlama figure before presenting.*
- **v4 activity:** about **$355B** cumulative v4 volume per a June 2026 DefiLlama-based guide (~$70B on Unichain). *(Secondary source, so verify.)*
- **Who buys first:** token teams and protocols that already pay managers for liquidity, plus depositors who want a manager with a bond.
- **Why now:** v4 hooks let the benchmark live inside the pool; this was not buildable on v3.
- **Assumption (ours, not data):** if managed liquidity is a meaningful share of this TVL, the addressable pool is a fraction of it. **We do not claim a TAM**, and Holdfast has no users or TVL today.

**Visual Direction**
Three nested numbers, not an inflated funnel: Uniswap TVL → v4 TVL → "managed concentrated liquidity (unquantified)". Show the last as an outlined empty bubble labelled "not measured" with the explanation. Right side: a small "first buyer" card (token team / protocol) with a one-line need. Cite sources in small type under each number. Honesty is the visual statement.

**Estimated Speaking Time**
0:25

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 10 — Economic Model & Economics

**Purpose**
Show the incentive design and who gets paid when, with the real parameters and a worked example. Be explicit about what is a demo default.

**Headline**
**The curator earns only on excess, and risks their own money to do it.**

**Slide Content**
*Who earns, who pays (demo defaults, bounded in `PARAMETERS.md`):*
| Flow | Rule | Default (bound) |
|---|---|---|
| Curator performance fee | % of `grade` only when `grade > 0`, escrowed, vests one period later | 20% (0–30%) |
| StableLP target | Paid first, from period gains only, pro-rated by time | 5%/yr (0–20%) |
| ActiveLP | All gains above StableLP target; first loss | residual |
| Curator bond | Minimum share of vault value; withdrawals wait a maturity delay | 2% (0.5–20%) |
| Skill loss | Escrow clawed back, then bond | — |
| Min ActiveLP ratio | Needed for StableLP deposits, so first-loss cover exists | 20% (10–50%) |

*Worked example, from the spec (ACCOUNTING Example 1 / test `test_example1_…`):* StableLP 800, ActiveLP 200, bond 30. Vault +0.6%, benchmark +1%. Grade = **−3.99** → bond pays 3.99 (30 → 26.01). Market was up, so the tranches still gain; StableLP gets its 0.40 coupon, ActiveLP the rest.

*On-chain:* Scenario B on Sepolia: grade **−34.24**, escrow clawed back (0.00719), bond pays the rest (**100 → 65.77**).

*Revenue note:* the protocol itself takes no fee in the code described; the curator's performance fee is the only fee. No token, no emissions (explicit non-goals).

**Visual Direction**
A simple "waterfall of value" diagram: left, a single period's result splits into a curator fee (green) or cover (red), then StableLP coupon, then ActiveLP residual. Under it, the worked example as three big numbers: `grade −3.99`, `bond 30 → 26.01`, `S +0.40`. Use a small bar chart for Scenario B showing bond 100 → 65.77. Tag every chart "demo parameters" and "testnet".

**Estimated Speaking Time**
0:35

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 11 — Impact, Scalability & Ecosystem Value

**Purpose**
State the benefit to each stakeholder and how it scales, plus the honest limits.

**Headline**
**A standard baseline for every managed pool.**

**Slide Content**
- **Depositors:** pay on excess only; compensated from a bond when the curator loses; choose their risk.
- **Curators:** a verifiable, in-pool track record nobody can fabricate. Skilled curators get paid; price-chasers don't.
- **Protocols / token teams:** liquidity management with outcome-based pay.
- **Uniswap ecosystem:** a reusable benchmark pattern for v4 hooks; comparable managers across pools.
- **Scales horizontally:** one vault = one pool = one curator; more pools means more instances (a factory is future work).
- **Limits (stated):** bond must be large relative to AUM; trader benefit is indirect and not claimed; single curator per vault.

**Visual Direction**
A four-quadrant stakeholder grid (depositors, curators, protocols, ecosystem), each with one line. A small "limits" strip under it in a muted tone. No stock icons.

**Estimated Speaking Time**
0:15

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 12 — Roadmap & Next Steps

**Purpose**
Show the honest status: what's done, what's partial, what's planned. Credible gaps build trust.

**Headline**
**Core loop proven on testnet. Production hardening is next.**

**Slide Content**
| Status | Item |
|---|---|
| **Done** | Math libraries (M1) · curated pool, hook, vault (M2) · periods and freeze (M3) · escrow and bond (M4) · Unichain Sepolia deployment, 13 contracts source-matched · 3 scenarios executed on-chain |
| **Reduced / partial** | Tranches and waterfall (M5) · epoch flows (M6) · curator rebalance (M7), each built in reduced form per ADR-035 |
| **Not built (next)** | Oracle-free degraded settlement so withdrawals can't be delayed by an oracle outage (**top priority; open finding T-13**) · production oracle adapter · keeper rebalance · pause and timelocked params · TVL cap · fork tests · reproducible replay and dashboard · external audit |
| **Later** | Multi-curator factory · additional chains |

**Visual Direction**
A horizontal progress strip with three zones (Done / Partial / Next), each as a column of short labels. Highlight the single top priority item in the accent colour. A date-free design; do not invent dates or funding asks. Include the repo link and deployment explorer link at the bottom.

**Estimated Speaking Time**
0:25

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## Slide 13 — Closing

**Purpose**
Leave one memorable argument and a clear next action.

**Headline**
**Don't pay for activity. Pay for the difference.**

**Slide Content**
- One line: *Every loss has an owner: skill to the curator, market to the tranches.*
- Links: repo · Unichain Sepolia vault address · contact.
- Optional last line: *Holdfast: liquidity management with something at stake.*

**Visual Direction**
Return to the opening slide's minimal style. The headline large, centred. Reuse the two-bar motif from slide 1, now with a small gap labelled "grade" between them. Links small at the bottom. Nothing else.

**Estimated Speaking Time**
0:15

*Script and transition: see [`pitch-script.md`](pitch-script.md).*

---

## 3. Global visual system (apply across all slides)

- **Colour semantics (fixed):** one neutral ramp; **green** = positive grade / fee earned; **amber** = escrow / pending; **red** = skill loss / bond slashed; **blue** = StableLP; **violet** = ActiveLP. Check contrast in light and dark. Never use red/green as the only distinguishing cue.
- **Type:** one sans family for text, one monospace for code, formulas and addresses. Headline ≥ 40 pt, body ≥ 20 pt, source lines ≥ 12 pt. Maximum ~35 words of body text per slide.
- **Numbers:** always with units (`bps`, `%`, `ticks`, `quote tokens`). Label testnet/demo values on the chart itself.
- **Motion:** if you animate, make it purposeful: reveal the period timeline step by step on slides 2 and 5; otherwise keep slides static. No decorative animation.
- **Charts:** keep to two: the Scenario B bond bar (slide 10) and nothing more unless real data exists. Do not chart unverified replay data.

---

## Final Verification Checklist

Facts, figures and claims that still need manual verification before presenting:

- [ ] **Test counts:** re-run `forge test --summary` just before the pitch. Today: 45 suites, 578 passed, 0 failed. Confirm no changes since.
- [ ] **Invariant strength:** the 578 run used the default invariant profile (32 × 100). Run `make test-invariant` (256 × 500) if you want to claim that depth.
- [ ] **Coverage:** `lcov.info` is stale (2026-11-26). Run `make coverage` before quoting any percentage; this document quotes none.
- [ ] **`make fmt build test snapshot-check`**: not run here beyond `forge test`. Confirm it passes.
- [ ] **Contract size claim** (vault 24,563 B / 13 B margin): run `make build` (`forge build --sizes`) and confirm.
- [ ] **Sepolia transactions:** open each hash in the explorer and confirm status, event logs and the figures quoted (Scenario A grade +0.0359e18; B grade −34.24e18, bond 100 → 65.77; C StableLP paid in kind).
- [ ] **Sourcify matches:** confirm all 13 still show "full match"; the Blockscout verification was never confirmed (README).
- [ ] **Market numbers:** re-read live DefiLlama Uniswap v4 TVL and volume (sources disagree by capture date); confirm the Blockworks $2.2B / 33.5% split and its date.
- [ ] **"10–20% manager fee":** the source is a secondary blog (cryptotakeprofit); consider replacing with a primary source, e.g. a vault provider's published fee schedule.
- [ ] **Bancor/Topaz 49.5%:** a 2021 snapshot of 17 v3 pools, funded by a competing AMM. Keep the caveat on the slide or drop the figure.
- [ ] **Hackathon time limit and track wording:** not stated in the repo; confirm.
- [ ] **Team name, contact, repo URL, demo video:** not in the repo; fill in.
- [ ] **"Holdfast" metaphor line** on slide 1 is ours, not from the docs. Keep or cut.
- [ ] **Replay claim ($13.08 / −$3.19 / +$3.05; 85% shortfall recovery):** unverified. Do not present as evidence unless reproduced.

---

## Source References

External sources used (accessed 2026-12-01 via web search; confirm the page content yourself before citing):

1. **Topaz Blue / Bancor report on Uniswap v3 LP returns** — Nov 2021, via coverage: Cointelegraph "Half of Uniswap v3 liquidity providers are losing money" https://cointelegraph.com/news/half-of-uniswap-v3-liquidity-providers-are-losing-money-new-research · Nasdaq https://www.nasdaq.com/articles/half-of-uniswap-liquidity-providers-are-losing-money. *Relevance:* scale of LP underperformance. *Caveat:* sponsored by Bancor; single snapshot; the academic counterpoint (Loesch et al., arXiv 2111.09192, https://arxiv.org/pdf/2111.09192; and https://arxiv.org/pdf/2205.08904) says profitability depends on strategy.
2. **Blockworks, Uniswap data dashboard primer** — https://blockworks.com/insights/uniswap-data-dashboard-primer. *Relevance:* total Uniswap TVL ≈ $2.2B, v4 ≈ 33.5%. Publication date not captured; verify.
3. **DefiLlama, Uniswap v4** — https://defillama.com/protocol/uniswap-v4. *Relevance:* v4 TVL ($642M–$809M in cached snapshots). Live value changes daily.
4. **Datawallet, "Uniswap V4 explained"** (June 2026, citing DefiLlama) — https://www.datawallet.com/fr/crypto/uniswap-v4-explained. *Relevance:* ~$355B cumulative v4 volume; ~$70B on Unichain. Secondary source.
5. **Gauntlet, Uniswap ALM analysis** (prepared for the Uniswap Foundation) — https://www.gauntlet.xyz/resources/uniswap-alm-analysis. *Relevance:* context on ALM performance; headline figures were not retrieved, so none are quoted.
6. **CrocSwap, benchmarking automated liquidity vault strategies** — https://crocswap.medium.com/benchmarking-the-performance-of-automated-liquidity-vault-strategies-81a6facf617b. Cited in `docs/PRODUCT.md`; not re-read.
7. **cryptotakeprofit, concentrated liquidity guide 2026** — https://www.cryptotakeprofit.com/concentrated-liquidity-uniswap-v3-guide-2026/. Cited in `docs/PRODUCT.md` for the 10–20% fee; secondary.

Internal sources: `README.md`, `docs/PRODUCT.md`, `ARCHITECTURE.md`, `ACCOUNTING.md`, `PARAMETERS.md`, `SECURITY.md`, `TESTING.md`, `ROADMAP.md`, `DECISIONS.md`, `DEMO.md`, `DEPLOYMENT.md`, `REPLAY.md`, `deployments/unichain-sepolia.json`.

Sepolia explorer links (from README / DEMO §5):
- Setup: https://unichain-sepolia.blockscout.com/tx/0xe50c4250ef213ae19efdc0c3244175cb797219ec0f906ce5c6f0913fb5a81cc6
- Scenario A settle: https://unichain-sepolia.blockscout.com/tx/0x047d314aedc489215e4ed516565090bf19f1eedb3ac92668a4de263e6062594b
- Scenario B settle: https://unichain-sepolia.blockscout.com/tx/0x7701d55e71b1ff79d25f50db3c205376d57dfd8a22e5f4c8107214460209013d
- Scenario C settle: https://unichain-sepolia.blockscout.com/tx/0x2ad41a6749163cf87fb26f5db8a58c8ae734d443c11d850af409b4e7af4cdc99
- Vault: https://unichain-sepolia.blockscout.com/address/0x74ee86D64fFA8f236C0F326a286De651F9f18919

---

## Presentation Preparation Notes

Prepare these before you open your slide tool:

1. **Architecture schematic (slide 8):** redraw from the README diagram plus the custody tree in `ARCHITECTURE.md §3`. The most important visual; spend the most time on it.
2. **Period timeline (slides 2 and 5):** one reusable graphic: Open → freeze at first swap after `periodEnd` → settle → Open N+1.
3. **Terminal screenshot of the full test run (slide 7):** captured today, showing 45 suites / 578 passed / 0 failed. Use a clean terminal theme and large font so it is legible on a projector.
4. **Invariant output screenshot:** the `donationsNeverSucceed`, `swapsNeverRevert`, `noForeignAddSucceeded` lines.
5. **Block explorer screenshots:** Scenario B settlement transaction and the vault address page showing source verification.
6. **Scenario B bar chart (slide 10):** bond 100 → 65.77, from the explorer-confirmed values. The only real chart data you have. Mark it "testnet, demo parameters".
7. **Worked-example numbers card (slide 10):** from `ACCOUNTING.md` Example 1 (verify against `AccountingExamples.t.sol`).
8. **Source footnotes:** every external number with source and date in small type.
9. **A backup slide** with the limitations list (oracle liveness, mock tokens, unaudited, no dashboard) for Q&A.
10. **Rehearsal:** time yourself against the 6:30 target; know which slides to cut if the clock is tight.
11. **Do not build** a chart of the $13.08 / −$3.19 / +$3.05 numbers unless you have first reproduced them.
