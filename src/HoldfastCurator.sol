// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {FlowBucket} from "./interfaces/IHoldfastFlows.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {RangeLib} from "./libraries/RangeLib.sol";
import {IHoldfastCurator} from "./interfaces/IHoldfastCurator.sol";
import {IHoldfastVault} from "./interfaces/IHoldfastVault.sol";
import {
    BondWithdrawal,
    CuratorPolicy,
    CuratorState,
    PairAmounts,
    PeriodState,
    SettlementRecord
} from "./types/HoldfastTypes.sol";

/// @dev The vault reads the seat needs: its owner, its running period, and raw storage for one parameter.
interface IVaultSeatReads {
    function tickSpacing() external view returns (int24);
    function owner() external view returns (address);
    function periodIndex() external view returns (uint64);
    function extsload(
        bytes32 startSlot,
        uint256 nSlots
    ) external view returns (bytes32[] memory values);
}

/// @title HoldfastCurator
/// @notice The curator seat of one `HoldfastVault` (ADR-034): curator, seat state, policy, bond-withdrawal timer, and the
///         bond, required-bond, escrow and vested balances as the seat's books.
/// @dev **Non-custodial and non-delegating.** It holds no tokens and no claims, never calls the PoolManager and is never
///      the target of a delegatecall. It is deployed by the vault in its constructor with the vault as the immutable
///      `VAULT`; there is no setter and no owner of its own (the vault's owner is the owner here). Functions that move
///      assets are `onlyVault`: they compute the amount and update the books, the vault moves the assets and then checks
///      I-13 against its own buckets before anything commits. The functions open to others (`requestBondWithdrawal`,
///      `retire`, `replaceCurator`) move no asset and touch only this contract's state.
/// @dev The vault's book primitives (ADR-035).
interface IBookVault {
    function pullDeposit(
        address payer,
        FlowBucket bucket,
        uint256 amount0,
        uint256 amount1
    ) external;
    function payFromBucket(
        FlowBucket bucket,
        address to,
        uint256 amount0,
        uint256 amount1
    ) external;
}

