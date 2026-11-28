# TESTING.md — Test strategy and gates

> Status: **Normative.** A milestone is not accepted until its required suites exist and pass.

---

## 1. Philosophy

- **Tests first for math.** Every formula in `ACCOUNTING.md` gets its worked example as a test before the
  library exists.
- **Real PoolManager in integration.** Never mock the PoolManager outside pure unit tests. Use v4-core
  `Deployers` to spin up a fresh manager, routers, and tokens.
- **Every revert path tested.** For each custom error there is at least one test that triggers it and
  asserts the exact selector and arguments (`vm.expectRevert(abi.encodeWithSelector(...))`).
- **Adversarial by default.** Security tests model the curator as the attacker (`SECURITY.md §2`).
- **Invariants are the spec in executable form.** I-01..I-12 run on every CI build.

---

## 2. Layout

```
test/
├── utils/
│   ├── HoldfastFixture.sol      ← deploys PM (Deployers), tokens, mined hook, vault, tranche tokens,
│   │                               mock oracle, reference pool; seeds ActiveLP; helpers for time/period
│   ├── MockERC20Decimals.sol    ← configurable decimals (6/8/18)
│   ├── FeeOnTransferToken.sol   ← for T-19
│   ├── ReentrantToken.sol       ← for T-14
│   ├── BoundaryStubs.sol        ← vault stub that reverts or burns gas (T-12, T-20); gas-hog and malformed oracles
│   └── SwapHelper.sol           ← exact-in / exact-out swaps, price pushing to a target sqrtP
├── unit/
│   ├── PriceMath.t.sol
│   ├── PositionValuation.t.sol
│   ├── PoolReader.t.sol         ← batched extsload reader equals StateLibrary on live pool state (ADR-027)
│   ├── RangeLib.t.sol
│   ├── Grading.t.sol
│   ├── Waterfall.t.sol
│   ├── EpochMath.t.sol
│   ├── BpsMath.t.sol
│   ├── AccountingExamples.t.sol ← ACCOUNTING §11 examples 1–6, verbatim numbers
│   ├── HoldfastSettlement.t.sol ← the engine: Examples 1–3 verbatim through `grade`, guards, benchmark swap plan, reconcile
│   ├── HoldfastLens.t.sol       ← every decoded field against the compiler's own packing; slots pinned to the vault
│   ├── HoldfastHook.t.sol       ← permissions, gating, binding, range tracking (with mocked PM where needed);
│   │                               `test_setPeriod_clearsBoundaryFired` (ADR-017); `test_beforeSwap_firesOncePerPeriod`;
│   │                               `test_onBoundary_gasBelowHalfLimit` (ADR-023)
│   ├── TrancheToken.t.sol
│   └── ChainlinkOracleAdapter.t.sol ← decimals 6/8/18, inversion, staleness, sequencer down/grace
├── integration/
│   ├── Lifecycle.t.sol          ← deploy → deposits → periods → settlements → withdrawals → claims
│   ├── Rebalance.t.sol          ← curator rebalance with/without swap, bounds, cooldown, reference pool
│   ├── KeeperRebalance.t.sol    ← out-of-range delay, passive mode
│   ├── Settlement.t.sol         ← each step of SPEC §8 asserted in isolation and combined
│   ├── Tranches.t.sol           ← waterfall through real settlements; min junior ratio fills/refunds
│   ├── Bond.t.sol               ← post, cover, delayed withdraw, retire, replace (Example 1 through real settlements)
│   ├── Escrow.t.sol             ← accrue, claw, vest, claim (Examples 2 and 3 through real settlements)
│   ├── Degraded.t.sol           ← oracle outage path
│   └── MultiPeriodGap.t.sol     ← several periods without swaps or settlement
├── invariant/
│   ├── handlers/
│   │   ├── DepositorHandler.sol
│   │   ├── CuratorHandler.sol   ← adversarial: random rebalances, bond games, retire timing
│   │   ├── TraderHandler.sol    ← random swaps incl. large price pushes
│   │   ├── KeeperHandler.sol    ← settle / keeperRebalance at random times
│   │   └── OracleHandler.sol    ← price moves, staleness, outages
│   ├── CuratorInvariants.t.sol  ← M4 chaos suite: bond posts, requests, retire/replace, claims, random swaps (I-02, I-05, I-06)
│   ├── GradingInvariants.t.sol  ← M4 graded-period suites (50-bond and thin-bond): losing, winning, passive and exhausted-bond periods
│   ├── HoldfastInvariants.t.sol ← I-01 .. I-12 (M2: I-01, I-03, swap-path and donation guarantees; `handlers/PoolHandler.sol`)
│   └── GhostLedger.sol          ← ghost variables mirroring expected claims
├── security/
│   └── T-01_ExternalLiquidity.t.sol … T-22_CuratorBookDesync.t.sol   (one file per threat)
└── fork/
    ├── UnichainFork.t.sol       ← deploy against forked Unichain PoolManager, run a full period
    └── SwapReplay.t.sol         ← replays recorded swap sequence (analysis/data) through a Holdfast pool
```

