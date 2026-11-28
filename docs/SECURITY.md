# SECURITY.md — Threat model, invariants, trust assumptions

> Status: **Normative threat model; implementation is incomplete.** The current reduced build has passing
> tests for T-01, T-02, T-10, T-11, T-12, T-20, T-21, and T-22 only. Other threats below are open unless
> their tests are present; do not treat this document or the current build as a completed security review.

---

## 1. Assets at risk

| Asset | Owner | Where |
|---|---|---|
| Depositor capital (S, J claims) | depositors | vault & benchmark positions, idle 6909 claims |
| Pending deposits / payouts / refunds | individual users | 6909 claims, vault ledger |
| Curator bond | curator (until slashed) | `bond1` 6909 claim |
| Curator escrow / payable | curator | ledger claim / 6909 |
| Integrity of the grade | everyone | frozen quantities, oracle, benchmark |
| Liveness of swaps | traders | hook callbacks |
| Liveness of withdrawals | depositors | settlement path |

## 2. Actors and trust

| Actor | Trust | Assumed capabilities |
|---|---|---|
| Trader / MEV searcher | none | arbitrary swaps, multi-tx sandwiches, flash loans, can be the block builder for one block |
| Depositor | none | arbitrary deposit/withdraw timing |
| Curator | **adversarial to depositors** | controls rebalance params and timing within bounds; may also be a keeper and a trader |
| Keeper | none | calls permissionless functions at chosen times |
| Owner | trusted-but-bounded | only actions in `PARAMETERS.md`, with delays |
| Guardian | trusted-but-bounded | pause only |
| Oracle | trusted for price within staleness/deviation bounds | may go stale or be unavailable |
| PoolManager | fully trusted | canonical v4 |

The **curator is the primary adversary** in the model: everything they can do is assumed to be done
maliciously and must be bounded.

---

## 3. Threats

### T-01 External liquidity in the curated pool
*Attack:* someone adds liquidity, dilutes fees, or games the benchmark's share.
*Mitigation:* `beforeAddLiquidity` reverts unless `sender == vault` (`SPEC §4.3`).
*Test:* adds via `PoolModifyLiquidityTest` and v4 `PositionManager` revert.

### T-02 Donation inflates the benchmark or vault
*Attack:* `donate()` credits in-range positions; curator donates to whichever position helps the grade.
*Mitigation:* `beforeDonate` always reverts (`SPEC §4.4`).
*Test:* donate reverts.

