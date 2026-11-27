// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {
    BenchSwapInput,
    BenchSwapPlan,
    GradeInput,
    FrozenPosition,
    GradeResult,
    PairAmounts,
    SeedInput,
    SeedPlan,
    SettleInput
} from "../types/HoldfastTypes.sol";

/// @title IHoldfastSettlement
/// @notice The vault's stateless computation engine (ADR-031, ADR-031a): pure functions over values the vault passes in.
/// @dev The engine has no storage, holds no assets or claims, and has no privileged caller. Its address is an
///      immutable of the vault. Every function is `pure`, so the vault reaches it with a `STATICCALL` and a wrong
///      answer can only be a wrong number, which the vault re-checks against the accounting identity before it
///      commits anything (`SettlementIdentityViolated`).
interface IHoldfastSettlement {
    /// @notice Prices and sizes both seed positions (SPEC.md §5.2, ADR-004): spot guard, minimum value, the benchmark's
    ///         share, both ranges and the liquidity each allotment buys at spot.
    /// @dev Reverts `SpotDeviationTooHigh`, `SeedTooSmall`. Leaves `payer` zero for the vault to fill.
    /// @param input The seed's inputs.
    /// @return plan The plan the seed unlock executes.
    function planSeed(
        SeedInput calldata input
    ) external pure returns (SeedPlan memory plan);

    /// @notice The spot guard and the new benchmark range for a settlement (SPEC.md §8.2, §8.8).
    /// @dev Reverts `SpotDeviationTooHigh` if the curated pool's spot is more than `maxOracleDeviationBps` from `P`.
    /// @param input The settlement's inputs.
    /// @return benchLower New benchmark lower tick.
    /// @return benchUpper New benchmark upper tick.
    function planSettle(
        SettleInput calldata input
    ) external pure returns (int24 benchLower, int24 benchUpper);

    /// @notice Grades the period and splits a loss across escrow and bond (SPEC.md §8.3-§8.4, ACCOUNTING.md §4-§6.2).
    /// @dev `V1` and `B1` are valued from the frozen quantities at `P`. The fee is capped so that it never exceeds what
    ///      remains after the vesting escrow and the bond cover, and `D1` saturates at zero: neither can revert, so a
    ///      crash cannot block a settlement (CLAUDE.md rule 3). Rounding: grade errs against the curator, fee rounds
    ///      down, the outflow fraction rounds down (ACCOUNTING.md §9.1).
    /// @param input The period's inputs.
    /// @return result The skill result, with the period's record (all but the ledger after settlement).
    function grade(
        GradeInput calldata input
    ) external pure returns (GradeResult memory result);

    /// @notice The deterministic inventory swap of the benchmark re-centre (SPEC.md §8.8, ADR-032).
    /// @dev Never reverts for a refusal: every guard (no reference pool, reference price too far from the oracle, price
    ///      limit already passed, nothing to swap) returns a plan whose `skip` says why.
    /// @param input The re-centre's inputs.
    /// @return plan The swap to make, or why not.
    function planBenchmarkSwap(
        BenchSwapInput calldata input
    ) external pure returns (BenchSwapPlan memory plan);

    /// @notice Reconciles the ledger with the vault's own valuation of its live assets (ACCOUNTING.md §9.2).
    /// @dev `J = aLive - S - E`; if that underflows ActiveLP is zero and StableLP absorbs the shortfall. The vault
    ///      checks `S + J + E == aLive` on the answer before committing and reverts `SettlementIdentityViolated`
    ///      otherwise (ADR-031a).
    /// @param aLiveQuote Live value of all managed assets at the settlement price.
    /// @param stableQuote StableLP claim before reconciliation.
    /// @param escrowQuote Escrow claim after settlement (`E_new`).
    /// @return stableAfterQuote StableLP claim after reconciliation.
    /// @return activeQuote ActiveLP claim (residual).
    /// @return shortfallQuote Quote units deducted from StableLP, 0 in the normal case.
    function reconcile(
        uint256 aLiveQuote,
        uint256 stableQuote,
        uint256 escrowQuote
    ) external pure returns (uint256 stableAfterQuote, uint256 activeQuote, uint256 shortfallQuote);

    /// @notice The most liquidity `amount0`/`amount1` buy over `[lower, upper)` at `spot` (what the PoolManager charges).
    /// @dev `LiquidityAmounts.getLiquidityForAmounts` over the tick prices: never asks for more than the amounts.
    /// @param spot The curated pool's current price.
    /// @param lower Range lower tick.
    /// @param upper Range upper tick.
    /// @param amount0 Raw token0 units available.
    /// @param amount1 Raw token1 units available.
    /// @return liquidity v4 liquidity units, rounded down.
    function liquidityFor(
        uint160 spot,
        int24 lower,
        int24 upper,
        uint256 amount0,
        uint256 amount1
    ) external pure returns (uint128 liquidity);

    /// @notice Values two positions plus their idle balances at `price` (ACCOUNTING.md §3.4, rounded down), and the bond the
    ///         curator must hold against their sum: `ceil(minBondBps x (V + B))` (ACCOUNTING.md §9.1: required amounts round up).
    /// @param a First position (the strategy).
    /// @param aIdle Its idle balances.
    /// @param b Second position (the benchmark).
    /// @param bIdle Its idle balances.
    /// @param price The oracle price.
    /// @param minBondBps Minimum bond in bps of the managed value.
    /// @return aQuote Value of the first, quote units.
    /// @return bQuote Value of the second, quote units.
    /// @return requiredBond1 The bond to hold, raw token1 units.
    function values(
        FrozenPosition calldata a,
        PairAmounts calldata aIdle,
        FrozenPosition calldata b,
        PairAmounts calldata bIdle,
        uint160 price,
        uint256 minBondBps
    ) external pure returns (uint256 aQuote, uint256 bQuote, uint256 requiredBond1);

    /// @notice What leaves the pool when the fraction `fractionE18` of it is paid out (ACCOUNTING.md §8.3): that fraction of
    ///         each position's liquidity and of each idle bucket, all rounded down.
    /// @param fractionE18 The outflow fraction, `1e18` = the whole pool.
    /// @param vaultLiquidity The strategy position's liquidity.
    /// @param benchLiquidity The benchmark position's liquidity.
    /// @param strategyIdle The strategy's idle balances.
    /// @param benchIdle The benchmark's idle balances.
    /// @return removeVault Liquidity to remove from the strategy position.
    /// @return removeBench Liquidity to remove from the benchmark position.
    /// @return takeStrategy Amounts to take from the strategy's idle balances.
    /// @return takeBench Amounts to take from the benchmark's idle balances.
    function planOutflow(
        uint256 fractionE18,
        uint128 vaultLiquidity,
        uint128 benchLiquidity,
        PairAmounts calldata strategyIdle,
        PairAmounts calldata benchIdle
    )
        external
        pure
        returns (
            uint128 removeVault,
            uint128 removeBench,
            PairAmounts memory takeStrategy,
            PairAmounts memory takeBench
        );
}
