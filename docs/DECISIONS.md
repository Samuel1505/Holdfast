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
**Status:** Accepted (M1 review)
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
**Status:** Accepted (M0 review). Supersedes the `boundaryFiredFor` wording in `SPEC.md §3.1/§4.5`.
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
**Status:** Accepted (M0 review)
**Context:** `ARCHITECTURE.md §2` said the Chainlink adapter checks staleness, but `maxOracleAge` is an
owner-tunable vault parameter (`PARAMETERS.md §2`) and `SPEC.md §5.1` says the vault compares an age to it.
**Decision:** `IPriceOracle.latestSqrtPrice() → (uint160 sqrtPriceX96, uint64 updatedAt)`. The oracle reverts when
it has no *valid* price (non-positive answer, L2 sequencer down or inside grace, bad decimals). The vault
treats `block.timestamp − updatedAt > maxOracleAge` as unavailable.
**Consequences:** One staleness policy, tunable, in one place. `MockPriceOracle` must expose a settable
`updatedAt` so demos and tests can simulate staleness.

## ADR-019 — Period 0 opens at `seed`; bond is posted before `seed`
**Status:** Accepted (M0 review)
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
**Status:** Superseded by ADR-022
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
**Status:** Accepted (M0 review)
**Context:** `SPEC.md §8.7` says deposits "roll to the next epoch" in degraded settlement, but per-user deposit
records are keyed by epoch, and rewriting them is O(users).
**Decision:** The vault stores `rolledTo[epoch]` for each epoch whose deposits were not processed. Claims and
cancels for epoch `k` follow the alias chain to the epoch that eventually settles them; `pendingDeposit` buckets
are carried unchanged. Withdrawal requests are always processed in degraded settlement and never roll.
**Consequences:** O(1) rollover, O(chain length) lookups bounded by consecutive degraded periods. Amends
`SPEC.md §6, §8.7`.

## ADR-022 — Virtual-offset share pricing replaces refund-on-wipe (supersedes ADR-020)
**Status:** Accepted (M0 review)
**Context:** ADR-020 refunded deposits into a tranche whose claim is zero while shares are outstanding. That
made ActiveLP recapitalisation impossible after a wipe-out, forcing a new vault. The underlying problem is
that `pps = claim / supply` is 0 (or undefined) in that state.
**Decision:** Share pricing uses the ERC-4626 virtual-offset construction with constants
`SHARE_DECIMALS_OFFSET = 6` and `VIRTUAL_SHARES = 10 ** SHARE_DECIMALS_OFFSET`:

```
valueFor(shares, claim, supply)  = mulDiv(shares, claim + 1, supply + VIRTUAL_SHARES)      (round DOWN)
sharesFor(value,  claim, supply) = mulDiv(value,  supply + VIRTUAL_SHARES, claim + 1)      (round DOWN)
pps(claim, supply)               = mulDiv(claim + 1, PPS_SCALE, supply + VIRTUAL_SHARES)   (round DOWN, display)
```
`pps` is quote units per share-wei scaled by `PPS_SCALE = 1e18`. An empty tranche has `pps = 1e18 / 1e6`, so one
raw quote unit mints `1e6` share-wei. `sharesFor`/`valueFor` are the canonical forms and are used for minting and
payouts; `pps` is for views only, because it can floor to 0 for a very large wiped supply, so the per-epoch record
stores `claim` and `supply` (post-waterfall, post-outflow), not `pps`.
- **Why 6.** The offset multiplies the cost of a share-inflation (donation) attack by `10**6`, makes the virtual
  `+1` claim worth at most `1/10**6` of a share-wei per share, and keeps `supply * 10**6` far below `2**256` for
  any realistic quote token (18-decimal tokens included). A larger offset only costs headroom; a smaller one
  weakens the dilution bound. Donations are already impossible (T-02) and the ledger ignores raw 6909
  transfers (T-09), so this is defence in depth, not the only barrier.
- **Wiped tranche.** With `claim = 0`, `supply > 0`: `pps` is small but positive, deposits mint shares, and new
  depositors own `value / (value + 1)` of the claim up to a dilution of old (worthless) holders bounded by
  `1/10**6` per share-wei. ActiveLP recapitalisation works without a new vault.
- **Rounding.** Mint rounds down, payout rounds down, so `valueFor` over all outstanding shares is `<= claim`
  (I-10). The `+1` and `+VIRTUAL_SHARES` terms leave a bounded residue in the claim, which accrues to the
  residual claimant.
- **Refunds** remain only for StableLP min-junior partial fills (`ACCOUNTING.md §8.2`).
**Consequences:** `ACCOUNTING.md §8.1–§8.3`, `SPEC.md §8.6`, `SECURITY.md` T-09 and `TESTING.md §3` amended.
`EpochMath` must be total (never revert on `claim == 0` or `supply == 0`).

## ADR-023 — Boundary callback: gas budget, storage layout, and gas-griefing guard (resolves Q-5)
**Status:** Accepted (M0 review)
**Context:** The freeze runs inside the trader's `beforeSwap` under a gas cap. If the callee runs out of gas the
fired flag is already set, so the freeze silently fails and the first `settlePeriod` caller chooses the freeze
moment, defeating ADR-006. A swapper who controls the gas limit can force this.
**Decision:**
1. **Storage.** `FrozenQuantities` slots are never zeroed or deleted. Validity is a stored `periodIndex`
   (`FrozenQuantities.periodIndex == currentPeriodIndex` means frozen for this period). `seed` writes every slot
   once with a non-zero placeholder so every later freeze is a 5k non-zero→non-zero write, not a 20k first write.
   Ticks are packed with liquidity (`int24, int24, uint128` in one slot); fees and idle balances are `uint128`
   pairs (the vault reverts via `SafeCast` if a balance exceeds `uint128`, which v4 itself cannot exceed).
   The struct occupies 8 slots.
2. **Budget.** Target `onBoundary` < 60,000 gas in steady state. `BOUNDARY_GAS_LIMIT` is sized in M3 from the gas
   snapshot with 2× headroom; M3 adds a test asserting `onBoundary` gas `< BOUNDARY_GAS_LIMIT / 2`. The initial
   documented value stays 250,000 until then.
3. **Gas guard (T-20).** Before the `try`, the hook requires
   `gasleft() >= BOUNDARY_GAS_LIMIT * 64 / 63 + BOUNDARY_GAS_RESERVE` (the `64/63` term accounts for EIP-150's
   63/64 forwarding rule so the callee really receives `BOUNDARY_GAS_LIMIT`; the reserve covers the rest of
   `beforeSwap`, the `catch` path and `afterSwap`). Otherwise it reverts `InsufficientGasForBoundary()`.
   `BOUNDARY_GAS_RESERVE` starts at 50,000 and is re-sized in M3.
