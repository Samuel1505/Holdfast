# ACCOUNTING.md — All the math

> Status: **Normative.** Second in precedence after `SPEC.md`. Every formula here maps to exactly one
> library function (named in each section). The worked examples in §11 MUST exist as unit tests
> (`test/unit/AccountingExamples.t.sol`) before the corresponding library is implemented.

---

## 1. Units and number formats

| Quantity | Type | Unit / scale |
|---|---|---|
| Token amounts | `uint256` | raw token units (respect decimals; never normalise to 18) |
| Value | `uint256` (claims) / `int256` (PnL, grade) | **quote units = raw token1 units** |
| Price | `uint160 sqrtPriceX96` | `sqrt(token1_raw / token0_raw) × 2^96` |
| Liquidity | `uint128` | v4 liquidity units |
| Fee growth | `uint256` | Q128 per unit liquidity |
| Basis points | `uint16`/`uint256` | `1 bps = 1/10_000`; `BPS = 10_000` |
| Share price | `uint256` | quote units per 1e18 shares, scaled by `1e18` (`PPS_SCALE = 1e18`) |

All multiplications that can overflow 256 bits use `FullMath.mulDiv` / `mulDivRoundingUp` from v4-core.
Signed values use OpenZeppelin `SafeCast`.

---

## 2. Price math — `PriceMath.sol`

### 2.1 Value of an inventory at a price

```
priceX96   = sqrtPriceX96² / 2^96                           (token1 per token0, Q96)
value(a0, a1, sqrtP) = a0 × sqrtP / 2^96 × sqrtP / 2^96 + a1
```
Implemented as two chained `mulDiv` to avoid overflow:
`v0 = mulDiv(mulDiv(a0, sqrtP, Q96), sqrtP, Q96)`; `value = v0 + a1`. **Rounds down.**

### 2.2 Oracle tick

`oracleTick = TickMath.getTickAtSqrtPrice(sqrtP)`; aligned centre `= floorToSpacing(oracleTick, tickSpacing)`
(floor towards −∞ for negative ticks).

### 2.3 Spot/oracle deviation

```
deviationBps = |priceX96(spot) − priceX96(oracle)| × BPS / priceX96(oracle)        (round up)
```
`PriceMath.deviationBps` evaluates this exactly on the square roots, `(hi − lo)(hi + lo) × BPS / oracleSqrt²`,
rounding up at each step, because `priceX96` itself floors to 0 near `MIN_SQRT_PRICE`. If the larger root is at
least `2^64` times the smaller the function saturates at `type(uint256).max` (any bound rejects it).
Compared against `maxOracleDeviationBps`. Rounding up makes the check conservative.

---

## 3. Position valuation — `PositionValuation.sol`

### 3.1 Principal amounts at a price
`(a0, a1)` from v4-core's `SqrtPriceMath.getAmount0Delta` / `getAmount1Delta` with `roundUp = false` (rounds down):
below the range all token0 over `[sqrtLower, sqrtUpper]`, above it all token1, inside it token0 over
`[sqrtP, sqrtUpper]` and token1 over `[sqrtLower, sqrtP]`. (v4-periphery's `LiquidityAmounts` offers only the
inverse, amounts → liquidity; ADR-025.) **Valuation uses the oracle `sqrtP`, never spot**, so a manipulated spot price cannot move `V`/`B`.

