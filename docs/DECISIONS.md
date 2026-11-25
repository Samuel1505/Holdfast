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
**Status:** Accepted (M0)
**Context:** Reproducible builds; every v4 type and path is verified against these exact sources
(`CLAUDE.md §6`). All four are git submodules under `lib/`.
**Decision:**

| Dependency | Commit | Tag / date | Note |
|---|---|---|---|
| `Uniswap/v4-core` | `bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6` | `v4.0.0-22-gbea7f6d1`, 2026-10-23 | Same as the reference commit in `CLAUDE.md §6`; was upstream `HEAD` at M0 |
| `Uniswap/v4-periphery` | `c6e4754dab11bd38c6f08ac51c3c868569e93d64` | `main`, 2026-10-26 | Same as the reference commit; was upstream `HEAD` at M0 |
| `OpenZeppelin/uniswap-hooks` | `b5f10574f943911635754dd76ed6ce95858b7d93` | "Bump version to 1.3.0 (#222)", 2026-10-07; nearest tag `v1.3.0-rc.0` | Same as the reference commit |
| `OpenZeppelin/openzeppelin-contracts` | `cab19933c33c2ad1d4c7a84864a3601dddfd16f3` | `v5.7.0` | Latest stable v5.x at M0 (`v5.6.1` precedes it; `v5.7.0-rc.0` ignored) |
| `foundry-rs/forge-std` | `f3dae6e6ee381f25eb6a246f7da9b85c91a68219` | `v1.17.0` | Test tooling |

- `uniswap-hooks` and `v4-periphery` ship their own nested `lib/v4-core` at *different* commits
  (`d153b048…` and a periphery-pinned one). Holdfast deliberately compiles everything against the top-level
  `lib/v4-core` via `remappings.txt` (both `v4-core/` and `@uniswap/v4-core/` point at it). The nested copies
  are never imported. Verified at M0: every import in `V4_INTEGRATION.md §1`, plus OZ `Ownable2Step`,
  `SafeERC20`, `SafeCast`, `ReentrancyGuardTransient`, compiles under `solc 0.8.26` with these pins.
- Only `lib/v4-core/lib/solmate` is initialised as a nested submodule (`make install`); `Deployers` needs it.
- Foundry itself is pinned to `v1.8.4` in CI; see ADR-016.

**Consequences:** Bumping any pin needs a new ADR and a re-run of the `V4_INTEGRATION.md §11` checklist.

## ADR-015 — License
**Status:** Proposed — MIT unless the hackathon requires otherwise. Note v4-core is BUSL-1.1 / GPL in parts;
we only import and do not copy core contracts.

## ADR-016 — M0 tooling, repository additions, and naming exceptions
**Status:** Accepted (M0; pending human review)
**Context:** M0 needed decisions that `CLAUDE.md §5` and `CONVENTIONS.md` do not fully cover.
**Decision:**
1. **Layout additions.** `CLAUDE.md §5` forbids new top-level folders without an ADR. These are added:
   `.github/workflows/` (required by the M0 CI criterion), `deployments/` (written by deploy scripts per
   `CONVENTIONS.md §11`; created in M9), and `script/ci/` (the coverage gate, so no logic hides in the
   Makefile). `script/Verify.s.sol` and `script/Keeper.s.sol` (named in `DEPLOYMENT.md`) join the script list.
2. **Profiles.** `default` runs fuzz at 256 with a fixed seed (deterministic `.gas-snapshot`) and a light
   invariant setting (32 × 100) for quick local `forge test`. `ci` raises fuzz to 10,000. `invariant` is the
   gate: 256 × 500, `fail_on_revert = false`. `make test-invariant` always selects the `invariant` profile, and
   `make test` includes it, so "full suite except fork" is literally true. `fork` is reserved for M9.
3. **`deny = "warnings"`** so `make build` cannot pass with warnings (`deny_warnings` is deprecated in
   Foundry 1.8). Foundry is pinned to `v1.8.4` in CI; GitHub Actions are pinned by commit SHA.
4. **Empty suites.** `make test-*` skips a suite only when its directory contains no `*.t.sol` files, because
   `forge test` exits non-zero on an empty match. It prints the skip.
5. **Formatter.** `multiline_func_header = "params_first"` (mandated by `CONVENTIONS.md §1`) puts every
   function header's parameters on separate lines. This is intended.
6. **Naming exceptions.** Parameter and field names fixed by `SPEC.md` / `PARAMETERS.md` that lack a unit
   suffix (`lower`, `upper`, `newLower`, `periodLength`, `maxOracleAge`, `rebalanceCooldown`, `deadline`, …)
   are kept verbatim so the ABI matches the normative documents; the unit is stated in each NatSpec tag.
   Names the spec leaves open carry units (`valueQuote`, `feeQuote`, `outOfRangeSeconds`, `amount1`, …).
