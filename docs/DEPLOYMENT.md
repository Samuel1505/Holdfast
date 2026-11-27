# DEPLOYMENT.md — Local, testnet, verification

> Status: Procedure. Addresses are NEVER typed from memory: a human fills `script/config/<chain>.json` from
> official sources (Uniswap deployments docs, Chainlink data-feeds directory, block explorer).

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
UNICHAIN_SEPOLIA_RPC_URL=
UNICHAIN_RPC_URL=
ETHERSCAN_API_KEY=           # or the Unichain explorer's key, per verification method
```

## 3. Config file schema — `script/config/<chain>.json`

```json
{
  "poolManager": "0x… (official v4 PoolManager for this chain)",
  "create2Deployer": "0x4e59b44847b379578588920cA78FbF26c0B4956C",
  "token0": "0x…", "token1": "0x…",
  "deployMockTokens": true,
  "oracle": { "type": "mock | chainlink", "feed": "0x…", "sequencerFeed": "0x…", "invert": false },
  "referencePool": { "deploy": true, "fee": 500, "tickSpacing": 10, "hooks": "0x0000000000000000000000000000000000000000" },
  "pool": { "fee": 3000, "tickSpacing": 60, "initialSqrtPriceX96": "…" },
  "benchmarkHalfWidthTicks": 120,
  "params": { "periodLength": 3600, "performanceFeeBps": 2000, "seniorTargetBps": 500, "minJuniorBps": 2000,
              "benchmarkBps": 10, "minBondBps": 200, "bondUnlockPeriods": 2, "maxOracleAge": 3600,
              "maxOracleOutage": 86400, "maxOracleDeviationBps": 50, "maxSwapBps": 5000,
              "maxSwapSlippageBps": 30, "rebalanceCooldown": 900, "paramDelay": 0 },
  "roles": { "owner": "0x…", "guardian": "0x…", "curator": "0x…" },
  "seed": { "amount0": "…", "amount1": "…" },
  "bond": "…"
}
```

## 4. Deployment sequence (`script/Deploy.s.sol`)

1. Load config; assert `poolManager` has code.
2. (testnet) deploy mock tokens if `deployMockTokens`; sort into `token0 < token1`.
3. Deploy oracle (`MockPriceOracle` or `ChainlinkOracleAdapter`).
4. Mine hook salt (`MineHookSalt.s.sol` → `HookMiner.find(create2Deployer, FLAGS, creationCode, args)`);
   deploy `HoldfastHook{salt}` with `(poolManager, initializer = deployer)`; assert address flags.
5. Deploy `HoldfastSettlement()` (stateless, no arguments); its address goes into the vault's constructor as an
   immutable and is never changed (ADR-031a). After the vault, deploy `HoldfastLens(vault)`.
   Decide the reference pool's identity (hook, fee, tick spacing) first: it is a constructor argument of the vault
   (`VaultConfig.referencePool`, ADR-033); the pool itself is created and funded in step 7, after the vault.
   Deploy `HoldfastVault(poolManager, hook, settlement, token0, token1, fee, tickSpacing, benchmarkHalfWidthTicks, oracle, params,
   roles)`. Its constructor deploys both `TrancheToken`s (`hfSTABLE`, `hfACTIVE`) with the vault as immutable
   minter, so no address prediction or set-once minter exists.
6. `hook.bindVault(vault)`.
7. Reference pool: deploy/initialize a no-hook pool and add deep liquidity (testnet), or use the configured one.
8. `vault.initialize(initialSqrtPriceX96)` → initializes the curated pool (hook `beforeInitialize` checks).
9. Curator posts bond: `vault.postBond(bond)`, sized at least `minBondBps` of the seed value so that
   `curatorActive` is true when period 0 opens (ADR-019).
10. `vault.seed(amount0, amount1)` (owner, once) → creates vault + benchmark positions, mints seed ActiveLP, and
    **opens period 0**.
11. Write `deployments/<chain>.json`: every address, deploy block, git commit, config hash.

## 5. Seeding rules

- Seed MUST be ActiveLP (residual claimant) and at least `100 × minRequestQuote` in value, to make share-price
  manipulation (T-09) uneconomic and give the benchmark non-trivial liquidity (`minBenchmarkLiquidity`).
- Seed shares are held by the deployer; they are ordinary ActiveLP shares.

## 6. Verification

- `forge script script/Deploy.s.sol --rpc-url $UNICHAIN_SEPOLIA_RPC_URL --broadcast --verify` with the
  explorer's verifier settings (Blockscout/Etherscan-compatible — confirm from Unichain docs).
- Post-deploy checks (`script/Verify.s.sol`): hook flags, binding, pool initialized, positions exist with
  expected salts, `beforeAddLiquidity` rejects a router add, donate reverts, I-01 holds.

## 7. Deployed addresses (fill at M9)

| Contract | Unichain Sepolia address | Tx |
|---|---|---|
| HoldfastHook | | |
| HoldfastVault | | |
| hfSTABLE | | |
| hfACTIVE | | |
| Oracle | | |
| Reference pool id | | |
| Curated pool id | | |

## 8. Keeper

`script/Keeper.s.sol` (or a small TS script in `app/keeper`) loops:
- if `block.timestamp ≥ periodEnd` → `settlePeriod()` (retry next block on `SpotDeviationTooHigh`);
- if `keeperEligible()` → `keeperRebalance()`.
For the demo, keeper and curator run from separate keys.
