# V4_INTEGRATION.md — Uniswap v4 specifics and gotchas

> Status: **Normative.** Everything here was checked against v4-core `bea7f6d` and OZ uniswap-hooks
> v1.3.0. If you pin newer versions, re-verify each item marked ⚠️ against the source and update this file.

---

## 1. Imports (verify paths against the pinned submodules)

```solidity
// v4-core
import {IPoolManager}            from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback}         from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks}                  from "v4-core/src/interfaces/IHooks.sol";
import {Hooks}                   from "v4-core/src/libraries/Hooks.sol";
import {PoolKey}                 from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary}   from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta}            from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";   // ⚠️ moved here in recent versions
import {StateLibrary}            from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath}                from "v4-core/src/libraries/TickMath.sol";
import {FullMath}                from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128}           from "v4-core/src/libraries/FixedPoint128.sol";
import {FixedPoint96}            from "v4-core/src/libraries/FixedPoint96.sol";
// v4-periphery
import {LiquidityAmounts}        from "v4-periphery/src/libraries/LiquidityAmounts.sol";   // getLiquidityForAmounts only
import {SqrtPriceMath}           from "v4-core/src/libraries/SqrtPriceMath.sol";             // amounts for liquidity (valuation)
// OZ uniswap-hooks
import {BaseHook}                from "uniswap-hooks/src/base/BaseHook.sol";                // ⚠️ not in v4-periphery anymore
import {CurrencySettler}         from "uniswap-hooks/src/utils/CurrencySettler.sol";
```

Test utilities: v4-core `test/utils/Deployers.sol` (fresh PoolManager, routers, currencies) and v4-periphery
`test/shared/HookMiner.sol` (`find(deployer, flags, creationCode, constructorArgs)`).

---

## 2. Hook permissions and address mining

```solidity
function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
    p.beforeInitialize   = true;
    p.beforeAddLiquidity = true;
    p.beforeSwap         = true;
    p.afterSwap          = true;
    p.beforeDonate       = true;
}
```
Flags: `BEFORE_INITIALIZE_FLAG | BEFORE_ADD_LIQUIDITY_FLAG | BEFORE_SWAP_FLAG | AFTER_SWAP_FLAG | BEFORE_DONATE_FLAG`.

- The hook address's low 14 bits (`Hooks.ALL_HOOK_MASK`) must equal exactly these flags. `BaseHook`'s
  constructor calls `Hooks.validateHookPermissions` and reverts on mismatch.
- Mine a CREATE2 salt with `HookMiner.find(CREATE2_DEPLOYER, flags, type(HoldfastHook).creationCode, abi.encode(pm, initializer))`.
  In Foundry scripts the deployer for `new X{salt: s}()` is the canonical CREATE2 factory
  `0x4e59b44847b379578588920cA78FbF26c0B4956C`; in tests it is the test contract. Use the right one.
- `BaseHook` (OZ) exposes internal overrides: `_beforeInitialize`, `_beforeAddLiquidity`, `_beforeSwap`,
  `_afterSwap`, `_beforeDonate`. Override those, not the external functions. The external entrypoints
  are `onlyPoolManager`.

---

## 3. Callback signatures (OZ BaseHook internal forms)

```solidity
function _beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96) internal override returns (bytes4);
function _beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata p, bytes calldata d)
    internal override returns (bytes4);
function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata p, bytes calldata d)
    internal override returns (bytes4, BeforeSwapDelta, uint24);
function _afterSwap(address sender, PoolKey calldata key, SwapParams calldata p, BalanceDelta delta, bytes calldata d)
    internal override returns (bytes4, int128);
function _beforeDonate(address sender, PoolKey calldata key, uint256 a0, uint256 a1, bytes calldata d)
    internal override returns (bytes4);
```
`sender` is the address that called the PoolManager (the unlocker / router), **not** the end user.

---

## 4. `noSelfCall` — why positions belong to the vault

v4's `Hooks` library wraps lifecycle calls in:
```solidity
modifier noSelfCall(IHooks self) { if (msg.sender != address(self)) { _; } }
```
If the hook itself called `modifyLiquidity`, its own `beforeAddLiquidity` would be **skipped**. Holdfast
puts positions in the **vault**, so every add triggers `beforeAddLiquidity(sender = vault)` and the gate
`sender == vault` is meaningful and testable. Never move position ownership to the hook.

---

## 5. Positions, salts, fees

- Position key = `keccak256(abi.encodePacked(owner, tickLower, tickUpper, salt))`.
- Holdfast positions: `owner = vault`, `salt ∈ {VAULT_SALT, BENCHMARK_SALT}`. Two positions, same owner,
  same pool, independent ranges — both accrue from the same global fee growth.
- `modifyLiquidity(key, ModifyLiquidityParams({tickLower, tickUpper, liquidityDelta, salt}), hookData)`
  returns `(BalanceDelta callerDelta, BalanceDelta feesAccrued)`. **`callerDelta` already includes
  `feesAccrued`.** Fees are auto-collected on every modify.
- To collect fees without changing liquidity, "poke" with `liquidityDelta = 0`. ⚠️ This reverts with
  `CannotUpdateEmptyPosition` if the position has zero liquidity. Always check
  `StateLibrary.getPositionLiquidity` first.
