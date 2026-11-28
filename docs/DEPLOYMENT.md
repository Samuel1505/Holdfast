# DEPLOYMENT.md — Local, testnet, verification

> Status: Procedure for the reduced demo build. Addresses are NEVER typed from memory: a human fills
> `poolManager` from the official Uniswap v4 deployments page. The current deploy script always deploys
> mock tokens and a mock oracle; it is not a production deployment.

---

## 1. Environments

| Env | Chain ID | Purpose |
|---|---|---|
| anvil | 31337 | development, demo recording with time warps |
| Unichain Sepolia | 1301 | hackathon deployment proof (chain id from the official Unichain docs; ADR-024) |
| Unichain mainnet fork | — | fork tests only |

## 2. Environment variables (`.env.example`)

```
PRIVATE_KEY=                 # deployer (testnet only; never a real key in repo)
CURATOR_PRIVATE_KEY=         # demo curator
KEEPER_PRIVATE_KEY=          # demo keeper
HOLDFAST_CHAIN=unichain-sepolia
UNICHAIN_SEPOLIA_RPC_URL=
UNICHAIN_RPC_URL=
ETHERSCAN_API_KEY=           # not required by the current Sourcify verification flow
```

## 3. Config file — `script/config/<chain>.json`

The currently consumed fields are `chainId`, `poolManager`, `params.periodLength`,
`params.performanceFeeBps`, `params.seniorTargetBps`, `params.minJuniorBps`,
`params.benchmarkBps`, `params.minBondBps`, `params.rebalanceCooldown`, `seed.amount0`,
`seed.amount1`, `bond`, and `referenceLiquidity`. `poolManager` must be a human-verified, nonzero
address. Other fields retained in the sample JSON are not read by `Deploy.s.sol`; do not infer support
for custom tokens, a Chainlink oracle, roles, pool parameters, or a configurable reference pool from
their presence.

## 4. Deployment sequence (`script/Deploy.s.sol`)

1. Load config, check `chainId`, require a nonzero `poolManager`, and require deployed code at that address.
2. Deploy two mock 18-decimal tokens, sort them by address, and deploy `MockPriceOracle` at price 1.0.
3. Mine and deploy the hook by calling the deterministic CREATE2 factory directly, then bind it to
   the later vault. This keeps Foundry's simulation and broadcast deployment addresses identical.
4. Deploy `HoldfastSettlement`. Deploy `HoldfastFlows` first, using the predicted vault address; it creates
   both tranche tokens and is their sole minter (ADR-035).
5. Deploy the vault with the flows book, fixed 0x0-hook reference-pool key (fee 500, spacing 10), and
   compiled demo defaults. Its constructor deploys the non-custodial `HoldfastCurator` book. Deploy the
   lens and bind the hook.
6. Deploy v4 test routers, initialize and fund the no-hook reference pool at price 1.0, then initialize the
   curated pool at price 1.0. These are demo dependencies, not production router recommendations.
7. The curator key posts the bond through `vault.curatorBook().postBond`; the deployer then seeds the vault,
   which creates both positions and opens period 0.
8. The script prints and writes the addresses and pool IDs to `deployments/<chain>.json`.

The reference-pool key is fixed at vault construction and cannot be changed. If that pool is unusable, a
new vault is required. `Deploy.s.sol` currently deploys its own mock token pair and mock oracle even when
run against a live PoolManager, so the resulting Sepolia deployment is demo-only (Q-1).

## 5. Seeding rules

- Seed MUST be ActiveLP (residual claimant) and at least `100 × minRequestQuote` in value, to raise the cost
  of share-price manipulation (T-09) and satisfy the benchmark-liquidity guard.
- Seed shares are held by the deployer; they are ordinary ActiveLP shares.
- User deposit and withdrawal requests have no minimum-size or TVL cap in this build.

## 6. Verification

- `make deploy-sepolia` broadcasts the deployment and then runs `make verify-sepolia`.
- `make verify-sepolia` runs the read-only protocol checks and submits all deployment contracts to
  Sourcify. The deploy script uses `--resume` for verification, so it does not broadcast a second
  deployment.
- Post-deploy checks: run
  `HOLDFAST_CHAIN=unichain-sepolia forge script script/Verify.s.sol:Verify --rpc-url $UNICHAIN_SEPOLIA_RPC_URL`
  without `--broadcast`. It checks hook flags/binding, pool initialization and positions, external add and
  donate rejection, and the I-01/I-02 accounting identities. The probe routers are ephemeral to that
  read-only script simulation.