---

## 3. Unit test requirements

| Library | Must cover |
|---|---|
| `PriceMath` | value at extreme prices (MIN/MAX sqrt), decimals 6/18 mixes, rounding direction, deviation symmetry & rounding up |
| `PositionValuation` | in-range / below / above range amounts; fee growth wraparound (unchecked subtraction); zero liquidity |
| `RangeLib` | alignment for negative ticks (floor), centred range at spacing boundaries, width checks, tracking transitions |
| `Grading` | grade sign cases, `B0 == 0`, implied rounding up, fee rounding down, liability false, cover order & caps |
| `Waterfall` | gain < coupon, gain > coupon, loss < J, loss > J, J0 == 0, S0 == 0, exactness `S1 + J1 == D1` (fuzz) |
| `EpochMath` | virtual-offset pricing: empty tranche, wiped tranche (`claim == 0`, `supply > 0`, deposits mint and withdrawals pay ≤ claim), round-trip never profits (fuzz), `valueFor(all shares) ≤ claim` (I-10), fill ratio edge cases (0%, 100%, exact cap, wiped ActiveLP), outflow fraction ≤ 1, per-user sums ≤ totals (fuzz) |

**Fuzz:** every library function has at least one `testFuzz_*` with bounded inputs (`bound()`), 10,000 runs in CI profile.

---

## 4. Integration scenarios (minimum set)

1. Happy path: seed → ActiveLP and StableLP deposits → 3 periods with random swaps → withdrawals → claims; assert I-01, I-02 after each step.
2. Curator beats benchmark → fee escrowed → next period neutral → fee vests → curator claims.
3. Curator loses → escrow clawed → bond pays → depositors made whole up to bond.
4. Market crash > ActiveLP → StableLP absorbs remainder → StableLP deposits refunded until ratio restored.
5. Curator retires mid-period, period is losing → bond still pays (T-10).
6. Oracle stale at boundary → frozen price 0 → settlement uses fresh price later.
7. Oracle dead → revert until outage window → degraded settlement pays withdrawals in kind.
8. No swaps for 3× periodLength → single settlement closes one long period; coupon pro-rated.
9. Keeper rebalance after `keeperDelaySeconds` out of range; not before.
10. Rebalance with swap through reference pool; assert curated pool's `swap` was never called by the vault.

---

## 5. Security tests

One file per threat in `SECURITY.md §3`, named `T-XX_<Name>.t.sol`, each containing:
- `test_attack_<...>` demonstrating the attack would work without the mitigation (via a harness that disables it, where feasible) **or** documenting why the attack is impossible;
- `test_mitigation_<...>` showing the attack fails / is bounded.

---

## 6. Invariant testing