### 3.2 Uncollected fees
```
(feeGrowthInside0, feeGrowthInside1) = StateLibrary.getFeeGrowthInside(pm, poolId, lower, upper)
(L, last0, last1)                    = StateLibrary.getPositionInfo(pm, poolId, vault, lower, upper, salt)
fees_i = mulDiv(feeGrowthInside_i − last_i, L, Q128)        (unchecked subtraction: fee growth wraps by design)
```
Rounds down (matches v4's own fee accounting).

### 3.3 Benchmark range
```
centre = floorToSpacing(getTickAtSqrtPrice(P), tickSpacing)
benchLower = max(centre − benchmarkHalfWidthTicks, minUsableTick(tickSpacing))
benchUpper = min(centre + benchmarkHalfWidthTicks, maxUsableTick(tickSpacing))
```
The clamp keeps settlement from reverting at extreme prices (rule 3); `centre` itself is raised to
`minUsableTick` when flooring pushes it below (ADR-025).
`benchmarkHalfWidthTicks` is a multiple of `tickSpacing` (validated at construction). The **range** is
derived from the oracle price `P`; the **liquidity actually added** must be computed at the curated pool's
**spot** price, because that is what the PoolManager charges:
`L = LiquidityAmounts.getLiquidityForAmounts(sqrtSpot, sqrtLower, sqrtUpper, idle0, idle1)`; leftovers
stay in `benchmarkIdle`. Adding liquidity is only allowed when `deviationBps(spot, P) ≤ maxOracleDeviationBps`
(otherwise an attacker could push spot, let us add at a bad ratio, and swap back against us — `SECURITY.md T-07`).

**Inventory balancing swap (ADR-032, `SECURITY.md T-21`).** After a price move beyond the old range the benchmark holds
one token only, and a range containing `P` cannot be filled from one token. Before adding liquidity the re-centre
therefore swaps `benchmarkIdle` into the ratio the new range needs at `P`. With `sqrtLo`, `sqrtHi` the range's roots
and `p = P² / 2^192` (quote per token0):
```
need0 = (sqrtHi − sqrtP) × 2^96 / (sqrtP × sqrtHi)  per unit liquidity   (0 if sqrtP ≥ sqrtHi)
need1 = (sqrtP − sqrtLo) / 2^96                      per unit liquidity   (0 if sqrtP ≤ sqrtLo)
rho   = need0 × p / (need0 × p + need1)              value share of token0   (round DOWN)
W     = value(idle0, idle1, P)
t0    = rho × W / p            t1 = W − t0 × p                            (targets; t0 round DOWN)
idle0 > t0 :  sell token0, amountIn = idle0 − t0
else       :  sell token1, amountIn = idle1 − t1                          (round DOWN)
```
Direction and size depend only on `P`, the range and the balances. The reference-pool swap's price limit keeps
`amountOut ≥ oracleMinOut = ⌈oracleQuote(amountIn) × (BPS − maxSwapSlippageBps) / BPS⌉` (§7) by construction, using
`sqrt(1 − x) ≈ 1 − x/2` with `x = 1 − (BPS − maxSwapSlippageBps) / BPS × 1 / (1 − refFee)`, which is never less
restrictive than the exact root. The swap fills only as far as the limit allows; the rest stays idle and the add of
liquidity uses what the balances then allow. Fee and impact lower the benchmark's value between `B1` and the next `B0`
(a gap cost, §9.2 and ADR-007) and are borne by depositors through the residual. `BenchmarkSwapped` records the amounts.

**Clamped benchmark at extreme prices.** When `centre ± benchmarkHalfWidthTicks` crosses a usable-tick bound the
range is clamped, so near `MIN_TICK`/`MAX_TICK` it is *narrower* than `benchmarkHalfWidthTicks` (at the very edge
it is one-sided). Grading stays valid because the grade never assumes a nominal width: it compares
`V1 / V0` against `B1 / B0`, the realised value ratio of the benchmark position that actually exists in the pool.
The clamped range is still (a) derived only from the oracle price and an immutable width, never chosen by the
curator, (b) a real, untouched position earning real fees from the same swaps, and (c) fixed for the whole
period. The only effect is a benchmark that is more concentrated (higher fee and impermanent-loss exposure) than
nominal, which makes the comparison harsher or kinder to the curator by the same measure it applies to any
passive position of that range. Such prices are outside the product's operating envelope (ADR-025).

### 3.4 Frozen quantities
```solidity
struct FrozenPosition { int24 lower; int24 upper; uint128 liquidity; uint128 fees0; uint128 fees1; }
struct FrozenQuantities {
    FrozenPosition vault; FrozenPosition bench;
    uint128 strategyIdle0; uint128 strategyIdle1;
    uint128 benchIdle0;    uint128 benchIdle1;
    uint160 frozenPrice;                           // 0 if oracle unavailable at freeze
    uint64  frozenAt;
    uint64  periodIndex;                           // validity: equals the current period index when frozen
}
```
Amounts are `uint128` (v4 deltas cannot exceed it); all arithmetic upcasts to `uint256`. Storage is never zeroed
(ADR-023): 8 slots, ticks packed with liquidity.
`V1 = value(principal(vault) + fees(vault) + strategyIdle, P)`, `B1` likewise for the benchmark.

---

## 4. Grading — `Grading.sol`

```
impliedV1 = mulDiv(V0, B1, B0)                       (round UP → conservative against the curator)
grade     = int256(V1) − int256(impliedV1)
```
- If `B0 == 0` (benchmark empty, only possible before first deposit): `grade = 0`.
- Interpretation: `impliedV1` is what the vault's starting capital would be worth had it earned the
  benchmark's return. `grade` is the curator's value-add in quote units.

### 4.1 Performance fee
```
if grade > 0 && curatorLiable:  fee = mulDiv(uint256(grade), performanceFeeBps, BPS)   (round DOWN)
else:                           fee = 0
```

`curatorLiable` is captured **at period open** (= `curatorActive` at that moment) and stored with the
period. Retiring or letting the bond lapse mid-period does **not** remove liability for the current
period, and does not grant a fee either if the curator was inactive at open.

---

## 5. Skill-loss cover — `Grading.sol`

```
if grade < 0 && curatorLiable:
    loss           = uint256(−grade)
    coverEscrow    = min(E_prev, loss)
    coverBond      = min(bond1, loss − coverEscrow)          (bond is token1 → 1 quote unit per token unit)
    uncovered      = loss − coverEscrow − coverBond          (borne by depositors through the waterfall)
else:
    coverEscrow = coverBond = 0
```
Effects:
- `E_prev` claim reduces by `coverEscrow` (value stays in the pool → depositors).
- `bond1 −= coverBond`; `strategyIdle1 += coverBond` (real tokens enter the managed pool).
- `bondCoverCapBps` (optional, default `BPS` = uncapped) can cap the per-period bond draw at a share of the
  bond, to avoid one period draining it; disabled by default.

---

## 6. Escrow, vesting, and the waterfall — `Waterfall.sol`

### 6.1 Escrow lifecycle
```
E_vest = E_prev − coverEscrow          (vests this settlement, paid out in kind via §8.3)
E_new  = fee                           (accrued this settlement, clawable next settlement)
```

### 6.2 Depositor pool and allocation
```
A1  = V1 + B1
D1  = A1 + coverBond − E_new − E_vest            (value belonging to StableLP + ActiveLP)
G   = int256(D1) − int256(S0 + J0)               (depositor PnL for the period)
```

**Gain (`G ≥ 0`):**
```
coupon = mulDiv(S0, seniorTargetBps × elapsed, BPS × YEAR)        (round DOWN)
toS    = min(uint256(G), coupon)
S1     = S0 + toS
J1     = D1 − S1                                                  (ActiveLP is the residual claimant)
```
`seniorTargetBps` is an **annualised** rate; `elapsed = settlementTimestamp − periodStart` (so multi-period
gaps accrue proportionally). The coupon is paid **only from gains** — ActiveLP principal never funds it.

**Loss (`G < 0`):**
```
loss = uint256(−G)
toJ  = min(loss, J0)
S1   = S0 − (loss − toJ)
J1   = D1 − S1                                                    (= J0 − toJ, exactly, by construction)
```

**Exactness:** computing `J1 = D1 − S1` (never independently) makes `S1 + J1 == D1` hold with zero dust.
All rounding error therefore lands on ActiveLP (residual claimant), consistent with rule 8 in `CLAUDE.md`.

### 6.3 Edge cases
- `S0 + J0 == 0` (no depositors yet): `S1 = 0`, `J1 = D1` (dust from the seed position belongs to the
  protocol seed holder; see `DEPLOYMENT.md §5` — the deployer seeds ActiveLP).
- `D1 < S0` with `J0 == 0`: StableLP absorbs; cannot happen while `minJuniorBps > 0` except via withdrawals
  of ActiveLP, which is why StableLP *deposits* close when the ratio is breached.

---

## 7. Rebalance bounds — `RangeLib.sol`, `PriceMath.sol`

```
swapValue    = value(swapAmountIn as token0 or token1, P)                      (round UP)
require swapValue × BPS ≤ maxSwapBps × V                                        (V at P, live)
oracleQuote  = zeroForOne ? value(amountIn, 0) : amountIn × 2^192 / sqrtP²      (round DOWN)
oracleMinOut = mulDivRoundingUp(oracleQuote, BPS − maxSwapSlippageBps, BPS)
require amountOut ≥ max(minAmountOut, oracleMinOut)
```
Width: `newUpper − newLower ∈ [policy.minWidthTicks, policy.maxWidthTicks]`, both multiples of `tickSpacing`.

---

## 8. Epochs — `EpochMath.sol`

### 8.1 Share price (virtual offset, ADR-022)
```
SHARE_DECIMALS_OFFSET = max(6, 18 - token1Decimals)   (immutable in the vault, ADR-026)
virtualShares         = 10^SHARE_DECIMALS_OFFSET      (passed to every EpochMath call)
valueFor(shares, claim, supply)  = mulDiv(shares, claim + 1, supply + virtualShares)    (round DOWN)
sharesFor(value,  claim, supply) = mulDiv(value,  supply + virtualShares, claim + 1)    (round DOWN)
pps(claim, supply)               = mulDiv(claim + 1, PPS_SCALE, supply + virtualShares) (round DOWN, display only)
```
`claim` and `supply` are the tranche's post-waterfall, post-outflow values. `pps` is quote units per share-wei,
scaled by `PPS_SCALE`; it can floor to 0 for a huge wiped supply, so mint and payout use `valueFor`/`sharesFor`
and the per-epoch record stores `claim` and `supply`, not `pps`. A wiped tranche (`claim == 0`, `supply > 0`)
still prices and accepts deposits.
computed **after** the waterfall and **after** outflows (so withdrawers and depositors of the same epoch
see the same post-PnL price; outflows at that price leave `pps` unchanged up to rounding).

### 8.2 Deposits (inflows)
```
depValue_t       = value(pending0_t, pending1_t, P)                           (round DOWN)
-- min junior ratio, ActiveLP fills first --
J'               = J + depValue_J
maxS'            = J' × (BPS − minJuniorBps) / minJuniorBps                    (round DOWN)
fillS            = min(depValue_S, maxS' − S)  (0 if negative)
fillRatio_S      = mulDiv(fillS, 1e18, depValue_S)                             (round DOWN)
sharesMinted_t   = sharesFor(filledValue_t, claim_t, supply_t)                 (round DOWN, §8.1)
```
`fillRatio_t` is `1e18` for ActiveLP and for StableLP when `depValue_S == 0`. Refunds exist only for StableLP
partial fills.
Per user at claim time:
```
userValue  = value(userDep0, userDep1, P_epoch)                 (round DOWN)
userShares = sharesFor(mulDiv(userValue, fillRatio_t, 1e18), claim_epoch, supply_epoch)   (round DOWN)
refund_i   = mulDiv(userDep_i, 1e18 − fillRatio_t, 1e18)         (round DOWN, per token, in kind)
```
Stored per epoch and tranche: `P_epoch`, `claim_epoch`, `supply_epoch`, `fillRatio_t`, `totalShares_t` minted, so claims
are O(1). The sum of user shares ≤ `sharesMinted_t`; the difference (rounding dust) stays unminted.

### 8.3 Withdrawals and vested escrow (outflows)
```
wValue_t = valueFor(redeemShares_t, claim_t, supply_t)                         (round DOWN, §8.1)
O        = wValue_S + wValue_J + E_vest
f        = mulDiv(O, 1e18, A1')       where A1' = A1 + coverBond                (round DOWN)
removeL_vault = mulDiv(L_vault, f, 1e18)  ; removeL_bench = mulDiv(L_bench, f, 1e18)   (round DOWN)
idle outflow  = idle_i × f / 1e18 for each idle bucket                           (round DOWN)
```
Tokens obtained (principal + the f-share of fees already collected) are split between
`withdrawalPayout` and `curatorPayable` in proportion `(wValue_S + wValue_J) : E_vest` (round down for the
withdrawers' and curator's buckets; remainder stays in `strategyIdle`).
Per user: `out_i = epochOut_i × userShares / redeemShares_total` (round DOWN).
Ledger: `S −= wValue_S`, `J −= wValue_J` (then `J` is re-derived as residual against live `A`, §9.2).

### 8.4 Why in-kind payouts
Paying withdrawals in the vault's current composition requires no swap, cannot be sandwiched, and is
exactly fair at the settlement price. A UI can offer an optional post-claim swap.

---

## 9. Rounding policy and reconciliation

### 9.1 Rules
| Computation | Direction | Reason |
|---|---|---|
| Value of assets (`V`, `B`, `A`) | down | never overstate what exists |
| `impliedV1` | up | grade errs against the curator |
| Performance fee | down | curator never overpaid |
| Coupon | down | StableLP never overpaid |
| Shares minted | down | depositors never over-minted |
| Withdrawal value / payouts | down | withdrawers never overpaid |
| Liquidity removed for outflows | down | leftover stays in the pool |
| Required amounts / bounds (deviation, minOut) | up | checks are conservative |

### 9.2 Reconciliation
After every settlement:
```
A_live = value(vault position + strategyIdle + bench position + benchIdle, P)
J      = A_live − S − E_new        (ActiveLP absorbs all rounding; MUST NOT underflow — if it would,
                                    S is reduced by the shortfall and an event `RoundingShortfall` emitted)
```
Invariant tests assert `|J_ledger_before_reconcile − J_after| ≤ ε` where `ε` = a small multiple of the
number of rounding operations (documented in the test).

---

## 10. Range tracking (hook) — `RangeLib.sol`

```solidity
struct RangeTracking {
    bool    inRange;
    uint64  lastUpdate;
    uint64  outOfRangeSince;        // 0 when in range
    uint64  cumulativeInRangeSeconds;   // never reset; the vault snapshots it at each period open (ADR-017)
}
```
On every `afterSwap` and on `setActiveRange`:
```
now = block.timestamp
if inRange: cumulativeInRangeSeconds += now − lastUpdate
newInRange = activeLower ≤ tick < activeUpper
if inRange && !newInRange: outOfRangeSince = now
if !inRange && newInRange: outOfRangeSince = 0
inRange = newInRange; lastUpdate = now
```
A first update that finds the tick already out of range also sets `outOfRangeSince = now`; otherwise the zeroed
initial state would read "out of range since the epoch" and a keeper would be eligible at once (ADR-025).
Keeper eligibility: `!inRange && now − outOfRangeSince ≥ keeperDelaySeconds`.
Note: tick changes only through swaps (and `initialize`), so updating in `afterSwap` is complete.

---

## 11. Worked examples (MUST be unit tests)

Parameters for all examples: `performanceFeeBps = 2000` (20%), `seniorTargetBps` chosen so the period
coupon is 0.05% of `S0`, `minJuniorBps = 2000`, bond = 30, no flows unless stated. Values in quote units.

### Example 1 — curator loses to the benchmark, market up
```
S0 = 800, J0 = 200, E_prev = 0          A0 = 1000
V0 = 999, B0 = 1
B1 = 1.01        (benchmark +1%)
V1 = 1005        (vault +0.6%)
impliedV1 = 999 × 1.01 = 1008.99
grade     = 1005 − 1008.99 = −3.99   → skill loss
coverEscrow = 0, coverBond = 3.99     → bond 30 → 26.01; strategyIdle1 += 3.99
E_new = 0, E_vest = 0
A1 = 1006.01;  D1 = 1006.01 + 3.99 = 1010.00
G  = 1010.00 − 1000 = +10.00
coupon = 800 × 0.0005 = 0.40 → S1 = 800.40
J1 = 1010.00 − 800.40 = 209.60
Check: S1 + J1 + E = 1010.00 = A1 + coverBond ✔
```

### Example 2 — curator beats the benchmark, market down
```
S0 = 800, J0 = 200, E_prev = 0
V0 = 999, B0 = 1, B1 = 0.95 (−5%), V1 = 960
impliedV1 = 949.05;  grade = +10.95
fee = 10.95 × 20% = 2.19 → E_new = 2.19
A1 = 960.95; D1 = 960.95 − 2.19 = 958.76
G  = 958.76 − 1000 = −41.24 → ActiveLP absorbs
S1 = 800;  J1 = 158.76
Check: 800 + 158.76 + 2.19 = 960.95 ✔
```
Story: the curator added value (+10.95 vs doing nothing) and is paid 2.19 *in escrow*; the market still
fell, and ActiveLP took that loss; StableLP untouched.

### Example 3 — clawback next period
```
Continue from Example 2: E_prev = 2.19, S0 = 800, J0 = 158.76
Next period grade = −5.00
coverEscrow = 2.19; coverBond = 2.81; E_vest = 0; E_new = 0
```
The curator's unvested fee pays first; bond pays the rest.

### Example 4 — crash deeper than ActiveLP
```
S0 = 800, J0 = 200, grade = 0, G = −250
toJ = 200 → J1 = 0;  S1 = 800 − 50 = 750
StableLP deposits now closed (J/(S+J) = 0 < 20%) until ActiveLP is recapitalised. ActiveLP deposits are
accepted: with claim = 0 the virtual offset still prices shares (§8.1, ADR-022).
```

### Example 5 — min junior ratio on deposits
```
After waterfall: S = 800, J = 200. Pending: ActiveLP +50, StableLP +400. minJuniorBps = 2000.
J' = 250 → maxS' = 250 × 8000 / 2000 = 1000 → fillS = min(400, 1000 − 800) = 200
fillRatio_S = 0.5 → 200 refunded in kind, pro-rata to StableLP depositors of the epoch.
```

### Example 6 — the replay case as a grade
```
Per $100 over one week (docs/REPLAY.md):
  re-centre-on-every-exit vault: depositor −3.19 after a 15% fee on gross fees (13.08 × 15% = 1.96)
  untouched position:            +3.05
Under Holdfast (V0 = 100, B scaled): grade ≈ (100 − 3.19 + 1.96) − 103.05 = −4.28 → no fee, bond pays.
```
(The test asserts the sign and the fee = 0 outcome using the replay's per-$100 figures; exact bond
amounts depend on bond size.)

---

## 12. Mapping table

| Section | Library function |
|---|---|
| §2.1 | `PriceMath.valueInQuote(a0, a1, sqrtP)` |
| §2.3 | `PriceMath.deviationBps(sqrtSpot, sqrtOracle)` |
| §3.1–3.2 | `PositionValuation.amountsAt`, `PositionValuation.uncollectedFee`, `PositionValuation.freezePosition`, `PositionValuation.valueOf` |
| §3.3 | `RangeLib.centredRange(sqrtP, tickSpacing, halfWidth)`, `RangeLib.alignDown` |
| §4 | `Grading.grade(V0, V1, B0, B1)`, `Grading.impliedValueEnd`, `Grading.performanceFee` |
| §5 | `Grading.skillCover(grade, E_prev, bond, liable, capBps)` |
| §6 | `Waterfall.allocate(D1, S0, J0, couponBps, elapsed)`, `Waterfall.coupon` |
| §7 | `RangeLib.validateRange`, `PriceMath.oracleMinOut`, `PriceMath.swapValue` |
| §8 | `EpochMath.pps`, `EpochMath.sharesFor`, `EpochMath.valueFor`, `EpochMath.fillStable`, `EpochMath.userFilledValue`, `EpochMath.refundAmount`, `EpochMath.outflowFraction`, `EpochMath.portion`, `EpochMath.proRata` |
| §9.2 | `Waterfall.reconcile(aLive, s, eNew)` |
| §10 | `RangeLib.track(state, tick, now, lower, upper)`, `RangeLib.accrued(state, now)` |