7. **`PeriodRecord` additions.** `periodIndex`, `periodStart`, `settledAt`, `curatorLiable`, `degraded` are
   added to the field list of `SPEC.md §9.1`: the dashboard and replay tests need them and none can be
   derived from the other fields.
8. **`ITrancheToken.burn(uint256 amount)`** burns only the caller's own balance. The vault's only burn is of
   the withdrawal escrow it holds, so a `burn(from, amount)` that could reach user balances is not offered.
9. **Interface-only error list.** `SPEC.md §10` names only a few errors. The canonical list is the set of
   errors in `IHoldfastVault` / `IHoldfastHook` / `ITrancheToken`, derived from each MUST-revert clause.
**Consequences:** M0 interfaces are the ABI that M2+ must keep; `test/unit/InterfaceSurface.t.sol` pins it.

## ADR-017 — Hook boundary uses a `boundaryFired` flag, not `boundaryFiredFor`
**Status:** Accepted (M0; pending human review). Supersedes the `boundaryFiredFor` wording in `SPEC.md §3.1/§4.5`.
**Context:** `SPEC.md §4.5` fires the boundary when `boundaryFiredFor < currentPeriodIndex`. Period indices and
the default of `boundaryFiredFor` both start at 0, so period 0's boundary would never fire. `ARCHITECTURE.md §5.3`
already used a per-period boolean. Separately, `ARCHITECTURE.md §2.1` claimed "three vault-only setters"
while `SPEC.md §4.7` lists two, and `ACCOUNTING.md §10` implied a third (reset of in-range seconds).
**Decision:** The hook stores `periodIndex`, `periodEnd`, and `boundaryFired` (bool). `setPeriod` sets all three
(clearing the flag). `beforeSwap` fires when `periodEnd != 0 && !boundaryFired && block.timestamp >= periodEnd`.
`periodEnd == 0` (no period yet) never fires. In-range seconds are never reset: `rangeStats()` returns the
cumulative value accrued to now, and the vault snapshots it at each period open and reports the difference.
The hook therefore has exactly two vault-only setters (`setActiveRange`, `setPeriod`) plus the one-time
initializer-only `bindVault`.
**Consequences:** No sentinel arithmetic; one fewer state-changing function on the hook. `SPEC.md`,
`ARCHITECTURE.md`, `ACCOUNTING.md §10` amended in the same change.

## ADR-018 — Oracle interface returns `(sqrtPriceX96, updatedAt)`; the vault owns staleness
**Status:** Accepted (M0; pending human review)
**Context:** `ARCHITECTURE.md §2` said the Chainlink adapter checks staleness, but `maxOracleAge` is an
owner-tunable vault parameter (`PARAMETERS.md §2`) and `SPEC.md §5.1` says the vault compares an age to it.
**Decision:** `IPriceOracle.latestSqrtPrice() → (uint160 sqrtPriceX96, uint64 updatedAt)`. The oracle reverts when
it has no *valid* price (non-positive answer, L2 sequencer down or inside grace, bad decimals). The vault
treats `block.timestamp − updatedAt > maxOracleAge` as unavailable.
**Consequences:** One staleness policy, tunable, in one place. `MockPriceOracle` must expose a settable
`updatedAt` so demos and tests can simulate staleness.

## ADR-019 — Period 0 opens at `seed`; bond is posted before `seed`
**Status:** Accepted (M0; pending human review)
**Context:** `SPEC.md §5` opened period 0 at `initialize`, but `V0`/`B0` do not exist until the positions are
created by `seed`, and `DEPLOYMENT.md §4` posted the bond *after* `seed`, so `curatorActive` (bond ≥
`minBondBps × A`) would be false at open and `curatorLiable` for period 0 would be false: the first period would
carry no fee and no cover.
**Decision:** `initialize` only creates the pool (state `Uninitialized`). `seed` creates both positions, mints seed
ActiveLP, records `V0`/`B0`, computes `curatorActive`, captures `curatorLiable`, calls `hook.setPeriod(0, …)` and
`hook.setActiveRange(…)`, and moves the state to `Open`. `postBond` is allowed in `Uninitialized` and the
deployment posts the bond first, sized at ≥ `minBondBps` of the seed value. The seed strategy range is the default
policy's `keeperHalfWidthTicks` centred on the oracle tick (the owner chooses no range).
**Consequences:** `DEPLOYMENT.md §4` steps reordered; `SPEC.md §5`, `DEPLOYMENT.md §4`, and `PARAMETERS.md §3` (`seed`) amended.
Revert `SeedTooSmall` guards the minimum.

