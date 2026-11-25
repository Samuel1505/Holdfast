# GLOSSARY.md

| Term | Definition |
|---|---|
| **ActiveLP** | Junior tranche. Absorbs market losses first; receives all depositor gains above StableLP's coupon; residual claimant (`J = D − S`). Token `hfACTIVE`. |
| **A** | Total managed assets: `V + B`, in quote units at price `P`. |
| **B, B0, B1** | Benchmark value (position + uncollected fees + benchmark idle); at period start / end. |
| **Benchmark** | Dust-sized vault-owned position (`BENCHMARK_SALT`) in the curated pool, re-centred on the oracle price at an immutable half-width each settlement; never touched by the curator. |
| **benchmarkBps** | Target share of `A` held in the benchmark (via inflow/outflow splits). |
| **Bond** | Curator collateral in token1 (`bond1`), used to repay skill losses; withdrawal delayed. |
| **Boundary** | `periodEnd`. The first swap at/after it triggers the freeze. |
| **Closing** | State between freeze and settlement; curator rebalances blocked. |
| **Coupon** | StableLP's target return for the period: `S0 × seniorTargetBps × elapsed / year`, paid from gains only. |
| **Curated pool** | The Uniswap v4 pool whose only liquidity is the Holdfast vault's (enforced by `beforeAddLiquidity`). |
| **Curator** | Strategy manager who chooses the vault's range within bounds and posts a bond. |
| **curatorActive** | Bond ≥ `minBondBps × A` and not retired/removed; enables rebalances and fees. |
| **curatorLiable** | `curatorActive` captured at period open; decides fee and cover for that period. |
| **D, D1** | Depositor pool: value belonging to StableLP + ActiveLP after skill adjustments. |
| **Degraded settlement** | Oracle-free settlement after `maxOracleOutage`: no grading, no deposits, in-kind withdrawals. |
| **E, E_prev, E_new, E_vest** | Curator escrow claim; previous period's; newly accrued; vesting now. |
| **Epoch** | Batch of deposit/withdraw requests settled together at one price. Epoch index = period index. |
| **Fill ratio** | Fraction of an epoch's StableLP deposits accepted under the min-junior constraint. |
| **Freeze** | Recording period-end quantities (liquidity, ranges, idle, uncollected fees) without pricing. |
| **G** | Depositor PnL for the period: `D1 − (S0 + J0)`. |
| **Gap fees** | Fees accrued between freeze and settlement; belong to depositors, ungraded. |
| **Grade** | `V1 − V0 × B1 / B0`: the curator's value added versus doing nothing, in quote units. |
| **Idle** | Token balances held as 6909 claims, not deployed in a position (`strategyIdle`, `benchmarkIdle`). |
| **Implied V1** | `V0 × B1 / B0`: what the vault would be worth had it earned the benchmark's return. |
| **In kind** | Paid in the vault's current token composition rather than a single token. |
| **Keeper** | Anyone calling `settlePeriod` or `keeperRebalance`. |
| **Market loss** | Negative depositor PnL `G` after skill adjustments; borne by ActiveLP then StableLP. |
| **P** | Oracle price as `sqrtPriceX96` (token1 per token0, raw units). |
| **Passive mode** | Curator inactive; keeper runs default policy; no fees, no cover. |
| **Period** | Grading interval of length `periodLength`. |
| **PeriodRecord** | Immutable on-chain record of a settled period (the curator's track record). |
| **pps** | Price per share of a tranche token, quote units per 1e18 shares. |
| **Quote** | token1; the unit of all value accounting. |
| **Reference pool** | External deep pool of the same pair used for rebalance swaps. |
| **S, S0, S1** | StableLP claim; at period start / after waterfall. |
| **Salt** | v4 position discriminator; `VAULT_SALT = 1`, `BENCHMARK_SALT = 2`. |
| **Skill loss** | Negative grade; repaid from escrow then bond. |
| **Spot guard** | Requirement `|spot − oracle| ≤ maxOracleDeviationBps` before adding liquidity or rebalancing. |
| **StableLP** | Senior tranche. Paid its coupon first from gains; absorbs losses last. Token `hfSTABLE`. |
| **V, V0, V1** | Vault strategy value (vault position + uncollected fees + strategy idle); start / end. |
| **Waterfall** | Allocation of depositor PnL between StableLP and ActiveLP (`ACCOUNTING.md §6`). |