- All 13 deployed contracts have Sourcify full matches on chain 1301. The Unichain Sepolia Blockscout
  verification API returned HTTP 429 during this deployment; its `is_verified` flag remains false.

## 7. Deployed addresses

| Contract / pool | Unichain Sepolia address / ID | Deployment or initialization tx |
|---|---|---|
| PoolManager (official) | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://unichain-sepolia.blockscout.com/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) | Existing protocol contract |
| HoldfastHook | [`0x1a1066fa2b591bc3B1FAa25731505738c2c628E0`](https://unichain-sepolia.blockscout.com/address/0x1a1066fa2b591bc3B1FAa25731505738c2c628E0) | [0x0e9359fd21c165ad39d6fa42d83ba4e5a9be88aff2b2b308565ea006d091b072](https://unichain-sepolia.blockscout.com/tx/0x0e9359fd21c165ad39d6fa42d83ba4e5a9be88aff2b2b308565ea006d091b072) |
| HoldfastSettlement | [`0x10DFa1F36FEDB68DC59aF38E26bbD5B92C937A0F`](https://unichain-sepolia.blockscout.com/address/0x10DFa1F36FEDB68DC59aF38E26bbD5B92C937A0F) | [0xf4b6e130b4693e69e5dc5a96df688b5e34df497a9985d7ba037787f08fafd90b](https://unichain-sepolia.blockscout.com/tx/0xf4b6e130b4693e69e5dc5a96df688b5e34df497a9985d7ba037787f08fafd90b) |
| HoldfastFlows | [`0x3562F06CE90f15b3BcbE66CE27e6DC646e594f5d`](https://unichain-sepolia.blockscout.com/address/0x3562F06CE90f15b3BcbE66CE27e6DC646e594f5d) | [0x1018188946aa31581868049a218bf34045cfbac2c0baf26743c64749df15b58f](https://unichain-sepolia.blockscout.com/tx/0x1018188946aa31581868049a218bf34045cfbac2c0baf26743c64749df15b58f) |
| HoldfastVault | [`0x74ee86D64fFA8f236C0F326a286De651F9f18919`](https://unichain-sepolia.blockscout.com/address/0x74ee86D64fFA8f236C0F326a286De651F9f18919) | [0x66d7a35f8711e5312b26c7c0dd3cd0bf391045676051932d428673cb3aee1405](https://unichain-sepolia.blockscout.com/tx/0x66d7a35f8711e5312b26c7c0dd3cd0bf391045676051932d428673cb3aee1405) |
| hfSTABLE | [`0x842469e2C1A781dAa5f5c90fE10CE1633302a86f`](https://unichain-sepolia.blockscout.com/address/0x842469e2C1A781dAa5f5c90fE10CE1633302a86f) | Created in HoldfastFlows tx above |
| hfACTIVE | [`0x24B36D285c304fA795eA7502C42b45e80E4FEe43`](https://unichain-sepolia.blockscout.com/address/0x24B36D285c304fA795eA7502C42b45e80E4FEe43) | Created in HoldfastFlows tx above |
| Oracle (mock) | [`0xB4a2dE45b0C9b2B61d7dA5BaC887EC4612e1697e`](https://unichain-sepolia.blockscout.com/address/0xB4a2dE45b0C9b2B61d7dA5BaC887EC4612e1697e) | [0xe0b30995559e0d75e794ef18504e89e0ad2cdfc1c394276d5661f60397fd164a](https://unichain-sepolia.blockscout.com/tx/0xe0b30995559e0d75e794ef18504e89e0ad2cdfc1c394276d5661f60397fd164a) |
| Reference pool id | `0x6525b01236dd2a63322e47fd081d0856c1bc473d49010305e2d8b017442ebaad` | [0xd79a36eddba0844e93281a24a8b431fd1a25848060bea3fd45ed149af7c75dca](https://unichain-sepolia.blockscout.com/tx/0xd79a36eddba0844e93281a24a8b431fd1a25848060bea3fd45ed149af7c75dca) |
| Curated pool id | `0x46aa655379b1b08b6a66cda7ea157088bcfe3035fc20dad72bf3474031189af8` | [0xd139a5e34fa51193e397d80439a5d08535c7a930180af9f748d8dfb6742d166e](https://unichain-sepolia.blockscout.com/tx/0xd139a5e34fa51193e397d80439a5d08535c7a930180af9f748d8dfb6742d166e) |

## 8. Keeper

`script/Keeper.s.sol` can submit `settlePeriod()` once `periodEnd` has passed. Any account may settle;
retry if the spot-deviation guard reverts. Keeper rebalance and `keeperEligible` automation are not
implemented in this build (ADR-035).
