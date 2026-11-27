# ROADMAP.md — Milestones in build order

> Work strictly in order. Each milestone lists the spec it implements, the files it touches, and acceptance
> criteria. Tick a box only when the criterion is demonstrably met (test name or command output).
> A milestone is accepted only when **all** its boxes are ticked and `make fmt build test snapshot-check` passes.

---

## M0 — Scaffold and tooling

**Implements:** `CLAUDE.md §5–7`, `CONVENTIONS.md`.

- [x] `forge init` layout matching `CLAUDE.md §5`; submodules pinned (v4-core, v4-periphery, uniswap-hooks,
      openzeppelin-contracts); commits recorded in ADR-014.
- [x] `foundry.toml` profiles: `default`, `ci` (fuzz 10k), `invariant` (256 × 500), `fork`; `via_ir = true`,
      `evm_version = "cancun"`, `solc = "0.8.26"`, fmt config per CONVENTIONS §1.
- [x] `remappings.txt` with `v4-core/`, `v4-periphery/`, `uniswap-hooks/`, `@openzeppelin/` (plus the
      `@uniswap/*`, `forge-std/`, `solmate/`, `permit2/` aliases the pinned libraries import through).
- [x] `Makefile` with every target in `CLAUDE.md §7` (fork/deploy targets may be stubs that print "M9").
- [ ] CI workflow (GitHub Actions): fmt-check, build --sizes, test, coverage gate, snapshot-check.
      *Written and each step passes locally; tick after the first green run on GitHub.*
- [x] `.env.example`, `script/config/anvil.json`, `script/config/unichain-sepolia.json` (addresses blank, TODO(human)).
- [x] `src/types/HoldfastTypes.sol` and all interfaces with full NatSpec, events, errors (no implementation).

## M1 — Math libraries

**Implements:** `ACCOUNTING.md §2–§10`.

- [x] `AccountingExamples.t.sol` written first with Examples 1–6 (failing).
- [x] `PriceMath`, `PositionValuation`, `RangeLib`, `Grading`, `Waterfall`, `EpochMath`, `BpsMath` implemented.
- [x] Unit + fuzz tests per `TESTING.md §3`; 100% line coverage on libraries.
- [x] Every division annotated with rounding direction.

## M2 — Curated pool: hook, vault skeleton, custody

**Implements:** `SPEC.md §3, §4.1–4.4, §4.7`; `ARCHITECTURE.md §2–3`; `V4_INTEGRATION.md §2, §4–6.1`.

- [x] `HoldfastHook` with exact permissions; address mined in fixture via `HookMiner`.
- [x] `bindVault`, `beforeInitialize` checks, `beforeAddLiquidity` gate, `beforeDonate` revert.
- [x] `HoldfastVault` constructor, `initialize(sqrtPriceX96)`, `unlockCallback` dispatcher, 6909 bucket ledger.
- [x] Owner-only `seed(amount0, amount1)` used once at deployment to create both positions and mint seed
      ActiveLP shares (`DEPLOYMENT.md §5`).
- [x] `setPeriod` stores index and end and clears `boundaryFired`; test `test_setPeriod_clearsBoundaryFired` (ADR-017).
- [x] Tests: T-01 (router and `PositionManager`), T-02; I-01 and I-03 assertions in a simple handler; every unlock
      path ends with zero unsettled deltas.

ADR-028 records what M2 pulled forward (`TrancheToken`, `MockPriceOracle`, `ParamBounds`, `afterSwap` tracking) and
what it deliberately leaves for later (bond, `curatorActive`/`curatorLiable` at seed: M4).

## M3 — Periods, freeze, grading

**Implements:** `SPEC.md §4.5, §5, §8.1–8.3, §8.8–8.10, §9.1`.

Scope as built (ADR-030): everything except grading and the waterfall, which are M4 and M5.

