# Holdfast

**A curated liquidity management protocol for Uniswap v4.**
Curators are paid only for beating the position they were handed.

> Built for the Uniswap hackathon track **Curated Liquidity — Active Management & Curation**.
> Status: reduced demo build, deployed on Unichain Sepolia with mock tokens/oracle — see [`docs/ROADMAP.md`](docs/ROADMAP.md).

---

## Why

Managed liquidity vaults charge 10–20% of gross fees whether or not the manager helped. An **illustrative,
project-provided replay** reports that over one week of Unichain ETH/USDC swaps, a ±1% position re-centred on
every range exit earned **$13.08 in fees per $100** but left the depositor at **−$3.19** after a 15% manager
fee; left untouched, it ended at **+$3.05**. These figures are not independently verified or currently
reproducible from this repository: the source data, pool ID and analysis implementation are absent
([caveats](docs/REPLAY.md)).

## What

- The Holdfast hook turns a v4 pool into a **curated pool**: only the Holdfast vault can provide liquidity.
- Next to the vault's position, a **dust-sized benchmark position** lives in the same pool, re-centred by rule
  each period. The pool itself records what doing nothing would have earned.
- Each period the curator is **graded**: `grade = V1 − V0 × B1/B0`.
  - Positive → performance fee on the excess, escrowed one period (claw-backable).
  - Negative → repaid from escrow, then the curator's **bond**.
- Depositors choose a tranche:
  - **Senior Tranche — StableLP:** coupon first (from gains only), losses last.
  - **Junior Tranche — ActiveLP:** losses first, all upside above the coupon.

| Loss | Paid by |
|---|---|
| Curator lost to the benchmark | curator escrow → bond |
| Market fell | ActiveLP → StableLP |

## How it uses Uniswap v4

| Primitive | Use |
|---|---|
| `beforeAddLiquidity` | rejects every sender except the vault → curated pool |
| `beforeDonate` | always reverts → benchmark can't be gifted fees |
| position `salt` | vault and benchmark positions, same owner, same pool, same fee growth |
| `beforeSwap` | first swap after the period boundary freezes the period's quantities before its own fees land |
| `afterSwap` | O(1) time-in-range tracking |
| flash accounting | rebalance = remove → reference-pool swap → add → settle net, in one unlock |
| ERC-6909 | idle balances, queues, escrow, bond all held as claims inside the PoolManager |
| `BeforeSwapDelta` | **not used, deliberately** — Holdfast never alters swap pricing or skims traders |

## Repository

- Specs: [`docs/`](docs/) — start with [`CLAUDE.md`](CLAUDE.md) for the map.
- Contracts: `src/` · Tests: `test/` · Scripts: `script/` · Evidence: `analysis/` · Dashboard: `app/`

## Quickstart

```bash
make install
make build
make test
make anvil-demo     # in-process script: curator wins, curator loses (bond pays), market drop
```

The same scenarios run against a live deployment with `script/demo-live.sh` (needs `UNICHAIN_SEPOLIA_RPC_URL`, `PRIVATE_KEY`,
`CURATOR_PRIVATE_KEY` and `deployments/<chain>.json`; each phase waits for a real period boundary).

`make anvil-demo` uses a local PoolManager created inside the Forge script simulation and time warps; it
does not launch Anvil or broadcast transactions.

## Security

Threat model, invariants, and the test proving each mitigation: [`docs/SECURITY.md`](docs/SECURITY.md).

## Deployments

**Demo deployment — Unichain Sepolia (chain ID 1301), mock tokens and mock oracle, not production.**