### T-03 Curator chooses an easy benchmark
*Attack:* move the vault into a dead range right before the boundary so the next benchmark (if it copied
the vault's range) earns nothing.
*Mitigation:* benchmark range is derived only from the oracle price and the immutable half-width
(`SPEC §8.8`). Curator rebalances are blocked in `Closing`.
*Test:* curator parks out of range before boundary; next benchmark is still oracle-centred; grade negative.

### T-04 Settlement timing optionality
*Attack:* curator-as-keeper waits for a favourable moment to end the period.
*Mitigation:* quantities are frozen at the **first swap after `periodEnd`** (any trader), or at the first
`settlePeriod` call — whichever comes first. Price uses `frozenPrice` when available. Curator cannot
rebalance after `periodEnd`. Residual optionality: if no swaps occur, the first caller freezes; price is
the oracle's at that time — bounded by oracle update cadence. (ADR-006)
*Test:* curator delays settlement; grade equals grade computed at freeze.

### T-05 Spot manipulation of valuation
*Attack:* push spot to inflate `V1` relative to `B1` (different compositions) at freeze time.
*Mitigation:* valuation uses the oracle price only (`A§3.1`). Spot never enters `V`/`B`.
*Test:* large swap before freeze; `V1`, `B1` unchanged vs control.

### T-06 Rebalance at a manipulated price (curator self-sandwich)
*Attack:* curator pushes spot, rebalances (adds liquidity at a bad ratio), and swaps back, extracting value.
*Mitigation:* `|spot − oracle| ≤ maxOracleDeviationBps` at rebalance; `rebalanceCooldown`; swap size cap
`maxSwapBps`; oracle-bounded `minOut` (`SPEC §7.2`).
*Test:* manipulated spot → revert; at the deviation edge, measure max extractable value < bound analytic.

### T-07 Sandwiching settlement liquidity adds
*Attack:* manipulate spot before `settlePeriod`, so benchmark re-centre / redeploy adds at a bad ratio.
*Mitigation:* spot guard on any add during settlement (`SPEC §8.2`); retry next block.
*Test:* manipulated spot → settlement reverts; healthy spot → succeeds.

### T-08 Deposit/withdraw price arbitrage
*Attack:* deposit right before a known gain or withdraw before a known loss at a stale share price.
*Mitigation:* all flows execute at the **next** settlement at the post-waterfall price; requests made in
`Closing` are rejected in this build; requests are accepted only while `state == Open` (ADR-035).
*Test:* `test/integration/Flows.t.sol:test_request_whileClosing_reverts`. Full price-arbitrage coverage remains open.

### T-09 Share price inflation / first-depositor attack
*Attack:* manipulate `pps` while supply is tiny.
*Mitigation:* shares minted only at settlement from oracle-valued deposits; ERC-4626-style virtual offset
(`virtualShares = 10^max(6, 18 - token1Decimals)`, ADR-022, ADR-026) multiplies the cost of any inflation attack by 10^6 and keeps pricing defined
for an empty or wiped tranche; deployer seeds ActiveLP with a
minimum (`DEPLOYMENT.md §5`); donations impossible (T-02); direct 6909 transfers to the vault do not
change the ledger (ledger reconciles buckets, not raw balances). Excess claims are not sweepable in this
build (ADR-035).
*Test:* direct-transfer/pps coverage is not present in the current security suite; open.

### T-10 Bond escape
*Attack:* curator withdraws bond right before a losing period settles; or retires mid-period.
*Mitigation:* bond withdrawals delayed by `bondUnlockPeriods` settlements; liability fixed at period open
(`A§4.1`); losses during the delay are deducted first (`SPEC §7.5`).
*Test:* `test/security/T-10_BondEscape.t.sol`: retire mid-period then lose, the bond still pays; a withdrawal requested before a losing
period cannot be executed before `bondUnlockPeriods` and pays what is left after the cover.

### T-11 Escrow escape
*Attack:* take fees immediately after a lucky period, before the next period reveals losses.
*Mitigation:* fees escrowed one full period and clawed first (`A§6.1`).
*Test:* `test/security/T-11_EscrowEscape.t.sol`: Example 3 in `ACCOUNTING.md` through real settlements; the fee is not claimable
until a full period has passed, and a loss claws it first.

### T-21 Benchmark starvation after a one-directional move
*Attack:* none needed; it is a failure of the rule. After a large move the benchmark's inventory is single-sided, so
re-centring on the new oracle price adds no liquidity (a range containing the price needs both tokens). The benchmark
then earns nothing in the next period while the vault does, the grade compares against a position that earned zero
fees, and the curator is overpaid. A curator who expects a trending market profits from the omission.
*Mitigation:* the re-centre balances the benchmark's inventory with a deterministic swap through the reference pool
(`SPEC §8.8`, ADR-032): direction and size from the oracle price, the new range and the balances only; same guards as
a curator rebalance (`maxOracleDeviationBps`, `oracleMinOut`, `maxSwapSlippageBps`) enforced by a price limit; any
refusal skips the swap rather than reverting, so withdrawals never depend on the reference pool (rule 3).
*Backstop (ADR-032a):* if the benchmark still cannot be redeployed (the swap was refused or failed), the vault emits
`BenchmarkRedeployFailed` and the period that opens accrues **no performance fee**; a loss still counts. The grade is then
never a payment against a benchmark that earned nothing.
*Residual risk:* with no usable reference pool, or one more than `maxOracleDeviationBps` from the oracle, the swap is
skipped and the benchmark stays under-deployed for that period (`BenchmarkSwapSkipped` is the signal), the curator earns no
fee for it, and depositors get no performance measurement. The reference pool is immutable after construction (ADR-035).
*Test:* `test/security/T-21_BenchmarkStarvation.t.sol`: a large one-directional move; the old logic's deployable
liquidity is zero (regression guard); the fix redeploys fully across three consecutive periods, one a partial reversal;
plus the fuzzed plan and every skip path; `test_backstop_*` force the swap to be refused and require the event, a positive grade
with `feeQuote == 0`, no escrow, and the flag clearing at the next settlement that redeploys.

### T-22 The curator contract and the vault disagree (ADR-034)
*Attack:* none needed; a bug, or a future change, that moves value in the vault without the curator contract's books (or the
reverse) would let the bond, the escrow or the vested balance be paid twice or never.
*Mitigation:* the curator contract is non-custodial and `onlyVault`; for every asset-moving function it computes the amount and
the vault moves it, and the vault then re-validates `S + J + E == A` and I-13 before the transaction commits
(`HoldfastVault._reconcileBooks`); a mismatch reverts both contracts' writes. No `delegatecall`, no setter, no owner.
*Test:* `test/security/T-22_CuratorBookDesync.t.sol` corrupts the book (bond, escrow) and the vault's ledger directly in storage
and requires `postBond`, `executeBondWithdrawal`, `claimCuratorFees` and `settlePeriod` to refuse; it also checks I-13 through
every flow and that the book holds no ERC-20 and no claim. Mutation-checked: removing the I-13 check fails four of them,
removing the identity check fails one.