contract HoldfastCurator is IHoldfastCurator {
    using SafeCast for uint256;

    /// @dev Only the vault may call.
    error NotVault(address caller);

    /// @dev Slot of the vault's `Params _params` word 0, and the byte offset of `bondUnlockPeriods` in it (little end first).
    ///      The same constants the lens decodes with; pinned by `HoldfastVaultBond.test_request_datesTheWithdrawalBy...`.
    bytes32 private constant SLOT_PARAMS_WORD0 = bytes32(uint256(18));
    uint256 private constant BOND_UNLOCK_BYTE_OFFSET = 14;

    /// @inheritdoc IHoldfastCurator
    address public immutable VAULT;

    /// @inheritdoc IHoldfastCurator
    address public curator;

    /// @dev The seat (ADR-033): the period's curator, `active`, `retired`, `liable`, the last rebalance, and whether the
    ///      benchmark failed to redeploy.
    CuratorState private _cs;

    /// @dev The pending bond withdrawal, if any (`amount1 == 0` means none).
    BondWithdrawal private _bw;

    /// @dev The curator policy (SPEC.md §7.1), validated by the vault against its parameters before this contract exists.
    CuratorPolicy private _policy;

    /// @dev The books (I-13): equal, at all times between transactions, to the vault's `bond1` bucket, its escrow `E` and its
    ///      `curatorPayable` bucket. Raw token1 units, quote units and raw token units respectively.
    uint256 private _bond1;
    uint256 private _escrowQuote;
    PairAmounts private _vested;

    /// @dev `ceil(minBondBps x A)` at the last settlement or the seed, in raw token1 units.
    uint256 private _requiredBond1;

    /// @notice Unix timestamp of the last curator rebalance, 0 if none (SPEC.md §7.2 rule 2).
    uint64 public lastRebalanceAt;

    modifier onlyVault() {
        if (msg.sender != VAULT) revert NotVault(msg.sender);
        _;
    }

    /// @param vault_ The vault, which is the deployer.
    /// @param curator_ The first curator.
    /// @param policy_ The curator policy.
    constructor(
        address vault_,
        address curator_,
        CuratorPolicy memory policy_
    ) {
        if (vault_ == address(0) || curator_ == address(0)) revert IHoldfastVault.ZeroAddress();
        VAULT = vault_;
        curator = curator_;
        _policy = policy_;
    }

    // ─── Reads ────────────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastCurator
    function policy() external view returns (CuratorPolicy memory) {
        return _policy;
    }

    /// @inheritdoc IHoldfastCurator
    function keeperHalfWidthTicks() external view returns (uint24) {
        return _policy.keeperHalfWidthTicks;
    }

    /// @inheritdoc IHoldfastCurator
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
        )
    {
        return (curator, _cs, _bw, _requiredBond1, _bond1, _escrowQuote, _vested);
    }

    /// @inheritdoc IHoldfastCurator
    function gradeFlags() external view returns (bool liable, bool feeEligible) {
        // A curator replaced mid-period earns no fee for it, though a loss still falls on the bond (ADR-033); a benchmark
        // that could not be redeployed earns the curator no fee either (T-21).
        return (_cs.liable, _cs.periodCurator == curator && !_cs.benchRedeployFailed);
    }

    /// @inheritdoc IHoldfastCurator
    function reconciles(
        uint256 bond1,
        uint256 escrowQuote,
        uint128 vested0,
        uint128 vested1
    ) external view returns (bool) {
        return
            bond1 == _bond1 && escrowQuote == _escrowQuote && vested0 == _vested.amount0 && vested1 == _vested.amount1;
    }

    // ─── Curator and owner ────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastCurator
    function requestBondWithdrawal(
        uint256 amount1
    ) external {
        if (msg.sender != curator) revert IHoldfastVault.OnlyCurator(msg.sender);
        if (amount1 == 0) revert IHoldfastVault.ZeroAmount();
        if (_bw.amount1 != 0) revert IHoldfastVault.BondWithdrawalPending();
        uint256 bond = _bond1;
        if (amount1 > bond) revert IHoldfastVault.InsufficientBond(amount1, bond);
        if (!_cs.retired) {
            uint256 required = _requiredBond1;
            if (bond - amount1 < required) revert IHoldfastVault.BondBelowMinimum(bond - amount1, required);
        }
        IVaultSeatReads v = IVaultSeatReads(VAULT);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint8 unlockPeriods = uint8(uint256(v.extsload(SLOT_PARAMS_WORD0, 1)[0]) >> (BOND_UNLOCK_BYTE_OFFSET * 8));
        uint64 ready = v.periodIndex() + unlockPeriods;
        _bw = BondWithdrawal({to: msg.sender, readyPeriodIndex: ready, amount1: amount1.toUint128()});
        emit IHoldfastVault.BondWithdrawalRequested(amount1, ready);
    }

    /// @inheritdoc IHoldfastCurator
    function retire() external {
        if (msg.sender != curator) revert IHoldfastVault.OnlyCurator(msg.sender);
        if (_cs.retired) revert IHoldfastVault.AlreadyRetired();
        bool wasActive = _cs.active;
        _cs.retired = true;
        _cs.active = false;
        emit IHoldfastVault.CuratorRetired(msg.sender);
        if (wasActive) emit IHoldfastVault.CuratorStatusChanged(msg.sender, false);
    }

    /// @inheritdoc IHoldfastCurator
    function replaceCurator(
        address newCurator
    ) external {
        if (msg.sender != IVaultSeatReads(VAULT).owner()) revert Ownable.OwnableUnauthorizedAccount(msg.sender);
        if (newCurator == address(0)) revert IHoldfastVault.ZeroAddress();
        if (_cs.active) revert IHoldfastVault.CuratorStillActive();
        // The seat must hold no fee claim, so no fee can pass to the successor (ADR-033): escrow vests at the next settlement
        // of an inactive curator, and anyone may flush the vested balance with the vault's `claimCuratorFees`.
        if (_escrowQuote != 0 || _vested.amount0 != 0 || _vested.amount1 != 0) {
            revert IHoldfastVault.CuratorFeesOutstanding();
        }
        address old = curator;
        curator = newCurator;
        _cs.retired = false;
        emit IHoldfastVault.CuratorReplaced(old, newCurator);
    }

    // ─── Bond and fee payouts (ADR-035) ───────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastCurator
    /// @dev Records first, then the vault pulls the tokens and re-validates the books (I-13); any failure reverts both.
    function postBond(
        uint256 amount1
    ) external {
        if (amount1 == 0) revert IHoldfastVault.ZeroAmount();
        uint256 total = _bond1 + amount1;
        _bond1 = total;
        IBookVault(VAULT).pullDeposit(msg.sender, FlowBucket.Bond, 0, amount1);
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.BondPosted(msg.sender, amount1, total);
    }

    /// @inheritdoc IHoldfastCurator
    function executeBondWithdrawal() external {
        BondWithdrawal memory w = _bw;
        if (w.amount1 == 0) revert IHoldfastVault.NoPendingBondWithdrawal();
        if (msg.sender != w.to) revert IHoldfastVault.OnlyCurator(msg.sender);
        if (IVaultSeatReads(VAULT).periodIndex() < w.readyPeriodIndex) {
            revert IHoldfastVault.BondWithdrawalNotReady(w.readyPeriodIndex);
        }

        uint256 bond = _bond1;
        uint256 pay1 = w.amount1 < bond ? w.amount1 : bond;
        if (!_cs.retired) {
            uint256 required = _requiredBond1;
            uint256 spare = bond > required ? bond - required : 0;
            if (pay1 > spare) pay1 = spare;
        }
        delete _bw;
        _bond1 = bond - pay1;
        IBookVault(VAULT).payFromBucket(FlowBucket.Bond, w.to, 0, pay1);
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.BondWithdrawn(w.to, pay1);
    }

    /// @inheritdoc IHoldfastCurator
    function claimCuratorFees() external {
        PairAmounts memory p = _vested;
        if (p.amount0 == 0 && p.amount1 == 0) revert IHoldfastVault.ZeroAmount();
        delete _vested;
        address to = curator;
        IBookVault(VAULT).payFromBucket(FlowBucket.CuratorPayable, to, p.amount0, p.amount1);
        // forge-lint: disable-next-line(reentrancy-events)
        emit IHoldfastVault.CuratorFeesClaimed(to, p.amount0, p.amount1);
    }

    // ─── Vault only ───────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastCurator
    /// @dev SPEC.md §7.2 rules 1-6 (the swap rules 7-8 are cut, ADR-035). The vault's own state and parameters are read from its
    ///      storage; the vault supplies the two prices it read itself.
    function authorizeRebalance(
        address caller,
        int24 lower,
        int24 upper,
        uint160 sqrtPriceX96,
        uint160 spotSqrtPriceX96
    ) external onlyVault {
        if (caller != curator) revert IHoldfastVault.OnlyCurator(caller);
        if (!_cs.active) revert IHoldfastVault.CuratorNotActive();
        IVaultSeatReads v = IVaultSeatReads(VAULT);
        // Slot 1 holds `state` at byte 20; slot 2 holds `periodEnd` in its low 8 bytes.
        // forge-lint: disable-start(unsafe-typecast)
        PeriodState state = PeriodState(uint8(uint256(v.extsload(bytes32(uint256(1)), 1)[0]) >> 160));
        uint64 end = uint64(uint256(v.extsload(bytes32(uint256(2)), 1)[0]));
        // A rebalance after the boundary but before the freeze would change what the freeze reads.
        // forge-lint: disable-next-line(block-timestamp)
        if (state != PeriodState.Open || block.timestamp >= end) {
            revert IHoldfastVault.InvalidState(PeriodState.Closing);
        }
        if (sqrtPriceX96 == 0) revert IHoldfastVault.OracleUnavailable();
        bytes32[] memory p = v.extsload(SLOT_PARAMS_WORD0, 2);
        uint256 deviation = PriceMath.deviationBps(spotSqrtPriceX96, sqrtPriceX96);
        if (deviation > uint16(uint256(p[0]) >> 200)) revert IHoldfastVault.SpotDeviationTooHigh(deviation);
        uint256 readyAt = uint256(lastRebalanceAt) + uint32(uint256(p[1]));
        // forge-lint: disable-end(unsafe-typecast)
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < readyAt) revert IHoldfastVault.RebalanceCooldownActive(readyAt);
        RangeLib.validateRange(lower, upper, v.tickSpacing(), _policy.minWidthTicks, _policy.maxWidthTicks);
        if (_policy.requireInRange) {
            int24 tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
            if (!RangeLib.containsTick(lower, upper, tick)) {
                revert IHoldfastVault.RangeExcludesOracleTick(tick, lower, upper);
            }
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        lastRebalanceAt = uint64(block.timestamp);
    }

    /// @inheritdoc IHoldfastCurator
    function recordSeed(
        uint256 requiredBond1
    ) external onlyVault {
        _open(requiredBond1);
    }

    /// @inheritdoc IHoldfastCurator
    function recordSettlement(
        SettlementRecord calldata r
    ) external onlyVault {
        // forge-lint: disable-next-line(missing-events-arithmetic)
        _bond1 -= r.coverBond1;
        _escrowQuote = r.feeQuote;
        _vested = PairAmounts(_vested.amount0 + r.vested0, _vested.amount1 + r.vested1);
        _cs.benchRedeployFailed = r.benchRedeployFailed;
        if (r.coverBond1 > 0) emit IHoldfastVault.BondSlashed(r.periodIndex, r.coverBond1);
        if (r.coverEscrowQuote > 0) emit IHoldfastVault.CuratorFeeClawedBack(r.periodIndex, r.coverEscrowQuote);
        if (r.vestQuote > 0) emit IHoldfastVault.CuratorFeeVested(r.periodIndex, r.vestQuote, r.vested0, r.vested1);
        if (r.feeQuote > 0) emit IHoldfastVault.CuratorFeeAccrued(r.periodIndex, r.feeQuote);
        _open(r.requiredBond1);
    }

    // ─── Internal ─────────────────────────────────────────────────────────────────────────────────

    /// @dev Captures the curator, `curatorActive` and `curatorLiable` for a period that opens needing `required` bond
    ///      (`ceil(minBondBps x A)`, SPEC.md §5.2, §8.9). A curator who retired before the first period opens is not active.
    function _open(
        uint256 required
    ) private {
        bool active = !_cs.retired && _bond1 >= required;
        // forge-lint: disable-next-line(missing-events-arithmetic)
        _requiredBond1 = required;
        if (active != _cs.active) emit IHoldfastVault.CuratorStatusChanged(curator, active);
        _cs.periodCurator = curator;
        _cs.active = active;
        _cs.liable = active;
    }
}