| Contract | Address |
|---|---|
| HoldfastVault | [`0x74ee86D64fFA8f236C0F326a286De651F9f18919`](https://unichain-sepolia.blockscout.com/address/0x74ee86D64fFA8f236C0F326a286De651F9f18919) |
| HoldfastHook | [`0x1a1066fa2b591bc3B1FAa25731505738c2c628E0`](https://unichain-sepolia.blockscout.com/address/0x1a1066fa2b591bc3B1FAa25731505738c2c628E0) |
| HoldfastSettlement | [`0x10DFa1F36FEDB68DC59aF38E26bbD5B92C937A0F`](https://unichain-sepolia.blockscout.com/address/0x10DFa1F36FEDB68DC59aF38E26bbD5B92C937A0F) |
| HoldfastFlows | [`0x3562F06CE90f15b3BcbE66CE27e6DC646e594f5d`](https://unichain-sepolia.blockscout.com/address/0x3562F06CE90f15b3BcbE66CE27e6DC646e594f5d) |
| HoldfastCurator (book) | [`0xb128B0C50Fb92A10c7746F366aC604b95e320b6d`](https://unichain-sepolia.blockscout.com/address/0xb128B0C50Fb92A10c7746F366aC604b95e320b6d) |
| HoldfastLens | [`0x38f7e312dc426c15fd5D0ad2840810DB25a9be36`](https://unichain-sepolia.blockscout.com/address/0x38f7e312dc426c15fd5D0ad2840810DB25a9be36) |
| Uniswap v4 PoolManager | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://unichain-sepolia.blockscout.com/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Curated pool ID | `0x46aa655379b1b08b6a66cda7ea157088bcfe3035fc20dad72bf3474031189af8` |

All 13 deployed contracts have Sourcify full matches (readable source against the deployed bytecode). Blockscout's own
verification submission was rate-limited and is unconfirmed. Full address list and deployment transactions:
[`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) §7.

**The three scenarios, executed on-chain** over real 600-second periods ([`docs/DEMO.md`](docs/DEMO.md) §5). Each settlement
asserted `S + J + E == A` and the scenario's outcome:

| Settlement | Tx | Result |
|---|---|---|
| Setup (period 0) | [`0xe50c4250…`](https://unichain-sepolia.blockscout.com/tx/0xe50c4250ef213ae19efdc0c3244175cb797219ec0f906ce5c6f0913fb5a81cc6) | StableLP 200 and ActiveLP 400 live |
| A — curator beats benchmark (period 1) | [`0x047d314a…`](https://unichain-sepolia.blockscout.com/tx/0x047d314aedc489215e4ed516565090bf19f1eedb3ac92668a4de263e6062594b) | positive grade; fee escrowed |
| B — curator chases price (period 2) | [`0x7701d55e…`](https://unichain-sepolia.blockscout.com/tx/0x7701d55e71b1ff79d25f50db3c205376d57dfd8a22e5f4c8107214460209013d) | negative grade; escrow clawed back, bond pays the rest (100 → 65.77) |
| C — market drop (period 3) | [`0x2ad41a67…`](https://unichain-sepolia.blockscout.com/tx/0x2ad41a6749163cf87fb26f5db8a58c8ae734d443c11d850af409b4e7af4cdc99) | ActiveLP absorbs; StableLP withdrawal paid in kind, value intact |

Read this as a **demo deployment**: one owner key plays the depositor, trader and oracle roles (the curator key is separate), the
price is moved by the demo's own swaps and a mock oracle, and the external-liquidity rejection was not exercised on Sepolia
(it is covered by test T-01).

## Known limitations

- The deployment and demo scripts use mock tokens and a mock oracle. They are demonstration-only, even
  when connected to the Sepolia PoolManager; no production oracle/token configuration is implemented.
- The reference pool is fixed at vault construction. If it is unusable, the remedy is a new vault.
- Keeper rebalance, pause, timelocked parameter/oracle updates, unaccounted-claim sweep, and
  oracle-free degraded settlement are not implemented. Oracle failure can delay settlement and queued
  withdrawals. Requests are accepted only while the period is `Open`.
- User flows have no minimum request size or TVL cap. The vault runtime is 24,563 bytes, only 13 bytes
  below EIP-170.
- The replay figures are illustrative only; `make replay` is not implemented. The dashboard and
  `analysis/` implementation are also out of scope.