### T-12 Swap DoS via the hook
*Attack:* make the boundary callback revert or burn gas on every swap.
*Mitigation:* `try/catch` with `BOUNDARY_GAS_LIMIT`; "fired" flag set before the call; `afterSwap` O(1)
local-only (`SPEC §4.5–4.6`).
*Test:* vault mock that reverts / loops → swaps succeed; second swap does not retry.

### T-20 Boundary gas griefing
*Attack:* a swapper (e.g. the curator) supplies just enough gas that the boundary call into the vault runs out of
gas. The hook's fired flag is already set, so the freeze silently fails and the first `settlePeriod` caller picks
the freeze moment, bypassing T-04.
*Mitigation:* before the `try`, the hook requires `gasleft() >= BOUNDARY_GAS_LIMIT * 64 / 63 + BOUNDARY_GAS_RESERVE`
and otherwise reverts `InsufficientGasForBoundary()` (ADR-023); `onBoundary` is budgeted below
`BOUNDARY_GAS_LIMIT / 2` (the limit is sized from the measured worst case, ADR-030) and its storage is never deleted and is primed non-zero at seed, so its gas is bounded. The revert depends only on the
caller's gas, never on vault or oracle state.
*Test:* a first swap past the boundary with too little gas reverts; with enough gas the freeze happens and a vault
that burns all forwarded gas still cannot fail the swap.

### T-13 Withdrawal liveness
*Attack:* oracle outage, pause, or curator inactivity traps funds.
*Mitigation:* `settlePeriod` is permissionless and curator inactivity does not block it, but this build
has neither pause nor the oracle-free degraded-settlement path. An unavailable oracle can make settlement
revert and delay queued withdrawals. This threat is **unmitigated**; the required liveness guarantee is
not satisfied (ADR-035).
*Test:* no T-13 test exists; open finding.

### T-14 Reentrancy
*Attack:* ERC-20 callbacks or unlock re-entry during deposit/claim.
*Mitigation:* all asset movement happens inside `unlockCallback` which verifies `msg.sender == poolManager`;
public entrypoints set state before `unlock`; tokens are non-hook ERC-20 (no ERC-777 support claimed);
transient reentrancy lock on public entrypoints.
*Test:* malicious token with transfer hook attempting re-entry → reverts.

### T-15 Rounding drain
*Attack:* many tiny deposits/withdrawals to farm rounding.
*Mitigation:* rounding rules (`A§9`) are against the claimant and residuals go to ActiveLP. User request
minimums are not enforced in this build (ADR-035), so dust-operation coverage remains open.
*Test:* invariant suite covers ledger reconciliation; tiny-request fuzz coverage is open.

