// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BondWithdrawal, CuratorPolicy, CuratorState, PairAmounts, SettlementRecord} from "../types/HoldfastTypes.sol";

/// @title IHoldfastCurator
/// @notice The curator seat of one `HoldfastVault`: who the curator is, whether the seat is active and liable, the curator
///         policy, the bond-withdrawal timer, and a bookkeeping mirror of the bond, the required bond, the escrow and the
///         vested balance the vault holds for the seat.
/// @dev ADR-034. The contract is **non-custodial**: it holds no tokens and no ERC-6909 claims, it never delegatecalls and it
///      never calls the PoolManager. The vault is the sole holder of every claim. For every function that moves assets the
///      curator contract computes the amount and updates its books, the vault performs the movement, and the vault then
///      re-validates `S + J + E == A` and I-13 (`reconciles`) before the transaction can commit; a failure reverts both
///      contracts' writes together. Errors and events are the catalogue of `IHoldfastVault`.
interface IHoldfastCurator {
    // ─── Reads ────────────────────────────────────────────────────────────────────────────────────

    /// @notice The vault this contract serves. Set once at construction; no setter.
    function VAULT() external view returns (address);

    /// @notice The current curator.
    function curator() external view returns (address);

    /// @notice The curator policy (SPEC.md §7.1).
    function policy() external view returns (CuratorPolicy memory);

    /// @notice The half-width of a keeper re-centre, in ticks (`CuratorPolicy.keeperHalfWidthTicks`), which the vault sizes the
    ///         seed's strategy range with.
    function keeperHalfWidthTicks() external view returns (uint24);

    /// @notice The whole seat in one call: the books and the state the lens reports.
    /// @return curator_ The current curator.
    /// @return state The seat state (`CuratorState`).
    /// @return withdrawal The pending bond withdrawal.
    /// @return requiredBond1 `ceil(minBondBps x A)` at the last settlement or the seed, in raw token1 units.
    /// @return bond1 The book's bond, in raw token1 units.
    /// @return escrowQuote The book's unvested escrow `E`, in quote units.
    /// @return vested The book's vested, unclaimed curator balance, in raw token units.
    function snapshot()
        external
        view
        returns (
            address curator_,
            CuratorState memory state,
            BondWithdrawal memory withdrawal,
            uint256 requiredBond1,
            uint256 bond1,
            uint256 escrowQuote,
            PairAmounts memory vested
        );

    /// @notice The flags the vault grades the closing period with.
    /// @return liable `curatorLiable` of the running period.
    /// @return feeEligible The curator that opened the period still holds the seat and the benchmark was redeployed.
    function gradeFlags() external view returns (bool liable, bool feeEligible);

    /// @notice I-13: whether the books equal the vault's live ledger exactly.
    /// @param bond1 The vault's `bond1` bucket, raw token1 units.
    /// @param escrowQuote The vault's escrow `E`, quote units.
    /// @param vested0 The vault's `curatorPayable` token0.
    /// @param vested1 The vault's `curatorPayable` token1.
    /// @return True when all four equal the book's.
    function reconciles(
        uint256 bond1,
        uint256 escrowQuote,
        uint128 vested0,
        uint128 vested1
    ) external view returns (bool);

    // ─── Curator and owner ────────────────────────────────────────────────────────────────────────

    /// @notice Requests a bond withdrawal, executable after `bondUnlockPeriods` settlements (SPEC.md §7.5).
    /// @dev Moves no asset. Reverts `OnlyCurator`, `ZeroAmount`, `BondWithdrawalPending`, `InsufficientBond` and
    ///      `BondBelowMinimum` unless retired. The amount is not reserved: a loss in the delay reduces what is paid.
    /// @custom:access Curator only
    /// @custom:emits BondWithdrawalRequested
    /// @param amount1 Raw token1 units.
    function requestBondWithdrawal(
        uint256 amount1
    ) external;

    /// @notice Sets `curatorActive = false` for future periods; liability for the running period is kept (ADR-010).
    /// @dev Moves no asset. Reverts `OnlyCurator` and `AlreadyRetired`.
    /// @custom:access Curator only
    /// @custom:emits CuratorRetired, CuratorStatusChanged
    function retire() external;

    /// @notice Replaces the curator; allowed only while `curatorActive == false` (SPEC.md §7.7, ADR-033).
    /// @dev Moves no asset. Reverts `OwnableUnauthorizedAccount` (the vault's owner is the owner), `ZeroAddress`,
    ///      `CuratorStillActive` and `CuratorFeesOutstanding`.
    /// @custom:access Vault owner only
    /// @custom:emits CuratorReplaced
    /// @param newCurator The new curator.
    function replaceCurator(
        address newCurator
    ) external;

    // ─── Vault only ───────────────────────────────────────────────────────────────────────────────

    /// @notice Posts bond in token1 (SPEC.md §7.5).
    /// @dev Anyone may post; the caller must have approved the vault. Reverts `ZeroAmount` and `UnexpectedAmountSettled`
    ///      (fee-on-transfer token, T-19). Takes effect on `curatorActive` at the next settlement.
    /// @custom:access Anyone
    /// @custom:emits BondPosted
    /// @param amount1 Raw token1 units.
    function postBond(
        uint256 amount1
    ) external;

    /// @notice Pays out a matured bond withdrawal to the requester: `min(pending, bond1)` and, unless retired, no more than
    ///         `bond1 - requiredBond1` (SPEC.md §7.5, ADR-033).
    /// @dev Reverts `NoPendingBondWithdrawal`, `OnlyCurator` (not the requester) and `BondWithdrawalNotReady`.
    /// @custom:access The requester
    /// @custom:emits BondWithdrawn
    function executeBondWithdrawal() external;

    /// @notice Pays the vested curator fees to the curator (SPEC.md §7.6).
    /// @dev Anyone may call; the recipient is always the curator (CLAUDE.md rule 7). Reverts `ZeroAmount` if nothing vested.
    /// @custom:access Anyone; pays the curator
    /// @custom:emits CuratorFeesClaimed
    function claimCuratorFees() external;

    /// @notice Authorizes a curator rebalance (SPEC.md §7.2 rules 1-6) and records its time.
    /// @dev Reverts `OnlyCurator`, `CuratorNotActive`, `InvalidState` (not `Open`, or past the boundary), `OracleUnavailable`
    ///      (zero price), `SpotDeviationTooHigh`, `RebalanceCooldownActive`, and the range errors of `RangeLib.validateRange`
    ///      and `RangeExcludesOracleTick`.
    /// @custom:access Vault only
    /// @param caller The vault's `msg.sender`.
    /// @param lower New lower tick.
    /// @param upper New upper tick.
    /// @param sqrtPriceX96 The oracle price the vault read, 0 if unavailable.
    /// @param spotSqrtPriceX96 The curated pool's spot.
    function authorizeRebalance(
        address caller,
        int24 lower,
        int24 upper,
        uint160 sqrtPriceX96,
        uint160 spotSqrtPriceX96
    ) external;

    /// @notice Opens the seat for the first period at the seed.
    /// @custom:access Vault only
    /// @param requiredBond1 `ceil(minBondBps x A)` at the seed.
    function recordSeed(
        uint256 requiredBond1
    ) external;

    /// @notice Records a settlement, emits its bond and escrow events, and opens the seat for the next period (ADR-033).
    /// @custom:access Vault only
    /// @custom:emits BondSlashed, CuratorFeeClawedBack, CuratorFeeVested, CuratorFeeAccrued, CuratorStatusChanged
    /// @param r What the settlement did to the seat.
    function recordSettlement(
        SettlementRecord calldata r
    ) external;
}