4. **Carve-out from rule 4.** This revert depends only on the gas the swapper supplied, never on vault, oracle or
   pool state, and occurs only on the one swap per period that would fire the boundary. Estimators and routers
   that simulate the transaction obtain a sufficient limit automatically. `CLAUDE.md` rule 4 is clarified.
**Consequences:** `IHoldfastHook` gains `InsufficientGasForBoundary` and `BOUNDARY_GAS_RESERVE()`. `SECURITY.md`
gains T-20. M3 plans the T-20 test (a low-gas first swap reverts; it does not skip the freeze).

## ADR-024 — M0 review follow-ups: rule 3 wording, config templates, chain id
**Status:** Accepted (M0 review)
**Decision:**
1. **Rule 3** reads "never indefinitely blocked": a queued withdrawal is processed at the next settlement, or
   within `maxOracleOutage` under oracle failure. `maxOracleOutage` maximum is lowered from 7 days to 3 days
   (`PARAMETERS.md §2`). This resolves Q-7; I-08 and ADR-011 already assumed `time > outage`.
2. **Unichain Sepolia chain id is 1301** (official Unichain docs). Set in `script/config/unichain-sepolia.json`
   and `DEPLOYMENT.md §1`. This resolves Q-8.
3. **Config templates** carry `null` for every value a human must source; `_TODO(human)` keys are removed.
   `script/ci/check-config.sh <file>` fails if a required field is `null` or empty and is wired into the
   deploy and demo targets, so a template can never be deployed from by accident. Fields that are conditional
   (tokens when `deployMockTokens`, the PoolManager on anvil, oracle feeds when the oracle is a mock) are
   exempt. This resolves Q-9.
4. **CI** checks out without submodules and runs `make install`, which initialises only the submodules the
   remappings use (non-recursive).

