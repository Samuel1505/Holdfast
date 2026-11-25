# CONVENTIONS.md — Code style and engineering standards

> Status: **Normative.** `make fmt-check lint` enforces what tooling can; reviewers enforce the rest.

---

## 1. Solidity

- `pragma solidity 0.8.26;` (exact) in `src/`. Tests and scripts may use `^0.8.26`.
- SPDX: `// SPDX-License-Identifier: MIT` (or the license chosen in ADR-015) on every file.
- One contract/library/interface per file; file name == contract name.
- Order within a contract (follow strictly):
  1. type declarations (using-for, structs, enums local to the contract)
  2. constants, then immutables
  3. storage variables (grouped by concern, packed — see §5)
  4. events and errors (declared in the interface, not the contract)
  5. modifiers
  6. constructor
  7. external functions (state-changing), then external view
  8. public, internal, private
  9. `unlockCallback` handlers grouped under a `// ─── Unlock handlers ───` banner
- `forge fmt` with `line_length = 120`, `tab_width = 4`, `bracket_spacing = false`, `int_types = "long"`,
  `multiline_func_header = "params_first"`, `quote_style = "double"`, `number_underscore = "thousands"`.

## 2. Naming

| Thing | Style | Example |
|---|---|---|
| Contracts, libraries, structs, enums | PascalCase | `HoldfastVault`, `FrozenQuantities` |
| Functions, variables | camelCase | `settlePeriod`, `strategyIdle0` |
| Constants & immutables | SCREAMING_SNAKE (constants), camelCase allowed for immutables when public API | `BPS`, `VAULT_SALT` |
| Private/internal functions | leading underscore | `_onSettle` |
| Private/internal storage | leading underscore only if shadowing risk | — |
| Events | past tense noun-verb | `PeriodSettled`, `BondSlashed` |
| Errors | condition that failed | `RebalanceCooldownActive(uint256 readyAt)` |

**Units in names are mandatory** when a number has a unit:
`valueQuote`, `amount0`, `sqrtPriceX96`, `feeGrowthInside0X128`, `widthTicks`, `cooldownSeconds`,
`performanceFeeBps`, `ppsE18`. A bare `price` or `amount` is a review rejection.

## 3. NatSpec

Every contract, interface, function (all visibilities), event, error, struct, and non-trivial storage var:

```solidity
/// @notice Settles the current period: grades the curator, applies escrow/bond, runs the tranche
///         waterfall, processes queued flows, re-centres the benchmark, and opens the next period.
/// @dev    Permissionless. Reverts before `periodEnd`. Executes entirely inside one PoolManager unlock.
///         See SPEC.md §8 for the exact ordering; changing the order is a spec change.
/// @custom:access Anyone
/// @custom:emits PeriodSettled, (CuratorFeeAccrued | CuratorFeeClawedBack | BondSlashed), CuratorFeeVested
/// @return record The immutable PeriodRecord appended for the settled period.
function settlePeriod() external returns (PeriodRecord memory record);
```
- Reference spec sections in `@dev` (`SPEC.md §x`, `ACCOUNTING.md §y`).
- State rounding direction in `@dev` for any function that divides.
- `@custom:access` on every external function.

## 4. Errors, events, requires

- Custom errors only; no `require(cond, "string")`. `require(cond, CustomError())` is allowed (0.8.26).
- Errors carry the offending values where cheap.
- Every state-changing external function emits at least one event with enough data to rebuild the ledger
  off-chain (the dashboard relies on this).

## 5. Storage

- Group related fields into structs; pack `uint64` timestamps, `int24` ticks, `uint16` bps together.
- Document the slot layout of hot structs in a comment block.
- No storage reads in loops; cache in memory.
- Transient storage (`tstore/tload` via OZ `ReentrancyGuardTransient` or a small internal lib) for the reentrancy lock.

## 6. Math

- Use `FullMath.mulDiv` / `mulDivRoundingUp`; never `a * b / c` where `a * b` can exceed 2^256.
- Every division has a comment with its rounding direction and reason, matching `ACCOUNTING.md §9`.
- Signed ↔ unsigned via OZ `SafeCast`. `unchecked` only with a proof comment (e.g. fee-growth wraparound,
  loop counters).
- No magic numbers: `BPS = 10_000`, `PPS_SCALE = 1e18`, `Q96`, `Q128` named constants.

## 7. External calls & security patterns

- Checks → effects → interactions. Ledger updated before any `unlock`.
- Only `unlockCallback` moves assets; it verifies `msg.sender == address(poolManager)`.
- `SafeERC20` for every ERC-20 interaction.
- No `tx.origin`, `delegatecall`, `selfdestruct`, inline assembly except audited v4/OZ libraries.
- Oracle calls on the swap path: `try/catch` with gas cap.

## 8. Libraries vs contracts

- Pure math → `library` with `internal` functions (inlined) unless size forces `public` linking (ADR).
- Libraries take explicit parameters; no hidden storage access except `StateLibrary` reads, which take
  the PoolManager explicitly.

## 9. Tests

See `TESTING.md §10` for naming. Additionally:
- Arrange / Act / Assert blocks separated by blank lines.
- Use fixture helpers; no copy-pasted deployment code.
- Assert events with `vm.expectEmit(true, true, true, true)`.
- Fuzz with `bound()`, never `vm.assume` for ranges.

## 10. Git

- Conventional commits: `feat(vault): settle outflows pro-rata`, `fix(hook): ...`, `test(invariant): ...`,
  `docs(spec): ...`, `chore: ...`, `perf: ...`.
- One logical change per commit. Commit `.gas-snapshot` with the change that moved it.
- Branches: `m<N>-<slug>` per milestone (e.g. `m3-grading`).
- Never commit `.env`, private keys, or RPC URLs with keys.

## 11. Scripts

- Foundry scripts read every address from `script/config/<chain>.json` via `vm.readFile` + `vm.parseJson*`.
- Scripts are idempotent where possible (skip steps already done, detected on-chain).
- Every deployment writes `deployments/<chain>.json` (addresses, block, commit hash).

## 12. Documentation discipline

- Code and docs change together. A PR that changes behaviour without touching `SPEC.md` is incomplete.
- New decisions → ADR in `DECISIONS.md` with status, context, decision, consequences.