## ADR-020 — A wiped tranche (`claim == 0`, `supply > 0`) refunds deposits instead of minting
**Status:** Accepted (M0; pending human review)
**Context:** `ACCOUNTING.md Example 4` ends with `J1 = 0` while ActiveLP shares are still outstanding, so
`pps_J = 0`. Minting at `pps = 0` divides by zero in `EpochMath.sharesFor`, which would revert `settlePeriod()`
and therefore block withdrawals (violating `CLAUDE.md` rule 3).
**Decision:** When a tranche has `supply > 0` and `claim == 0`, new deposits to that tranche are not filled:
`fillRatio = 0`, the whole deposit is refunded in kind, and no shares are minted. Existing holders may still
withdraw (receiving zero). The `EpochMath` functions must be total (no revert) for `pps == 0`. Recapitalising a
wiped ActiveLP therefore requires the owner to deploy a fresh vault instance (consistent with
`ARCHITECTURE.md §8`).
**Consequences:** `ACCOUNTING.md §8.1/§8.2`, `SPEC.md §8.6` amended. A dedicated `EpochMath` fuzz case is required in M1.

## ADR-021 — Degraded settlement rolls pending deposits forward by alias, not by rewriting records
**Status:** Accepted (M0; pending human review)
**Context:** `SPEC.md §8.7` says deposits "roll to the next epoch" in degraded settlement, but per-user deposit
records are keyed by epoch, and rewriting them is O(users).
**Decision:** The vault stores `rolledTo[epoch]` for each epoch whose deposits were not processed. Claims and
cancels for epoch `k` follow the alias chain to the epoch that eventually settles them; `pendingDeposit` buckets
are carried unchanged. Withdrawal requests are always processed in degraded settlement and never roll.
**Consequences:** O(1) rollover, O(chain length) lookups bounded by consecutive degraded periods. Amends
`SPEC.md §6, §8.7`.

---

## Open questions

| # | Question | Current restrictive default |
|---|---|---|
| Q-1 | Does Chainlink provide an ETH/USD (or ETH/USDC) feed on Unichain Sepolia? | Use `MockPriceOracle` on Sepolia, Chainlink adapter on fork/mainnet; disclose in README |
| Q-2 | Reference pool on Sepolia for rebalance swaps | Deploy our own no-hook pool of the same mock pair with deep liquidity in the demo script |
| Q-3 | Should bond accept token0 as well? | token1 only |
| Q-4 | Per-period bond cover cap default | uncapped (`bondCoverCapBps = 10000`) |
| Q-5 | Is `BOUNDARY_GAS_LIMIT = 250,000` enough for `onBoundary`? The freeze writes about ten storage slots (≈ 20k gas each when first written). If it runs out of gas the freeze silently falls back to `settlePeriod`, which loses the ADR-006 guarantee. | Keep 250,000 as the documented initial value; in M3 pack `FrozenQuantities` tightly, never zero its slots between periods (5k instead of 20k per slot), and size the constant from a gas snapshot. Raise it only with an ADR that bounds the swap-path grief. |
| Q-6 | How do the tranche tokens learn the vault address when the vault holds them as immutables (`DEPLOYMENT.md §4` step 5)? Options: (a) vault creates both tokens in its constructor; (b) deploy with a CREATE-nonce-predicted vault address; (c) set-once minter. | (a): the vault creates `TrancheToken` ×2 in its constructor, so no prediction or setter exists. Decide in M2/M5. |
| Q-7 | `CLAUDE.md` rule 3 says nothing may block a withdrawal "at the next settlement", but `SPEC.md §8.2` reverts `OracleUnavailable` for up to `maxOracleOutage` (default 1 day, max 7 days) before the degraded path opens. Is a bounded delay acceptable? | Yes, as written in ADR-011 and I-08 ("given time > outage"); the delay is bounded and owner-tunable down to 1 hour. Flagged so the README states it plainly. |
| Q-8 | Unichain Sepolia chain id: `DEPLOYMENT.md §1` says 1301 but says to verify. | `chainId` is `null` in `script/config/unichain-sepolia.json` with `TODO(human)` until confirmed from official docs. |
| Q-9 | `TODO(human)` markers in the config templates conflict with `CLAUDE.md §3` ("no TODOs without an issue reference"). | JSON has no comments, so the marker is the `_TODO(human)` key; each marks a value only a human can source (rule 9). No `TODO` appears in Solidity. |