## ADR-025 — M1 library decisions that differ from the spec text
**Status:** Accepted (M1 review)
**Context:** Writing the libraries against the pinned sources surfaced points where the documents were wrong or
silent. Each is recorded here and the documents were amended in the same change.
**Decision:**
1. **Amounts for liquidity.** `ACCOUNTING.md §3.1` named `LiquidityAmounts.getAmountsForLiquidity` in v4-periphery.
   That function does not exist there (only `getLiquidityForAmounts`; the amounts-for-liquidity helper is in
   v4-core's *test* utilities). `PositionValuation.amountsAt` uses v4-core's production `SqrtPriceMath` with
   `roundUp = false`.
2. **Deviation on square roots.** `PriceMath.deviationBps` computes `(hi − lo)(hi + lo) × BPS / oracleSqrt²` with
   round-up at each division, because `priceX96` floors to 0 near `MIN_SQRT_PRICE`. It saturates at
   `type(uint256).max` when spot's root is ≥ `2^64` times the oracle's; spot far *below* oracle yields at most
   `BPS`. The result is never below the exact value and at most 1 bps above it (fuzz-verified).
3. **In-range tracking start.** `RangeLib.track` also starts the out-of-range clock on a first update that finds the
   tick out of range (see `ACCOUNTING.md §10`).
4. **Benchmark range clamp.** `RangeLib.centredRange` clamps to the usable tick range and requires a non-zero
   half-width, so settlement cannot revert at extreme prices. The upper-side clamp on `centre` is provably
   unreachable and omitted.
5. **Direct share formulas.** `sharesFor` / `valueFor` use `mulDiv(value, supply + V, claim + 1)` rather than
   dividing by a pre-rounded `pps`, avoiding double rounding and `pps == 0` (ADR-022).
6. **Chained rounding in `swapValue`.** The two chained round-ups can overstate by up to `sqrtP/2^96 + 1` units;
   accepted because it only makes the `maxSwapBps` cap stricter.
7. **Bond cap rounds up.** `skillCover` computes the per-period draw cap as `ceil(bond × cap / BPS)`, bounded by the
   bond (conservative for depositors).
8. **`snapshots/`** is a new top-level folder (per-function library gas); committed.
9. **Price, not root, deviation (M1 review).** `PriceMathTest` proves `deviationBps` reports the *price* deviation:
   a +1% price move reports ~100 bps (not ~50 bps, the root deviation), at parity, near `MIN_SQRT_PRICE` and at
   `2^120`; and a fuzz over the full practical range checks `exactFloor <= result <= exactFloor + 1`.
10. **Clamped benchmark is narrower (M1 review).** Documented in `ACCOUNTING.md §3.3`.
**Consequences:** `ACCOUNTING.md §3.1, §3.3, §10, §12` and `V4_INTEGRATION.md §1` amended.

## ADR-026 — Share decimal offset depends on the quote token's decimals (amends ADR-022)
**Status:** Accepted (M1 review)
**Context:** ADR-022 fixed `SHARE_DECIMALS_OFFSET = 6`. With a 6-decimal quote token (USDC) one whole token
(`1e6` raw) would mint `1e12` share-wei, a millionth of a share, so one share is worth about 1e6 quote tokens and
dashboards read badly.
**Decision:** `SHARE_DECIMALS_OFFSET = max(6, 18 - token1Decimals)`, computed once in the `HoldfastVault`
constructor (`EpochMath.offsetFor`) and stored `immutable` together with `virtualShares = 10 ** offset`.
`EpochMath.pps`, `sharesFor` and `valueFor` take `virtualShares` as an explicit last argument; the library holds no
offset constant any more (only `SHARE_DECIMALS = 18` and `MIN_SHARE_DECIMALS_OFFSET = 6`). For 6 decimals the offset
is 12 and one whole token mints one whole share at launch; for 18 decimals it is the floor 6. The inflation-attack
bound of ADR-022 holds for every offset (the floor is 6). `offsetFor` reverts above 18 decimals; the vault
constructor therefore rejects such a token1.
**Consequences:** `ACCOUNTING.md §8.1` and `SECURITY.md` (T-09) amended; `EpochMathTest` covers 6- and 18-decimal
quote tokens.

## ADR-027 — `onBoundary` gas target, batched reads, and an oracle gas cap (resolves Q-10; amends ADR-023)
**Status:** Accepted (M1 review). Decisions 1 (the 150,000 target) and 4 (the limit as 2x the steady-state gas) are
superseded by ADR-030 decisions 5 and 6: `BOUNDARY_GAS_LIMIT = 450,000` and `BOUNDARY_GAS_RESERVE = 100,000`.
Decisions 2 and 3 (batched reads, oracle gas cap) stand.
**Context:** ADR-023's 60k target is unreachable (Q-10): one cold position read alone is about 35k.
**Decision:**
1. **Target.** `onBoundary` ≤ 150,000 gas in steady state.
2. **Batched reads.** The freeze reads the pool state through one `IExtsload.extsload(bytes32[] slots)` call
   (slot0, the two positions' liquidity and fee-growth-inside inputs, and the tick and fee-growth-global slots they
   need), not through per-field `StateLibrary` calls. Slot derivation is done by a library that mirrors
   `StateLibrary`; a test asserts its slots and decoded results equal `StateLibrary`'s for the same pool state.
3. **Oracle cap.** The oracle read inside `onBoundary` runs under its own gas cap, `ORACLE_GAS_CAP`, initially
   30,000 gas, as a `try` with `{gas: ORACLE_GAS_CAP}`. Failure of any kind (revert, out of gas, stale, malformed)
   sets `frozenPrice = 0` and the freeze proceeds.
4. **Limit.** `BOUNDARY_GAS_LIMIT = 2 ×` the measured steady-state `onBoundary` gas, set in M3. The T-20
   `gasleft()` precheck formula is unchanged. The M3 test `onBoundary gas < BOUNDARY_GAS_LIMIT / 2` still holds.
**Consequences:** `ROADMAP.md M3`, `SPEC.md §5.1`, `PARAMETERS.md` and `SECURITY.md T-20` amended. Q-10 closed.

## ADR-028 — M2 scope, pull-forwards, and seed accounting
**Status:** Proposed (M2; pending human review)
**Context:** M2 (hook, vault skeleton, custody) cannot be finished without a few items that `ROADMAP.md` places in
later milestones, and writing the seed against the pinned sources fixed several details the specs left open.
**Decision:**
1. **Pulled forward, unchanged in behaviour:** `TrancheToken` (M5; the constructor deploys both tokens and `seed`
   mints), `MockPriceOracle` (M3; `seed` prices at the oracle), `ParamBounds` (M8; the constructor must validate
   every parameter and the default policy with the same bounds `queueParam` will use), and the hook's `afterSwap`
   range tracking (M3; `setActiveRange` re-evaluates `inRange`, so both share `RangeLib.track`). `beforeSwap` only
   returns the zero delta until M3 adds the boundary trigger.
2. **No `is IHoldfastVault` yet.** The vault's settlement, epoch, curator and bond surfaces land in M3-M8. Until then
   it uses qualified names (`revert IHoldfastVault.X`, `emit IHoldfastVault.Y`) and every public function it has is
   called through `IHoldfastVault` in `HoldfastVault.t.sol` (ABI pinning). It inherits the interface when complete.
3. **Bucket ledger.** The ERC-6909 buckets of `ARCHITECTURE.md §3` are one storage struct (`LedgerBuckets`, of
   `PairAmounts`, `uint128` pairs per ADR-023) with a public `buckets()` view and `accountedBalance(currency)`
   (added to `IHoldfastVault`) for I-01.
4. **Seed accounting.** `J` is set to `A = V0 + B0` measured at the oracle price after the positions exist, not to
   the contributed value, so `S + J + E == A` holds exactly at seed (I-02) even when spot differs from the oracle
   inside `maxOracleDeviationBps`. Seed shares are `EpochMath.sharesFor(A, 0, 0, virtualShares)` (ADR-022, ADR-026).
   Liquidity is sized at **spot** (what the PoolManager charges); the ranges and valuation use the **oracle**.
   `SpotDeviationTooHigh` guards the add (T-07). Bond, `curatorActive` and `curatorLiable` at seed arrive with M4.
5. **`SeedTooSmall` has two cases** (value below `100 x minRequestQuote`; benchmark liquidity below
   `minBenchmarkLiquidity`). A strategy liquidity of zero (reachable only with a strategy range over 99x wider than
   the benchmark's at an extreme price) has no check of its own: adding zero liquidity to a new position makes the
   PoolManager revert `CannotUpdateEmptyPosition`, so the seed fails atomically, and an untestable revert path of
   ours would be dead code.
6. **`setPeriod` requires `newPeriodEnd > block.timestamp`** in addition to advancing the index and end
   (SPEC.md §4.7 amended): an end in the past would fire the boundary on the very next swap.
7. **Token pulls are verified.** `seed` measures what the PoolManager credited on `settle()` and reverts
   `UnexpectedAmountSettled` for fee-on-transfer tokens (T-19).
8. **T-01 against the real `PositionManager`.** The test builds v4-periphery's `PositionManager` with inert Permit2,
   descriptor and WETH addresses (the add is refused before any of them is used). Compiling it needs
   `lib/v4-periphery/lib/permit2`, so `make install` initialises that one nested submodule.
9. **Invariant handler flaw found and fixed.** The first `invariant_swapsNeverRevert` run failed because the handler
   kept swapping at v4's price limit, which v4 itself refuses (`PriceLimitAlreadyExceeded`). The handler now skips a
   swap whose limit equals the current price; the invariant was not weakened.
**Consequences:** `SPEC.md §4.7, §5.2`, `ROADMAP.md M2`, `TESTING.md §2` and `IHoldfastHook` NatSpec amended.

## ADR-029 — Contract size strategy (resolves Q-11)
**Status:** Accepted (M2 review)
**Context:** `HoldfastVault` is 14.3 kB of the 24.5 kB runtime limit after M2, and settlement, epochs, curator and bond
logic are still to come.
**Decision:**
1. **Orchestrate, don't compute.** From M3 on, any logic that needs no direct storage access goes into the pure
   libraries (`Grading`, `Waterfall`, `EpochMath`, `RangeLib`, `PriceMath`, plus `PoolReader` for batched pool reads).
   A vault function reads storage, calls a library function, writes the result back and emits the event. This is
   done while writing each milestone, not as a refactor afterwards.
2. **Be honest about what that buys.** `internal` library functions are inlined into the caller, so this rule keeps
   the vault readable and every formula unit-testable, but it does **not** by itself shrink the vault's bytecode. Size
   relief needs `external` library functions (deployed and linked) or the split below.
3. **Measure at every milestone end** from M3 and report it in the milestone summary.
4. **Trigger.** If the vault is still above ~20 kB after M4, a split is proposed as its own ADR before M5 starts:
   a non-custodial `HoldfastSettlement` contract the vault calls into. The vault stays the sole custodian (CLAUDE.md
   rule 2): the settlement contract holds no assets and no 6909 claims and returns computed results (new ledger
   values, liquidity deltas, record fields) for the vault to apply.
**Consequences:** Q-11 is resolved by this policy; the trigger above governs any split.

## ADR-030 — M3 scope, freeze gas budget, and what "never zeroed" can guarantee
**Status:** Accepted (M3 review). Its measured gas numbers supersede ADR-027 decisions 1 and 4 and ADR-023's
50,000 reserve.
**Context:** M3 adds the freeze, the hook's boundary trigger and `settlePeriod` up to the benchmark re-centre and
redeploy. Measuring them changed two assumptions of ADR-023 and ADR-027.
**Decision:**
1. **`settlePeriod` scope.** It runs freeze-if-needed (§8.1), price selection and the spot guard (§8.2), the benchmark
   re-centre (§8.8) and redeploy and next-period open (§8.9). Grading (§8.3), the waterfall (§8.4) and flows
   (§8.5-8.6) are M4-M6, so `S`, `J`, `E` are unchanged by a settlement and I-02 after settlement is an M5 invariant.
   The `PeriodRecord` carries `V0`, `V1`, `B0`, `B1` (the last two valued from the frozen quantities at `P`), the
   settlement price, and in-range seconds; grade, fee and cover are zero until M4.
2. **No degraded path yet.** §8.2 steps 3 and 4 (outage window, then degraded settlement) both revert
   `OracleUnavailable` until M6 adds §8.7. No withdrawal exists before M6, so no one is blocked.
3. **Oracle read.** The freeze calls the oracle with `staticcall` under `ORACLE_GAS_CAP` and reads exactly two words
   of the reply by hand (assembly): a revert, an out-of-gas, a short or long reply, an out-of-range value or a stale
   timestamp all yield `frozenPrice = 0` and the freeze completes. A Solidity `try` would not do: an ABI decode
   failure of the reply reverts the caller and would fail the freeze (tested with four malformed oracles).
4. **"Never zeroed" is weaker than ADR-023 said.** The freeze never `delete`s a slot and `seed` primes all eight with a
   non-zero placeholder, but a slot whose fields are all legitimately zero (no fees accrued, no idle left, and
   `periodIndex` in period 0) stores zero, and the next freeze then pays a 22.1k zero-to-non-zero write instead of 5k.
   The gas budget therefore uses the worst case, not the typical one.
5. **Measured `onBoundary` gas** (`snapshots/HoldfastVault.json`, test file `HoldfastVaultFreeze.t.sol`): typical
   (fees accrued) 128k-143k; period 1 after a fee-less period 185k-191k; absolute worst case with all eight slots
   reading zero 220k. ADR-027's 150k target holds for the typical case only.
6. **Limit.** `BOUNDARY_GAS_LIMIT = 450,000` (2x the 220k worst case, rounded up so the `/ 2` test has headroom);
   `BOUNDARY_GAS_RESERVE` is raised from 50,000 to 100,000 because `afterSwap` alone measures about 36k
   (`snapshots/HoldfastHook.json`) and the reserve must keep 2x headroom over it plus the catch path. The first swap at
   or after each boundary must therefore supply about 557k gas (`450k x 64/63 + 100k`); a swap with less reverts `InsufficientGasForBoundary` and nothing is skipped (T-20 fuzz).
   Estimators and routers that simulate the call obtain this automatically; a caller with a fixed gas limit below it
   fails once per period until someone supplies enough, or until a keeper settles (the pool is never bricked).
7. **Storage.** `periodEnd`, `poolInitialized` and the four range ticks share one slot; `state` and `periodIndex` share
   the slot after `Ownable2Step`'s pending owner. `FrozenQuantities` occupies slots 23-30 of the vault.
8. **Reentrancy.** `seed` and `settlePeriod` are `nonReentrant` (OZ `ReentrancyGuardTransient`).
9. **New library `PoolReader`** batches the freeze reads (17 slots, one `extsload(bytes32[])`) and is tested for
   equality with `StateLibrary` on live state at every tick position relative to both ranges (ADR-027).
**Consequences:** `SPEC.md §4.5, §5.1, §8`, `PARAMETERS.md`, `SECURITY.md T-20` and `ROADMAP.md M3` amended.

## ADR-031 — Vault size: the M3 vault is at the limit, so a split is proposed before M4
**Status:** Accepted with two amendments and one rejection, recorded as ADR-031a (M3 review). Where this text and
ADR-031a differ, ADR-031a governs.
**Context:** ADR-029 set ~20 kB after M4 as the trigger for a split proposal. M3 already reached 24,918 B against the
24,576 B limit and `make build` failed. Only micro-trims got it back under (below), leaving a 14 B margin, so the
trigger fired one milestone early. Lowering `optimizer_runs` to 1 saves only ~200 B, so tuning cannot help.
**Measurements** (`forge build --skip test --skip script --sizes`, runtime bytes; each figure is what was removed when
the function was stubbed, so overlaps are possible):

| Piece | Bytes |
|---|---|
| `_oraclePrice` (inlined at three call sites) | ~3,500 |
| `_closeAndOpen` (record build and store, 13-argument event, two hook calls) | ~2,800 |
| `_freeze` (`PoolReader` slots, decode, 8-slot store) | ~2,600 |
| Public struct getters (`params`, `policy`, `buckets`, `frozenQuantities`, `periodRecord`) | ~2,200 |
| `_onSettle` | ~1,100 |
| `_planSeed` | ~600 |
| `_onSeed` | ~900 |

Micro-trims applied in M3 (about -360 B): one shared `_now64()` instead of six checked casts; no `nonReentrant` on
`seed` (a re-entrant `seed` already reverts `AlreadySeeded`, because `state` leaves `Uninitialized` first); unchecked
narrowing in `_claim` (the PoolManager's `int128` deltas cannot overflow). No behaviour changed.
**Projection:** M4 (grade, escrow, bond), M5 (waterfall wiring), M6 (epoch flows, degraded path), M7 (rebalance,
keeper) and M8 (timelocks, guardian, sweep) will add roughly 15-20 kB on this layout, against 14 B of room.
**Proposal** (three parts; the first is required, the other two are recommended):
1. **`HoldfastSettlement`, a pure computation contract with no storage and no assets.** The vault reads storage,
   `staticcall`s `settle(...)` with the frozen quantities, ledger, parameters and flow totals, receives the grade,
   fee, cover, new ledger, outflow fractions and record fields, and applies them: writes storage, moves liquidity
   inside its own unlock, emits the events. Grading, waterfall, epoch pricing and the record builder live there.
   The vault stays the sole custodian (CLAUDE.md rule 2): the settlement contract holds no asset, no 6909 claim and
   no state, cannot be called to move value, and a wrong answer from it can only be a wrong number the vault
   re-checks with the accounting identity (`S + J + E == A`, I-02) before committing, so a bug there reverts the
   settlement instead of moving value. It is deployed once, immutable, and its address is an immutable of the vault.
   Alternative with the same effect and less surface: make the pure libraries `external` and link them (DELEGATECALL
   into code that cannot touch storage). I recommend the separate contract because it keeps an explicit, auditable
   trust boundary and works with plain `forge create`; the linked-library variant needs a library-address step in every
   deploy script.
2. **`HoldfastLens`, a view-only contract.** The vault exposes one `extsload(bytes32)`-style raw read (a few bytes)
   and the lens decodes `params`, `policy`, `buckets`, `frozenQuantities`, `periodRecord`, `previewValuation` from raw
   slots. This moves ~2.2 kB of ABI encoders (and every future view) out of the vault. `IHoldfastVault` keeps the
   scalar views; the struct views move to `IHoldfastLens`.
3. **Single oracle call site.** Route seed, freeze and settle through one non-inlined `_oraclePrice` (~2 kB saved).
**Budget after the split:** vault <= 20 kB at the end of M8, re-measured at each milestone end.
**Cost:** one extra deployed contract and an ABI-level struct hand-off per settlement (~10-20k gas). Tests: the
settlement contract is unit-tested exactly like the libraries today (pure, fuzzed), and an invariant asserts the
vault never applies an output that breaks I-02.
**Decision needed:** approve, amend or reject before M4 starts. Until then M4 is blocked on size: any grading,
escrow or bond code added to the current vault will not compile under the limit.

## ADR-031a — Amendments to ADR-031: immutable engine, identity re-check, no linked-library variant, lens
**Status:** Accepted (M3 review)
**Context:** ADR-031 proposed `HoldfastSettlement`, `HoldfastLens` and a single oracle call site to bring the vault
back under the size limit before M4. The review accepted it with the changes below.
**Decision:**
1. **The engine address is a vault immutable.** `HoldfastSettlement` is deployed first, and its address is a
   constructor argument of the vault (`VaultConfig.settlement`), stored as an `immutable`. There is no setter, owner
   or timelocked. The engine is stateless and has no privileged caller, so unlike the hook it needs no back-binding.
   Changing the engine means deploying a new vault.
2. **The vault re-checks the accounting identity before it commits.** After the settle unlock the vault values its own
   live positions and idle buckets at the settlement price (`A_live`, from `PositionValuation`, not from the engine)
   and requires the engine's reconciled `S + J + E == A_live` (ACCOUNTING.md §9.2). On mismatch the settlement reverts
   with `SettlementIdentityViolated()`; no state is written. The check catches an engine that fails to conserve
   value. It cannot catch a wrong-but-conserving number (for example a wrong fee), which is why the engine is
   immutable, pure, and tested like a library; the vault additionally keeps checked arithmetic on every ledger write
   (a cover larger than the bond or the escrow reverts instead of wrapping).
3. **The external-library alternative is rejected.** An `external` library function is called through the same
   `DELEGATECALL`/linking machinery as a separate contract, so it costs the same hand-off and adds a
   library-address step to every deployment script, while buying nothing a separate contract does not. It also runs
   with the vault's storage and balances in reach, which is a weaker trust boundary than a contract that has none.
4. **`HoldfastLens` is split out as proposed.** The vault exposes `extsload(bytes32)` and `extsload(bytes32, uint256)`
   (a few bytes, mirroring the PoolManager's own) and the lens decodes `params`, `policy`, `buckets`,
   `frozenQuantities`, `periodRecord`, `bondInfo` and `curatorInfo` from raw slots. `IHoldfastVault` keeps the scalar
   views; the struct views move to `IHoldfastLens`. The lens holds no state; a test pins every slot constant by
   comparing the decoded value with the value written through the vault.
5. **One oracle call site** as proposed.
6. **Size target.** The vault runtime is back under about 20 kB after the split, measured with
   `forge build --sizes` before any M4 code (not merely under 24,576 B), and re-measured at the end of M4 together
   with the engine and the lens.
**Consequences:** `ARCHITECTURE.md §2`, `SPEC.md §3.2`, `PARAMETERS.md §1`, `DEPLOYMENT.md` (deploy order: engine, hook,
vault, lens), `CLAUDE.md §5` and `ROADMAP.md` amended. ADR-029's trigger is satisfied and its item 4 is superseded.

## ADR-032 — Benchmark re-centre may swap, deterministically and oracle-bounded (resolves Q-12)
**Status:** Accepted (M3 review). Decision 6 (pulling the reference-pool timelock forward into M4) is superseded by ADR-033
decision 9: the reference pool is a constructor argument in M4 and its timelocked change stays in M8.
**Context:** Q-12. After a price move beyond the benchmark's range its inventory is single-sided (all token1 after a
rise, all token0 after a fall). A range centred on the new oracle price needs both tokens, so with "no swap, ever"
(SPEC.md §8.8 as written) the re-centre deploys no liquidity and the benchmark earns nothing in the next period. Grading
then compares the vault against a benchmark that earned zero fees, which favours the curator. The skip-the-fee patch
proposed in Q-12 option (d) only hides that: it withholds the curator's fee but leaves the benchmark broken, and it
costs honest curators their fee for a period in which the benchmark, not they, failed.
**Decision:**
1. **SPEC.md §8.8 and ACCOUNTING.md §3.3 are corrected.** After removing the benchmark's liquidity into
   `benchmarkIdle` and before adding the new range, settlement swaps `benchmarkIdle` through the reference pool (ADR-005,
   SPEC.md §7.3, never the curated pool) into the ratio the new range needs at the oracle price. "No swap" now applies only
   to the strategy redeploy (§8.9).
2. **Direction and size come only from the oracle price and the target range.** With `[lo, hi]` the new range and
   `P` the settlement price, the value share of token0 the range needs is
   `rho = need0 * p / (need0 * p + need1)` with `need0`, `need1` the amounts a unit of liquidity needs at `P` and
   `p = P^2` in quote per token0; the benchmark's value is `W = value(idle0, idle1, P)`; the target holdings are
   `t0 = rho * W / p` and `t1 = W - t0 * p`. If `idle0 > t0` it sells `idle0 - t0` token0; otherwise it sells
   `idle1 - t1` token1. A range that lies wholly on one side of `P` (extreme clamps) needs only that token. No curator,
   keeper or caller supplies any input. The plan is a pure function (`HoldfastSettlement.planBenchmarkSwap`) and is
   fuzzed.
3. **Same safety machinery as curator rebalance, but a refusal skips the swap and never reverts.** Withdrawals must
   not depend on a reference pool (CLAUDE.md rule 3), so every guard turns into "no swap this settlement":
   no reference pool configured; reference-pool spot more than `maxOracleDeviationBps` from `P`; the reference spot
   already beyond the price limit below; or a plan of zero. The swap itself runs with a `sqrtPriceLimitX96` derived
   from the oracle price and `maxSwapSlippageBps`, which makes `amountOut >= oracleMinOut` hold by construction (the
   average execution price is no worse than the limit price, and the limit includes the reference pool's fee), so it
   cannot fail on slippage; it fills as much as the limit allows and the rest stays idle. The limit is approximated
   with `sqrt(1 - x) ~ 1 - x/2`, which is never less restrictive than the exact root (T-21).
4. **No size cap beyond the benchmark itself.** The swap is bounded by `benchmarkIdle`, which is `benchmarkBps` of `A`
   (default 0.1%). `maxSwapBps` (a share of `V`) is not applied.
5. **The cost of the swap is a gap cost.** Fee and impact reduce the benchmark's value between `B1` and the next `B0`;
   `B0` is re-based from live state after the re-centre (SPEC.md §8.9), so the cost is in neither period's grade and is
   borne by depositors through the residual (ADR-007's gap approximation). It is bounded by `maxSwapSlippageBps` of a
   swap of at most half of a 0.1% position.
6. **Pull-forward:** the swap needs a reference pool, so `queueReferencePool` and `applyReferencePool` (listed in
   PARAMETERS.md §3, ROADMAP M8) are implemented in M4 with their final semantics; the rebalance that uses the same
   pool stays in M7. Events: `BenchmarkSwapped`, `BenchmarkSwapSkipped(reason)`.
7. **Regression guard.** The M4 test replays a large one-directional move, shows that the old logic would deploy no
   liquidity (computed in the test from the same balances with `LiquidityAmounts`), and shows the fix redeploying fully
   across three consecutive periods, one of them a partial reversal.
**Consequences:** `SPEC.md §8.8`, `ACCOUNTING.md §3.3`, `SECURITY.md` (T-21), `ARCHITECTURE.md §5.5`, `ROADMAP.md M4`
amended. Q-12 closed. Q-13 (below) records the same latent issue for `keeperRebalance`.

## ADR-032a — Amendment to ADR-032: a failed benchmark redeploy earns the curator no fee (T-21 backstop)
**Status:** Accepted (M4 close-out, reviewed deviation)
**Context:** ADR-032 fixed the cause of T-21 (the re-centre swap), and rejected a fee-skip patch *as the fix* because it hides a
broken benchmark and costs honest curators their fee. The swap can still be refused or fail (no usable reference pool, a
reference pool more than `maxOracleDeviationBps` from the oracle, a failing hook), in which case the benchmark is back in the
old state: single-sided, no liquidity, earning nothing, and the next grade favours the curator. ADR-032 leaves that to
`BenchmarkSwapSkipped` as a signal only.
**Decision:**
1. The redeploy step reports whether the benchmark could be put back into the pool. If it could not (`liquidityFor == 0` with
   the benchmark's whole inventory idle), the vault emits `BenchmarkRedeployFailed(periodIndex)` and records
   `benchRedeployFailed` for the period that opens.
2. For that period `feeEligible` is false (`HoldfastCurator.gradeFlags`): a positive grade accrues **no fee**. A loss still
   counts in full, so the backstop only ever removes a payment; it never reduces what depositors are owed.
3. The flag is rewritten at every settlement, so the next settlement that redeploys the benchmark clears it.
4. This is a backstop, not a replacement: with a working reference pool it never fires (T-21 tests).
**Consequences:** `SPEC.md §8.8`, `SECURITY.md` T-21 and `test/security/T-21_BenchmarkStarvation.t.sol` (two new tests, and
mutation-checked: removing the eligibility term fails both).

## ADR-033 — M4 scope, and the bond, escrow and curator semantics the spec left open
**Status:** Accepted (M4; restrictive defaults chosen where the documents were silent; review at the M4 sign-off)
**Context:** M4 implements `SPEC.md §7.5-§7.7, §8.3` and `ACCOUNTING.md §4-§6.1`. Replacement and retirement raise
questions of ownership the documents do not answer (who owns the bond, who is owed a fee earned by a curator who has since
been replaced), two edge cases can brick a settlement if left alone, and the vault outgrew its size limit while M4 was
written (see decision 11).
**Decision:**
1. **Scope.** Grade, performance fee, skill-loss cover, escrow accrue / claw / vest, bond post / cover / delayed withdrawal,
   `retire`, `replaceCurator`, `curatorActive` and `curatorLiable`, `claimCuratorFees`, and the benchmark inventory swap
   (ADR-032). All computation is in `HoldfastSettlement` or an existing library; the vault reads, calls, applies and
   re-checks (ADR-031a).
2. **The waterfall is M5, so `S` is unchanged.** After M4, a settlement leaves `S` as it was and sets
   `J = A_live - S - E_new` through the reconciliation of `ACCOUNTING.md §9.2`. `S + J + E == A_live` therefore holds exactly
   (I-02) from M4 on, no coupon is paid, and a loss is absorbed by `J` and, past `J`, by `S` (the reconcile's shortfall
   branch, `RoundingShortfall`). `GradeResult.d1Quote` is computed and tested now and consumed by M5.
3. **Outflows are only the vesting escrow.** `O = E_vest`; M6 adds withdrawals to the same `outflowFractionE18` path.
   The tokens that leave (`f` of each position's liquidity, `f` of each idle bucket, after the fees are collected) go to the
   `curatorPayable` bucket in kind, per `ACCOUNTING.md §8.3`.
4. **The bond belongs to the seat, not to an address.** `postBond` is open to anyone. A pending withdrawal records its
   recipient (the curator who requested it); that recipient, not the current curator, may call `executeBondWithdrawal`, so
   a replaced curator who asked before being replaced can still collect (SPEC §7.7). Bond that was not requested stays with
   the vault for the successor.
5. **Execution pays what remains, never more, and never strands the request.** The payout is
   `min(pending, bond1)` and, unless the curator is retired, at most `bond1 - requiredBond` where
   `requiredBond = ceil(minBondBps x A)` at the last settlement (stored at every settlement and at the seed). The request
   is cleared by execution; any part not paid lapses. A loss in the delay is therefore deducted first (SPEC §7.5) and the
   curator cannot dip below the minimum.
6. **Fees belong to the seat's current curator, and the seat must be clear before it changes hands.** `periodCurator` (the
   curator at period open) and `curatorLiable` are captured at every period open. A curator replaced mid-period earns no fee
   for that period (`feeEligible = false`), though a loss still counts against the bond. `replaceCurator` additionally
   requires `E == 0` and an empty `curatorPayable` (`CuratorFeesOutstanding`): escrow vests at the next settlement of an
   inactive curator, and `claimCuratorFees` is callable by anyone and always pays `curator`, so the owner (or a keeper) can
   flush the balance. Thus no fee can ever pass to a successor, with no per-owner ledger.
7. **`curatorActive`** is `!retired && bond1 >= requiredBond`, evaluated at `seed` and after every settlement (with the bond
   after any cover). `retire()` sets it false at once and keeps the running period's liability. `replaceCurator` requires
   `!curatorActive`, clears `retired` for the new curator and leaves `curatorActive` false until the next settlement.
8. **Two non-reverting edge cases in `HoldfastSettlement.grade`.** The new escrow is capped at what remains of the pool
   after the vesting escrow and the bond cover (`A1 + coverBond - E_vest`), and `D1` saturates at zero. Without them a crash
   with a large outstanding escrow would make the identity unsatisfiable or underflow and block the settlement
   (CLAUDE.md rule 3).
9. **The reference-pool swap is non-blocking, and the reference pool is a constructor argument in M4.** The swap runs under
   `REFERENCE_SWAP_GAS_CAP` (1,000,000 gas) inside a `try`, so a reverting or gas-burning hook on the reference pool cannot
   stop a settlement; the failure is `BenchmarkSwapSkipped(SwapFailed)`. The pool's identity (hook, fee, tick spacing; its
   currencies are the curated pool's) is `VaultConfig.referencePool`, validated at construction (static fee below 100%, a hook
   other than ours); `tickSpacing == 0` means none and the swap is skipped. **This supersedes ADR-032 decision 6:**
   `queueReferencePool` / `applyReferencePool` are not built in M4 (they did not fit under the size limit) and remain M8, where
   `ROADMAP.md` placed them, so the reference pool cannot be changed until then.
10. **Interfaces.** The struct views (`params`, `policy`, `buckets`, `frozenQuantities`, `periodRecord`, `bondInfo`,
    `curatorInfo`, `referencePoolKey`, `accountedBalance`) are served by `HoldfastLens` (ADR-031a). The vault's raw read is
    the bulk `extsload(startSlot, n)` only. New errors: `SettlementIdentityViolated`, `CuratorFeesOutstanding`. New events:
    `BenchmarkSwapped`, `BenchmarkSwapSkipped`.
11. **Size, measured at the end of M4 (`forge build --sizes`).** Offloading everything pure to the engine
    (`planSeed`, `planSettle`, `grade`, `planBenchmarkSwap`, `planOutflow`, `liquidityFor`, `values`, `reconcile`), looping the
    duplicated `PoolReader` decode and the two redeploys through single copies, making the position salts immutable so the
    position-modifying code is not cloned per literal, and packing the frozen words directly took the vault from 29,951 B to
    24,467 B: **109 B below the 24,576 B limit and well above the 20 kB target**. The engine is 9.4 kB and the lens 6.5 kB.
    Epoch flows, rebalancing and the timelocked configuration (M6-M8) cannot fit in this contract; ADR-034 (proposed, below)
    must be decided before M5 starts.
**Consequences:** `SPEC.md §7.5-§7.7, §8`, `PARAMETERS.md §1, §3, §5`, `ACCOUNTING.md §5-§6.1`, `SECURITY.md` T-10/T-11/T-21,
`DEPLOYMENT.md`, `TESTING.md`, `ROADMAP.md` amended. Open for review: the choices in 4 to 6 are mine where the spec was silent.

## ADR-034 — `HoldfastCurator`: a stateful, non-custodial curator seat (supersedes the proposal; resolves the M4 size gate)
**Status:** Accepted (M4 close-out). Supersedes the proposed ADR-034 and its option 1 (`HoldfastCuratorBook`).
**Context:** The vault was 24,467 B of 24,576 B at the end of M4 and M5-M8 add more. The curator seat (who the curator is,
whether it is active and liable, the policy, the withdrawal timer, and the bond / escrow / vested bookkeeping) is
state-and-rules code that does not need custody.
**Decision:**
1. **One new contract, `HoldfastCurator`, holding no assets.** It holds: the curator, the seat state (`CuratorState`), the
   curator policy, the pending bond withdrawal (the timer), and the books of the bond (`bond1`), the required bond, the escrow
   `E` and the vested, unclaimed balance. It holds **no tokens and no ERC-6909 claims, has no `delegatecall`, never calls the
   PoolManager, and has no owner of its own** (the vault's owner is its owner, read from the vault). The vault remains the sole
   holder of every claim.
2. **The address is a vault immutable, set once, with no setter.** The vault's constructor creates the book
   (`new HoldfastCurator(address(this), curator, policy)`), so each side's address is fixed and no deployment-order or
   set-once-later state exists. `HoldfastCurator.VAULT` is immutable too.
3. **Who does what.** Functions that **move no asset** live on the book and are called on it directly: `requestBondWithdrawal`,
   `retire`, `replaceCurator`. Functions that **move assets** stay on the vault, and follow one pattern, as with
   `HoldfastSettlement`: the book computes the amount and updates its books (`executeWithdrawal`, `claimVested`,
   `recordBondPost`, `recordSettlement`, `recordSeed`, all `onlyVault`); the vault moves the assets; then the vault
   re-validates before the transaction can commit (decision 4). The skill-loss cover and the fee are still computed by
   `HoldfastSettlement` (ADR-031a) and merely recorded by the book.
4. **Re-validation (`HoldfastVault._reconcileBooks`)**, after every asset movement that touches the seat (post, withdrawal,
   claim, seed, settlement): (a) `S + J + E == V0 + B0` on the vault's own ledger (I-02; `SettlementIdentityViolated`), and
   (b) **I-13**: the book's `bond1`, `escrowQuote` and vested balance equal the vault's `bond1` bucket, its `E` and its
   `curatorPayable` bucket, exactly (`BooksMismatch`). A mismatch reverts the vault's and the book's writes together.
5. **Reentrancy and consistency.** Every book function that changes books is `onlyVault`, and the vault calls it from
   `nonReentrant` entry points. The three functions open to others touch only the book's own state. The book makes external
   calls only to read (`owner`, `periodIndex`, one `extsload` of the `bondUnlockPeriods` byte, slot 18), so it cannot be a
   reentrancy vector. Execution order is: the book changes, the vault moves, the vault checks.
6. **The event and error catalogue stays in `IHoldfastVault`**; the book emits and reverts with those declarations, so
   consumers decode one interface. The book's own function surface is `IHoldfastCurator`.
7. **Lens and storage.** The vault's `curator`, `_policy`, `_cs`, `_bw` and `_requiredBond1` are removed, which renumbers the
   slots the lens reads (`buckets` 5, `ledger` 13, `params` 18, `frozen` 21, `records` 29, `reference` 30). The lens reads the
   curator, the bond and the policy through the book's `snapshot()` / `policy()`.
8. **A new invariant, I-13**, enforced at every commit (decision 4) and by the invariant suites, with T-22 as the threat.
9. **Size, measured (`forge build --sizes`).** Vault 24,562 B (14 B below the limit), book 4,608 B, engine 9,362 B, lens 6,565 B.
   **The ~20 kB target is not met.** Moving the three non-asset functions out was almost cancelled by the new call sites: each
   external call to the book costs ABI code, and the vault ended only 25 B *below* its size with the ADR-032a backstop but before the split (24,587 B), and only after the events
   were moved into the book, a shared payout path, a one-field policy getter and moving the `bondUnlockPeriods` read to the
   book. Attributing the deployed bytecode by source map, about 12.7 kB of the vault is compiler-generated ABI
   encoding and decoding of the nested structs that cross the vault / engine boundary (`GradeInput`, `GradeResult`,
   `FrozenQuantities`, the 17-field `PeriodRecord` return), which no curator-side split reaches. M5-M8 therefore still need a
   further reduction before they start; see Q-14.
10. **Gas (TESTING.md §8 requires a note above 2%).** The book is a second contract: each recorded settlement makes the vault's
    calls to `recordSettlement`, `gradeFlags`, `reconciles` and the policy read. A real `settlePeriod` costs 2.5% to 3.6% more
    (about 17k gas; `HoldfastVaultSettleTest` +2.5%, the vest and escrow integration flows +2.8% to +3.6%); `requestBondWithdrawal`
    +4.0% (an `extsload` and two reads of the vault). The swap path is untouched, and the boundary freeze, which has a hard limit,
    is cheaper in its worst-case test (454,633 to 420,345). `.gas-snapshot` is regenerated with this change.
**Consequences:** `ARCHITECTURE.md §2-§3`, `SPEC.md §7.5-§7.7`, `SECURITY.md` (T-22, I-13), `DEPLOYMENT.md`, `TESTING.md`,
`ROADMAP.md` M4, `CLAUDE.md §5` amended; `HoldfastLens`, tests and handlers moved to the book.

---

## ADR-035 — Reduced M5–M7 implementation and storage-coupled contract split
**Status:** Accepted for the current demo build; the omitted behaviors remain unimplemented and the corresponding roadmap
acceptance criteria remain open.
**Context:** After the M4 curator split, the vault had only 13 bytes of runtime headroom (24,563 of 24,576 bytes). Tranches,
epoch flows, and curator rebalancing could not be added without moving code and reducing the vault/engine ABI payloads.
**Decision:**
1. **Separate the epoch book.** `HoldfastFlows` owns the StableLP and ActiveLP tokens and implements request aggregation,
   share pricing, waterfall allocation, settlement bookkeeping, and claims. It is non-custodial: deposits, refunds, and
   payouts remain ERC-6909 claims held by the vault. The flows book is deployed first against the predicted vault address;
   the vault receives its address in `VaultConfig`, verifies `flows.vault()`, and reads the two token addresses. This makes
   the book the only tranche-token minter.
2. **Reduce settlement ABI marshalling.** The settlement engine's `*FromVault` entry points read the calling vault's
   positions, idle balances, parameters, ranges, and settlement data through `extsload` using fixed storage slots. The
   engine remains stateless and only accepts these paths when called by the vault's own call flow; it does not hold assets.
   `HoldfastLens` decodes struct views from the same vault layout. `settlePeriod()` no longer returns a period record;
   callers read it from `lens.periodRecord(index)`. The ledger and current period are also lens reads.
3. **Keep bond/fee books with the curator seat.** Bond posting, withdrawal execution, and vested-fee claims are entry points
   on `HoldfastCurator`. That book computes and records obligations but holds no tokens or 6909 claims; the vault moves
   assets and calls `_reconcileBooks()` to enforce both `S + J + E == A` and the curator-book ledger identity before
   changes can commit. This extends ADR-034's non-custodial book pattern.
4. **Preserve the vault slot layout deliberately.** The vault uses `Ownable` (single-step ownership transfer) and keeps a
   reserved slot where `Ownable2Step` previously stored `_pendingOwner`. The engine, lens, and curator book depend on
   fixed slots and packed offsets. Any storage-order or packed-struct change must update those readers and their
   storage-layout tests in the same change.
5. **Ship the reduced curator rebalance only.** `rebalance(lower, upper)` accepts range bounds only. The vault performs
   the deterministic reference-pool balancing swap inside its unlock; the curator cannot choose swap direction, amount,
   recipient, or deadline. There is no rebalance counter. The reference pool is fixed at construction, with no
   timelocked replacement. Keeper rebalance and reference-pool queue/apply are deferred.
6. **Keep omitted safeguards explicit.** This build has no degraded settlement, pause, unaccounted-asset sweep,
   timelocked M8 parameter changes, minimum request size, or TVL cap. Requests are accepted only in `Open`. In particular,
   oracle failure can prevent settlement and therefore delay queued withdrawals; this is a known liveness gap, not a
   satisfied withdrawal invariant.
7. **Size.** `forge build --sizes` reports `HoldfastVault` runtime size of 24,563 bytes, 13 bytes below EIP-170. Further
   vault changes require an equivalent code-size reduction; do not rely on comments or source-level size estimates.
**Consequences:** `ARCHITECTURE.md`, `SECURITY.md`, `ROADMAP.md`, `DEPLOYMENT.md`, `DEMO.md`, `README.md`, and `CLAUDE.md`
describe the reduced architecture and open limitations. No original SPEC behavior is declared complete merely by this
implementation; omitted acceptance criteria remain open.

## Open questions

| # | Question | Current restrictive default |
|---|---|---|
| Q-1 | Production oracle support | Current scripts use `MockPriceOracle` only; no Chainlink adapter is implemented |
| Q-2 | Reference pool on Sepolia for rebalance swaps | Deploy our own no-hook pool of the same mock pair with deep liquidity in the demo script |
| Q-3 | Should bond accept token0 as well? | token1 only |
| Q-4 | Per-period bond cover cap default | uncapped (`bondCoverCapBps = 10000`) |
| Q-13 | Whether to implement the `keeperRebalance` path in `SPEC.md §7.4` | Deferred by ADR-035; current build has no keeper rebalance |


Q-14's size question was resolved for the reduced build by ADR-035. Q-12 was resolved by ADR-032.
Q-11 was resolved by ADR-029. Q-10 was resolved by ADR-027. Q-5 to Q-9 were resolved at the M0
review: Q-5 by ADR-023, Q-6 by `DEPLOYMENT.md §4` / `ARCHITECTURE.md §2`, Q-7, Q-8 and Q-9 by ADR-024.