- Foundry `[invariant]` profile: `runs = 256`, `depth = 500`, `fail_on_revert = false` (handlers bound
  their own inputs and use `try` where reverts are expected).
- `targetContract` only the handlers. Handlers call through real routers and the vault.
- Ghost ledger tracks: total deposited/withdrawn per tranche, curator fees paid, bond slashed, to cross-check I-05/I-06.
- **Reach is tested, not assumed (M4).** A passing invariant says nothing about branches the handlers never take: in
  `CuratorInvariants` random swaps and seat changes leave almost every settlement un-graded or non-liable. The graded rules
  therefore live in `GradingInvariants` (`handlers/PeriodScenarioHandler.sol`: in-range chop for a losing grade, bounded
  moves for a winning one, heavy chop for a loss larger than a thin bond, rare retire and replace-and-rebond), which checks every
  settlement against its own record and counts each branch it takes. `make invariant-reach` reads the counters of the final run of each suite (forge prints
  only that run's `afterInvariant` logs, so the counts are a lower bound) and fails if a required branch (negative and positive grade, fee, non-liable period, bond cover, escrow cover, exhausted bond,
  vest) was never reached.
- `afterInvariant()` performs a final settlement + all claims and asserts nothing is stuck and
  I-01 balances reconcile to zero dust beyond documented ε.

---

## 7. Fork and replay tests

- `UnichainFork.t.sol` uses `vm.createSelectFork(vm.envString("UNICHAIN_SEPOLIA_RPC_URL"))` and the PoolManager
  address from `script/config/unichain-sepolia.json`.
- `SwapReplay.t.sol` loads `analysis/data/replay_swaps.json` (generated by `analysis/`), executes the swaps
  against a Holdfast pool with a curator following the "re-centre on every exit" rule and a second run with
  the "re-centre daily" rule, and asserts the **sign** of each rule's grade matches `docs/REPLAY.md`.
- Fork tests are excluded from `make test` and run in `make test-fork`.

---

## 8. Gates (CI)

| Gate | Threshold |
|---|---|
| Unit + integration + security | 100% pass |
| Invariants | 0 failures at 256 × 500 |
| Line coverage — `src/libraries/` | 100% |
| Line coverage — `HoldfastVault`, `HoldfastHook` | ≥ 95% |
| Branch coverage — overall `src/` | ≥ 90% |
| Gas | no regression > 2% vs `.gas-snapshot` without an ADR note |
| Contract size | every contract < 24,576 bytes |
| Format / lint | clean |

Per-function gas for the libraries is written by `test/unit/LibraryGas.t.sol` (`vm.snapshotGasLastCall`) to
`snapshots/<Library>.json`; `Baseline.json` holds the cost of an empty external call, to subtract. The gas test is
excluded from `make coverage` because instrumented gas differs.

**Invariant suites are excluded from `.gas-snapshot`** (`--no-match-test "invariant_"` in `make snapshot` and
`snapshot-check`). For an invariant test forge records only `runs`, `calls` and `reverts`, not gas, so there is no regression
signal to protect, and a check would re-run 256 x 500 (about 8 minutes) on every commit. The handler gas that matters is covered
by the unit gas tests above. Invariant regressions are caught by the invariant gate itself (0 failures at 256 x 500) and, for
reach, by `make invariant-reach`.

Coverage command: `forge coverage --ir-minimum --report lcov --no-match-path "test/fork/*"`.

---

## 9. Gas benchmarks to track

`swap` (no boundary), `swap` (boundary firing), `requestDeposit`, `requestWithdraw`, `claim`,
`rebalance` (no swap / with swap), `keeperRebalance`, `settlePeriod` (no flows / with flows / degraded).
The swap-path overhead vs a no-hook pool must be reported in `README.md`.

---

## 10. Naming

- `test_<function>_<condition>_<expectation>()` e.g. `test_rebalance_spotDeviates_reverts()`
- `testFuzz_<function>_<property>()`
- `invariant_<I-XX>_<name>()`
