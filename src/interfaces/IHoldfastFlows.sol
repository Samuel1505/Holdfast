// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Tranche} from "../types/HoldfastTypes.sol";

/// @notice Which vault bucket a flows payout is drawn from (`HoldfastVault.payFromBucket`).
enum FlowBucket {
    /// Unsettled StableLP deposits of the open epoch.
    PendingStable,
    /// Unsettled ActiveLP deposits of the open epoch.
    PendingActive,
    /// Tokens owed to withdrawers of settled epochs.
    Withdrawal,
    /// Unfilled StableLP deposits of settled epochs.
    Refund,
    /// The curator bond (token1 only); drawn and filled by the curator book (ADR-035).
    Bond,
    /// Vested curator fees; drawn by the curator book (ADR-035).
    CuratorPayable
}

/// @notice What the vault needs back from `settleEpoch`.
struct EpochOutput {
    // share of the pool that leaves as outflows (vesting escrow and withdrawals), 1e18 = all
    uint256 outflowFractionE18;
    // value paid to withdrawers, quote units
    uint256 withdrawQuote;
    // share of StableLP deposits that was accepted, 1e18 = all
    uint256 fillRatioE18;
    // S after the waterfall, the outflows and the inflows, quote units
    uint256 stableQuote;
}

/// @title IHoldfastFlows
/// @notice The epoch book of deposits and withdrawals and the owner of both tranche tokens (ADR-035). Non-custodial: the
///         tokens of every request sit in the vault as ERC-6909 claims; this contract holds only tranche shares.
interface IHoldfastFlows {
    // ─── Events ───────────────────────────────────────────────────────────────────────────────────

    /// @notice A deposit was requested into `epoch`.
    event DepositRequested(
        uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 amount0, uint256 amount1
    );
    /// @notice A pending deposit was cancelled and its tokens returned.
    event DepositCancelled(
        uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 amount0, uint256 amount1
    );
    /// @notice A withdrawal was requested; the shares moved into escrow.
    event WithdrawRequested(uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 shares);
    /// @notice A pending withdrawal was cancelled and its shares returned.
    event WithdrawCancelled(uint64 indexed epoch, Tranche indexed tranche, address indexed user, uint256 shares);
    /// @notice A settled epoch entitlement was claimed.
    event Claimed(
        uint64 indexed epoch,
        Tranche indexed tranche,
        address indexed user,
        uint256 sharesMinted,
        uint256 refund0,
        uint256 refund1,
        uint256 payout0,
        uint256 payout1
    );
    /// @notice An epoch was settled.
    event EpochSettled(
        uint64 indexed epoch,
        uint256 withdrawQuote,
        uint256 fillRatioE18,
        uint256 stableQuote,
        uint256 sharesStable,
        uint256 sharesActive
    );

    // ─── Errors ───────────────────────────────────────────────────────────────────────────────────

    /// @notice The caller is not the vault.
    error OnlyVault(address caller);
    /// @notice A zero address was supplied.
    error ZeroAddress();
    /// @notice A request needs a non-zero amount.
    error ZeroAmount();
    /// @notice Requests are accepted only while the period is open (SPEC.md §6.1; the restrictive choice, ADR-035).
    error RequestsClosed();
    /// @notice The epoch is already settled.
    error EpochAlreadySettled(uint64 epoch);
    /// @notice The epoch is not settled yet.
    error EpochNotSettled(uint64 epoch);
    /// @notice Nothing to claim or cancel for the caller in this (epoch, tranche).
    error NothingToClaim(uint64 epoch, Tranche tranche);

    // ─── User surface ─────────────────────────────────────────────────────────────────────────────

    /// @notice Requests a deposit into the open epoch. The caller must have approved the vault for both tokens.
    function requestDeposit(
        Tranche tranche,
        uint256 amount0,
        uint256 amount1
    ) external returns (uint64 epoch);

    /// @notice Cancels the caller's whole pending deposit in an unsettled epoch.
    function cancelDeposit(
        uint64 epoch,
        Tranche tranche
    ) external;

    /// @notice Escrows `shares` of the tranche token for withdrawal at the next settlement. The caller must have approved
    ///         this contract for the shares.
    function requestWithdraw(
        Tranche tranche,
        uint256 shares
    ) external returns (uint64 epoch);

    /// @notice Cancels the caller's whole pending withdrawal in an unsettled epoch.
    function cancelWithdraw(
        uint64 epoch,
        Tranche tranche
    ) external;

    /// @notice Settles the caller's entitlement in a settled epoch: shares for a filled deposit, the refund of an unfilled
    ///         StableLP deposit, and the payout of a withdrawal. Claimable once.
    function claim(
        uint64 epoch,
        Tranche tranche
    ) external;

    // ─── Vault surface ────────────────────────────────────────────────────────────────────────────

    /// @notice Mints the seed ActiveLP shares. Vault only.
    function mintSeed(
        address to,
        uint256 shares
    ) external;

    /// @notice Runs the waterfall, prices the epoch's withdrawals and deposits and burns/mints the shares. Vault only.
    /// @dev The epoch, the claim ledger `S` and `J`, the elapsed time and the senior and junior parameters are read from the
    ///      vault's storage (ADR-035); the vault supplies what the grade just computed.
    /// @param sqrtPriceX96 The settlement price.
    /// @param d1Quote The depositor pool after the fee and the vesting escrow (`GradeResult.d1Quote`).
    /// @param vestQuote The vesting escrow leaving the pool in kind.
    /// @param poolQuote `A1 + coverBond`.
    function settleEpoch(
        uint160 sqrtPriceX96,
        uint256 d1Quote,
        uint256 vestQuote,
        uint256 poolQuote
    ) external returns (EpochOutput memory out);

    /// @notice Records the tokens the settlement set aside for the epoch's withdrawers. Vault only.
    function recordPayout(
        uint64 epoch,
        uint256 payout0,
        uint256 payout1
    ) external;

    /// @notice The vault this book serves.
    function vault() external view returns (address);

    /// @notice `hfSTABLE`.
    function stableToken() external view returns (address);

    /// @notice `hfACTIVE`.
    function activeToken() external view returns (address);

    /// @notice The share token of a tranche.
    function tokenOf(
        Tranche tranche
    ) external view returns (address);
}