### T-16 Malicious reference pool
*Attack:* owner (or compromised owner) points rebalance swaps at a manipulated pool.
*Mitigation:* the reference pool is fixed at construction, not owner-changeable or timelocked. Swaps
are bounded by an oracle-derived price limit. A bad or unusable pool cannot be replaced without deploying
a new vault (ADR-035).
*Test:* T-21 covers settlement swap refusal; curator-rebalance malicious-pool coverage is open.

### T-17 Oracle manipulation / misconfiguration
*Attack:* stale or wrong price.
*Mitigation:* the vault checks freshness and deviation for operations that use the oracle. Oracle changes
are not supported in this build; the deployment script uses a mock oracle (ADR-035).
*Residual risk:* a wrong-but-fresh oracle misgrades the curator and misvalues flows. Chainlink adapter
and sequencer-check certification are not part of this milestone.

### T-18 Gap fees attribution
*Attack:* none direct; fairness concern — fees between freeze and settlement are graded in neither period.
*Mitigation:* bounded by settlement delay; curator can't act in the gap (ADR-007).

### T-19 Unsupported tokens
*Attack:* fee-on-transfer or rebasing tokens break bucket accounting.
*Mitigation:* deployment allowlist in config; deposit flow verifies `settle()` returned exactly the amount
transferred (`paid == amount`) and reverts otherwise.
*Test:* fee-on-transfer mock → deposit reverts.

---

## 4. Invariants (enforced by `test/invariant/`)

| ID | Invariant |
|---|---|
| I-01 | Per currency: PoolManager 6909 balance of vault == sum of ledger buckets (`ARCHITECTURE §3`) |
| I-02 | After every settlement: `S + J + E == A_live` exactly (J residual) |
| I-03 | The curated pool's total liquidity at any tick == vault position + benchmark position contributions (no foreign liquidity) |
| I-04 | `S` never decreases in a settlement where `J0 > loss` (StableLP absorbs last) |
| I-05 | Curator payable + escrow only increase via `grade > 0` settlements |
| I-06 | Bond only decreases by (a) skill-loss cover, (b) delayed withdrawal |
| I-07 | No function callable by the curator transfers assets to any address other than the PoolManager on behalf of the vault's own positions/buckets |
| I-08 | **Not satisfied in this build:** a withdrawal request is processed at a later successful settlement; oracle failure can block settlement and there is no degraded path (ADR-035) |
| I-09 | Hook callbacks never revert for swaps (fuzzed vault/oracle states) |
| I-10 | `valueFor(supply_t, claim_t, supply_t) ≤ claim_t` (no over-minting; ADR-022) |
| I-11 | Benchmark range at period open is always oracle-centred with the immutable half-width |
| I-12 | Sum of user claimable payouts per epoch ≤ epoch payout bucket |
| I-13 | The curator contract's books equal the vault's ledger exactly: `book.bond1 == bond1`, `book.escrow == E`, `book.vested == curatorPayable` (ADR-034) |

---

## 5. Known limitations (documented, accepted)

- Oracle correctness is trusted within bounds.
- Gap fees are ungraded (bounded).
- The benchmark is a dust position; at very small `benchmarkBps` and tiny TVL, fee rounding adds noise to
  the grade. `benchmarkBps` lower bound and a minimum benchmark liquidity guard mitigate this.
- In-kind withdrawals deliver the vault's current composition, not a chosen token.
- Single curator per vault.
- No oracle-free degraded settlement, pause, timelocked parameter/oracle updates, unaccounted-claim sweep, or keeper rebalance.
- Reference-pool identity is fixed at construction; a failed pool requires a new vault.
- Requests are accepted only while the period is `Open`; requests during `Closing` revert.
- No minimum request size or TVL cap is enforced on user flows.
- `HoldfastVault` has only 13 bytes of EIP-170 runtime headroom; any added vault logic needs a corresponding size cut.

---

## 6. Pre-submission review checklist

- [ ] Every T-XX has a passing test.
- [ ] Every I-XX in invariant suite at ≥ 256 runs × 500 depth.
- [ ] Slither run, all findings triaged in `docs/DECISIONS.md` (accepted/fixed).
- [ ] No `tx.origin`, no `delegatecall`, no `selfdestruct`, no unchecked external call results.
- [ ] All privileged functions match `PARAMETERS.md` exactly.