- [x] Hook `beforeSwap` boundary detection with try/catch + gas cap; `afterSwap` range tracking (M2).
- [x] Vault `onBoundary` freeze (read-only, inside a trader's unlock), one batched `extsload` (`PoolReader`), tested
      for equality with `StateLibrary` on live state.
- [x] `settlePeriod` skeleton: freeze-if-needed, price selection, spot guard, benchmark re-centre, redeploy, V0/B0,
      open next period, `PeriodRecord` (grade, fee, cover are zero until M4).
- [x] `MockPriceOracle` and `IPriceOracle` (M2).
- [x] `FrozenQuantities` primed non-zero at seed, validity by period index (ADR-023); `onBoundary` gas
      `< BOUNDARY_GAS_LIMIT / 2` in the typical, post-fee-less and all-zero worst cases; `BOUNDARY_GAS_LIMIT` = 450,000,
      `BOUNDARY_GAS_RESERVE` = 100,000 (ADR-030).
- [x] Hook gas guard `InsufficientGasForBoundary` (ADR-023); `setPeriod` clears `boundaryFired` (ADR-017).
- [x] Tests: T-03 (oracle-centred benchmark), T-04, T-05, T-07, T-12, T-20; integration `MultiPeriodGap`. T-03's
      curator-parks-out-of-range half and the negative grade need rebalancing and grading (M7, M4).
- [x] Q-12 decided: ADR-032 (deterministic, oracle-bounded benchmark re-centre swap); built and tested in M4.
- [x] ADR-031 accepted with ADR-031a: the vault was 24,562 B of 24,576 B at the end of M3; the split is the first M4
      commit and its size is confirmed before any M4 logic is written.

## M4 — Escrow and bond

**Implements:** `SPEC.md §7.5–7.7, §8.3, §8.8`; `ACCOUNTING.md §3.3, §4.1, §5, §6.1`; ADR-031a, ADR-032.

Order of work: the settlement-engine / lens split (no behaviour change, size confirmed) first; then the benchmark
re-centre swap (T-21); then grading, escrow and bond, all settlement-path logic in `HoldfastSettlement` or an existing
library, never in the vault.

- [x] Split: `HoldfastSettlement`, `HoldfastLens`, single oracle call site; vault runtime 20,459 B after the split (ADR-031a).
- [x] Benchmark re-centre swap with the reference pool as a constructor argument (ADR-032, ADR-033); T-21 test over three
      periods, one a partial reversal, plus the old-logic regression guard.
- [x] Escrow accrue / claw / vest / `claimCuratorFees`.
- [x] Bond post / cover / delayed withdrawal / retire / replace; `curatorActive` and `curatorLiable` logic.
- [x] Tests: Examples 1-3 (verbatim at the engine, as relations through real settlements); T-10, T-11, T-21; I-02, I-05, I-06.
- [ ] Open, blocks M5: ADR-034. The vault is 24,467 B of 24,576 B (engine 9,362 B, lens 6,475 B); M5-M8 cannot fit without a
      further split. Invariants were run at 50 x 100 locally; the 256 x 500 gate is still to run.

## M5 — Tranches and waterfall

**Implements:** `SPEC.md §3.3, §8.4`; `ACCOUNTING.md §6, §9.2`.

- [ ] `TrancheToken` ×2; vault-only mint/burn.
- [ ] Waterfall wired into settlement; reconciliation with ActiveLP residual; `RoundingShortfall` event.
- [ ] Tests: Examples 2 and 4 through real settlements; I-02, I-04, I-10.

## M6 — Epoch flows

**Implements:** `SPEC.md §6, §8.5–8.7`; `ACCOUNTING.md §8`.

- [ ] `requestDeposit` / `cancelDeposit` / `requestWithdraw` / `cancelWithdraw` / `claim`.
- [ ] Outflows (pro-rata liquidity + idle), inflows (fill ratio, min junior), refunds.
- [ ] Degraded settlement path.
- [ ] Tests: Example 5; T-08, T-09, T-13, T-14, T-15, T-19; I-08, I-12; integration Lifecycle, Tranches, Degraded.

## M7 — Curator and keeper rebalancing

**Implements:** `SPEC.md §7.1–7.4`; `V4_INTEGRATION.md §6.2`; `ACCOUNTING.md §7, §10`.

- [ ] `setPolicy` (queued), `rebalance` with all checks, reference-pool swap inside unlock.
- [ ] `keeperRebalance` with `keeperDelaySeconds`, passive mode.
- [ ] Owner `queueReferencePool` / `applyReferencePool`.
- [ ] Tests: T-06, T-16; integration Rebalance, KeeperRebalance; I-07, I-11.

## M8 — Hardening

**Implements:** `SECURITY.md`, `TESTING.md §6, §8, §9`.

- [ ] Full invariant suite with all handlers, 256 × 500, zero failures.
- [ ] All T-XX tests present and passing.
- [ ] `ChainlinkOracleAdapter` with sequencer check + unit tests (T-17).
- [ ] Owner timelocked params & oracle change; guardian pause; `sweepUnaccounted`.
- [ ] Slither triaged; gas snapshot committed; contract sizes < limit; optimizer runs tuned (ADR).
- [ ] Coverage gates met.

## M9 — Deployment and demo

**Implements:** `DEPLOYMENT.md`, `DEMO.md §2–4`.

- [ ] `MineHookSalt.s.sol`, `Deploy.s.sol`, `Demo.s.sol`, keeper script.
- [ ] `make anvil-demo` runs all three scenarios end to end with warps and prints a summary table.
- [ ] Deployed and verified on Unichain Sepolia; `deployments/unichain-sepolia.json` committed;
      addresses + tx hashes recorded in `DEPLOYMENT.md §7`.
- [ ] Three scenarios executed on Sepolia, tx hashes recorded in `DEMO.md §5`.
- [ ] Fork tests passing (`make test-fork`).

## M10 — Evidence, dashboard, pitch

**Implements:** `REPLAY.md`, `DEMO.md §6–7`, `README.md`.

- [ ] `analysis/` reproduces the REPLAY table with `make replay`; `SwapReplay.t.sol` passes.
- [ ] `app/` dashboard per `DEMO.md §6` reading Sepolia deployment.
- [ ] `README.md`: why → what → how → v4 primitives → security → tests/coverage/gas → deployment → demo video link.
- [ ] Pitch deck and 3-minute demo recording.
