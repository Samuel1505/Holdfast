# REPLAY.md — Evidence: how the numbers are produced

> Status: **Illustrative, unverified claim only.** The source dataset, exact pool/window identifiers, and
> replay implementation are not present. `make replay` is a stub. None of the numbers below is currently
> reproducible from this repository; do not present them as independently verified evidence.

---

## 1. Claim being supported

The project-provided account of a one-week Unichain ETH/USDC replay reports:

| Strategy (per $100 deposited) | Fees earned | Manager fee (15% of gross fees) | Depositor result |
|---|---|---|---|
| ±1% position, re-centred on every range exit | $13.08 | $1.96 | **−$3.19** |
| Same ±1% position, never touched | — | — | **+$3.05** |
| ±1% position, re-centred daily ("patient rule") | — | — | beats untouched (sign only) |

It also reports that a **2% bond plus the unpaid fee returned 85% of the depositor's shortfall and fee**.
This additional result is likewise unverified and is retained only as an illustrative claim.

## 2. Missing inputs

| Input | Value |
|---|---|
| Chain / pool | Unichain mainnet, ETH/USDC v4 pool — pool ID not supplied |
| Window | Seven days — start and end blocks not supplied |
| Data source | Not supplied |
| Starting price / tick | Not supplied |
| Pool fee tier | Not supplied |
| Position size assumption | $100, price-taker (does not move the pool; fees pro-rata to in-range share at each swap) |

## 3. Intended method (not implemented)

1. **Fetch** all `Swap` events for the pool in the window → `analysis/data/raw_swaps.parquet`.
2. **Normalise** into a time-ordered sequence of (timestamp, sqrtPriceX96 after, tick after, liquidity, amountIn, fee).
3. **Simulate positions** as a small LP with liquidity `L`:
   - fee accrual per swap = `fee × amountIn × L / (L_active + L)` when the swap's tick path is inside the range
     (approximate cross-tick swaps by splitting at tick boundaries using pool liquidity);
   - principal value at any time from `getAmountsForLiquidity` at the pool price.
4. **Strategies:**
   - `untouched`: ±1% at t0, never moved.
   - `recentre_on_exit`: when the tick leaves the range, remove and re-add ±1% around the current price,
     swapping to the required ratio at pool price with the pool fee charged.
   - `recentre_daily`: re-centre at fixed 24h boundaries regardless of exits.
5. **Results:** depositor value at the end, fees earned, manager fee = 15% of gross fees, net result.
6. **Holdfast counterfactual:** grade = vault − benchmark-implied; fee only on positive grade; bond = 2% of
   capital covers shortfall → compute fraction of (shortfall + fee) returned.
7. Export `analysis/data/replay_swaps.json` (compact swap list) for `test/fork/SwapReplay.t.sol`.

## 4. Reproduction status

`make replay` currently prints that replay is not implemented. No `analysis/` runner, pinned input
dataset, manifest hash, or `SwapReplay.t.sol` is present. Reproduction must not be claimed until those
inputs and implementation are added and the result matches the table.

## 5. Caveats to state honestly

- The reported figures are currently unverified; even if reproduced, one week and one pool would be
  illustrative, not a general proof that active management loses.
- Price-taker assumption; gas excluded (including gas would make `recentre_on_exit` worse).
- The "patient rule" result shows skilled/patient curators can still earn under Holdfast.