- Read-only valuation (used in `onBoundary`, inside a trader's swap): `StateLibrary.getFeeGrowthInside`
  and `StateLibrary.getPositionInfo(pm, poolId, owner, lower, upper, salt)`. These use `extsload` and are
  safe to call during another account's unlock.
- **Batched form (ADR-027).** `onBoundary` reads every slot it needs (slot0, both positions' liquidity and
  fee-growth-inside inputs, the boundary ticks' outside growth, global growth) in one
  `IExtsload.extsload(bytes32[] slots)` call. A library derives the slots exactly as `StateLibrary` does, and a
  test asserts equality of slots and decoded values against `StateLibrary` for the same pool state.

---

## 6. Unlock patterns

All vault operations that move assets run through one entrypoint:
```solidity
function unlockCallback(bytes calldata data) external returns (bytes memory) {
    if (msg.sender != address(poolManager)) revert NotPoolManager();
    (Action action, bytes memory payload) = abi.decode(data, (Action, bytes));
    if (action == Action.DEPOSIT)    return _onDeposit(payload);
    if (action == Action.CANCEL)     return _onCancel(payload);
    if (action == Action.CLAIM)      return _onClaim(payload);
    if (action == Action.REBALANCE)  return _onRebalance(payload);
    if (action == Action.SETTLE)     return _onSettle(payload);
    if (action == Action.BOND)       return _onBond(payload);
    // also: SEED (SPEC §5.2), CURATOR_CLAIM / BOND_WITHDRAW (payouts via take) — added in M2/M4
    revert UnknownAction();
}
```
**Every unlock MUST end with zero outstanding deltas for the vault** (`CurrencyNotSettled` otherwise).

### 6.1 Moving value in / out (ERC-6909)
| Need | Calls |
|---|---|
| User ERC-20 → vault claim | `pm.sync(c)`; `IERC20(c).safeTransferFrom(user, pm, a)`; `pm.settle()`; `pm.mint(vault, c.toId(), a)` |
| Vault claim → user ERC-20 | `pm.burn(vault, c.toId(), a)`; `pm.take(c, user, a)` |
| Positive delta (pool owes vault) → claim | `pm.mint(vault, c.toId(), a)` |
| Negative delta (vault owes pool) from claim | `pm.burn(vault, c.toId(), a)` |

`CurrencySettler` (OZ) wraps these; use it or an equivalent internal library with the same semantics.

### 6.2 Rebalance in one unlock (flash accounting)
```
1. (d1, ) = modifyLiquidity(curated, vaultRange, −L_old, VAULT_SALT)      // +amounts +fees owed to vault
2. sd = swap(referencePool, zeroForOne, −amountIn exactIn, sqrtPriceLimit) // reference pool, NOT curated
3. L_new = getLiquidityForAmounts(oracle sqrtP, newRange, available0, available1)
4. (d2, ) = modifyLiquidity(curated, newRange, +L_new, VAULT_SALT)        // vault owes amounts
5. net = d1 + sd + d2  → for each currency: net > 0 → mint into strategyIdle; net < 0 → burn from strategyIdle
```
Only the net is settled. No ERC-20 moves at all.

⚠️ For step 3 use the **spot** price of the curated pool when computing what can actually be added
(amounts required depend on the pool's current price), but validate spot against the oracle first
(`maxOracleDeviationBps`). Valuation always uses the oracle.

### 6.3 Settlement in one unlock
Collect (poke) both positions → partial removals for outflows → benchmark full remove/add →
strategyIdle redeploy → net all deltas into 6909 buckets. See `SPEC.md §8`.

---

## 7. Swap-path safety

- `beforeSwap` boundary call is wrapped in `try/catch` with a gas cap. The hook sets its "fired" flag
  **before** the call so a reverting vault cannot cause repeated attempts (and gas burn) on every swap.
- `afterSwap` only reads `slot0` and writes the hook's own storage.
- Neither callback returns non-zero deltas. `BeforeSwapDelta` is `ZERO_DELTA`, fee override `0`.
- No `*ReturnDelta` permissions are enabled, so the hook cannot affect swap amounts even by bug.

---

## 8. Donations

`IPoolManager.donate` credits all in-range liquidity at the current tick — including the benchmark.
A donor (including the curator) could inflate `B1` or `V1`. `beforeDonate` therefore always reverts.

---

## 9. Token ordering and quote currency

v4 sorts `currency0 < currency1` by address. Holdfast values everything in **token1**. If the desired quote
(e.g. USDC) sorts as token0 on a given chain, either:
- (preferred) choose that pool anyway and let the oracle adapter express `P` as token1-per-token0 — the
  math is unchanged, only the UI labels flip; or
- deploy with an inverted config flag that the UI reads.
The contracts never assume which token is "the stablecoin".

---

## 10. Unichain specifics

- Unichain is an OP-Stack L2. Block time ~1s; use timestamps, never block numbers, for periods.
- For Chainlink on L2, check the **sequencer uptime feed** (when available) in the adapter: if the sequencer
  is down or restarted within a grace period, treat the price as stale.
- Addresses (PoolManager, routers, feeds) for Unichain and Unichain Sepolia MUST be taken from the official
  Uniswap deployments page and Chainlink data-feeds directory and written into `script/config/*.json` by a
  human. Do not type them from memory.

---

## 11. Checklist before any v4-facing PR

- [ ] Imports resolve against pinned submodules.
- [ ] Every unlock path tested for zero residual deltas (`CurrencyNotSettled` never thrown).
- [ ] Every poke guarded for empty positions.
- [ ] No hook callback can revert due to oracle/vault state (fuzzed).
- [ ] `beforeAddLiquidity` rejects router/PositionManager adds (integration test with v4 `PoolModifyLiquidityTest`).
- [ ] `donate` reverts (integration test).
- [ ] Rebalance never swaps on the curated pool (assert `swap` target in test via event/trace).
