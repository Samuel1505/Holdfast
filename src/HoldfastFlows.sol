// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {EpochMath} from "./libraries/EpochMath.sol";
import {PriceMath} from "./libraries/PriceMath.sol";
import {Waterfall} from "./libraries/Waterfall.sol";
import {EpochOutput, FlowBucket, IHoldfastFlows} from "./interfaces/IHoldfastFlows.sol";
import {ITrancheToken} from "./interfaces/ITrancheToken.sol";
import {PeriodState, Tranche, UserEpochPosition} from "./types/HoldfastTypes.sol";
import {TrancheToken} from "./tokens/TrancheToken.sol";

/// @dev The part of the vault this book calls.
interface IFlowsVault {
    function periodIndex() external view returns (uint64);
    function state() external view returns (PeriodState);
    function extsload(
        bytes32 startSlot,
        uint256 nSlots
    ) external view returns (bytes32[] memory values);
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

/// @title HoldfastFlows
/// @notice Epoch book of deposits and withdrawals, and minter of both tranche tokens (ADR-035; SPEC.md §6, §8.4-§8.6;
///         ACCOUNTING.md §6, §8). It holds no assets: request tokens are ERC-6909 claims in the vault, and the only thing
///         it holds are tranche shares (escrowed for withdrawal, or minted at settlement and not yet claimed). Every
///         call that changes the vault's accounting is vault-only and happens inside `settlePeriod`.
/// @dev Shares minted at a settlement are minted to this contract and handed out at `claim`, so the supply used to price the
///      next epoch includes shares nobody has claimed yet. Shares escrowed for withdrawal stay in the supply until the
///      settlement burns them. Cut for the demo build (ADR-035): no `maxTvlQuote`, no minimum request size, requests only
///      while the period is `Open` (the restrictive reading of SPEC.md §6.1), no degraded-settlement path.
contract HoldfastFlows is IHoldfastFlows {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// @dev One (epoch, tranche): the aggregate of the requests and what the settlement decided.
    struct EpochTranche {
        // requested deposit, raw units
        uint128 dep0;
        uint128 dep1;
        // shares escrowed for withdrawal, 18 decimals
        uint128 withdrawShares;
        // tokens set aside for this tranche's withdrawers, raw units
        uint128 pay0;
        uint128 pay1;
        bool settled;
        // accepted share of the requested deposit, 1e18 = all
        uint256 fillRatioE18;
        // value of the requested deposit at `price`, quote units
        uint256 depositValueQuote;
        // value paid to this tranche's withdrawers, quote units
        uint256 withdrawValueQuote;
        // shares minted for the accepted part of the deposit
        uint256 sharesMinted;
        uint160 price;
    }

    /// @notice The vault. Immutable.
    /// @inheritdoc IHoldfastFlows
    address public immutable vault;
    /// @inheritdoc IHoldfastFlows
    address public immutable stableToken;
    /// @inheritdoc IHoldfastFlows
    address public immutable activeToken;
    /// @dev Virtual shares of the price formula (ADR-026).
    uint256 private immutable VIRTUAL_SHARES;

    mapping(uint64 epoch => mapping(Tranche tranche => EpochTranche)) private _epochs;
    mapping(uint64 epoch => mapping(Tranche tranche => mapping(address user => UserEpochPosition))) private _users;

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault(msg.sender);
        _;
    }

    /// @param vault_ The vault this book serves: deployed after this book, at this address (ADR-035).
    /// @param quoteToken The quote currency (token1), whose decimals fix the virtual shares (ADR-026).
    constructor(
        address vault_,
        address quoteToken
    ) {
        if (vault_ == address(0)) revert ZeroAddress();
        vault = vault_;
        VIRTUAL_SHARES = EpochMath.virtualSharesFor(EpochMath.offsetFor(IERC20Metadata(quoteToken).decimals()));
        stableToken = address(new TrancheToken("Holdfast StableLP", "hfSTABLE", address(this)));
        activeToken = address(new TrancheToken("Holdfast ActiveLP", "hfACTIVE", address(this)));
    }

    // ─── User surface ─────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastFlows
    /// @dev Reverts `RequestsClosed` unless the period is `Open`, `ZeroAmount`, and the vault's `UnexpectedAmountSettled`
    ///      for a fee-on-transfer token. Access: anyone.
    function requestDeposit(
        Tranche tranche,
        uint256 amount0,
        uint256 amount1
    ) external returns (uint64 epoch) {
        if (amount0 == 0 && amount1 == 0) revert ZeroAmount();
        epoch = _openEpoch();
        EpochTranche storage e = _epochs[epoch][tranche];
        UserEpochPosition storage u = _users[epoch][tranche][msg.sender];
        e.dep0 += amount0.toUint128();
        e.dep1 += amount1.toUint128();
        u.depositAmount0 += amount0;
        u.depositAmount1 += amount1;
        IFlowsVault(vault).pullDeposit(msg.sender, _bucketOf(tranche), amount0, amount1);
        // forge-lint: disable-next-line(reentrancy-events)
        emit DepositRequested(epoch, tranche, msg.sender, amount0, amount1);
    }

    /// @inheritdoc IHoldfastFlows
    /// @dev Reverts `EpochAlreadySettled` and `NothingToClaim`. Access: the depositor.
    function cancelDeposit(
        uint64 epoch,
        Tranche tranche
    ) external {
        EpochTranche storage e = _epochs[epoch][tranche];
        if (e.settled) revert EpochAlreadySettled(epoch);
        UserEpochPosition memory u = _users[epoch][tranche][msg.sender];
        if (u.depositAmount0 == 0 && u.depositAmount1 == 0) revert NothingToClaim(epoch, tranche);
        e.dep0 -= u.depositAmount0.toUint128();
        e.dep1 -= u.depositAmount1.toUint128();
        _users[epoch][tranche][msg.sender].depositAmount0 = 0;
        _users[epoch][tranche][msg.sender].depositAmount1 = 0;
        IFlowsVault(vault).payFromBucket(_bucketOf(tranche), msg.sender, u.depositAmount0, u.depositAmount1);
        // forge-lint: disable-next-line(reentrancy-events)
        emit DepositCancelled(epoch, tranche, msg.sender, u.depositAmount0, u.depositAmount1);
    }

    /// @inheritdoc IHoldfastFlows
    /// @dev Reverts `RequestsClosed` unless the period is `Open`, and `ZeroAmount`. Access: a share holder.
    function requestWithdraw(
        Tranche tranche,
        uint256 shares
    ) external returns (uint64 epoch) {
        if (shares == 0) revert ZeroAmount();
        epoch = _openEpoch();
        _epochs[epoch][tranche].withdrawShares += shares.toUint128();
        _users[epoch][tranche][msg.sender].withdrawShares += shares;
        IERC20(tokenOf(tranche)).safeTransferFrom(msg.sender, address(this), shares);
        emit WithdrawRequested(epoch, tranche, msg.sender, shares);
    }

    /// @inheritdoc IHoldfastFlows
    /// @dev Reverts `EpochAlreadySettled` and `NothingToClaim`. Access: the withdrawer.
    function cancelWithdraw(
        uint64 epoch,
        Tranche tranche
    ) external {
        EpochTranche storage e = _epochs[epoch][tranche];
        if (e.settled) revert EpochAlreadySettled(epoch);
        uint256 shares = _users[epoch][tranche][msg.sender].withdrawShares;
        if (shares == 0) revert NothingToClaim(epoch, tranche);
        e.withdrawShares -= shares.toUint128();
        _users[epoch][tranche][msg.sender].withdrawShares = 0;
        IERC20(tokenOf(tranche)).safeTransfer(msg.sender, shares);
        emit WithdrawCancelled(epoch, tranche, msg.sender, shares);
    }

    /// @inheritdoc IHoldfastFlows
    /// @dev Reverts `EpochNotSettled` and `NothingToClaim`. Every amount rounds down (ACCOUNTING.md §9.1): dust stays in the
    ///      vault's buckets or in this contract's share balance. Access: the requester.
    function claim(
        uint64 epoch,
        Tranche tranche
    ) external {
        EpochTranche storage e = _epochs[epoch][tranche];
        if (!e.settled) revert EpochNotSettled(epoch);
        UserEpochPosition memory u = _users[epoch][tranche][msg.sender];
        if (u.depositAmount0 == 0 && u.depositAmount1 == 0 && u.withdrawShares == 0) {
            revert NothingToClaim(epoch, tranche);
        }
        delete _users[epoch][tranche][msg.sender];

        uint256 shares;
        uint256 refund0;
        uint256 refund1;
        uint256 payout0;
        uint256 payout1;
        if (u.depositAmount0 != 0 || u.depositAmount1 != 0) {
            uint256 userValue = PriceMath.valueInQuote(u.depositAmount0, u.depositAmount1, e.price);
            shares = e.depositValueQuote == 0 ? 0 : EpochMath.proRata(e.sharesMinted, userValue, e.depositValueQuote);
            refund0 = EpochMath.refundAmount(u.depositAmount0, e.fillRatioE18);
            refund1 = EpochMath.refundAmount(u.depositAmount1, e.fillRatioE18);
        }
        if (u.withdrawShares != 0) {
            payout0 = EpochMath.proRata(e.pay0, u.withdrawShares, e.withdrawShares);
            payout1 = EpochMath.proRata(e.pay1, u.withdrawShares, e.withdrawShares);
        }
        // forge-lint: disable-next-line(reentrancy-events,uninitialized-local)
        emit Claimed(epoch, tranche, msg.sender, shares, refund0, refund1, payout0, payout1);
        if (shares != 0) IERC20(tokenOf(tranche)).safeTransfer(msg.sender, shares);
        if (refund0 != 0 || refund1 != 0) {
            IFlowsVault(vault).payFromBucket(FlowBucket.Refund, msg.sender, refund0, refund1);
        }
        if (payout0 != 0 || payout1 != 0) {
            IFlowsVault(vault).payFromBucket(FlowBucket.Withdrawal, msg.sender, payout0, payout1);
        }
    }

    // ─── Vault surface ────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastFlows
    /// @custom:access Vault only
    function mintSeed(
        address to,
        uint256 shares
    ) external onlyVault {
        ITrancheToken(activeToken).mint(to, shares);
    }

    /// @inheritdoc IHoldfastFlows
    /// @dev ACCOUNTING.md §6.2 (waterfall), §8.1-§8.3 (share pricing, fill, outflow). Order, fixed by SPEC.md §8.4-§8.6:
    ///      waterfall; withdrawals priced and burned at the post-waterfall claim and supply; then deposits priced at the
    ///      post-outflow claim and supply, ActiveLP first, StableLP up to the `minJuniorBps` cap. Never reverts for an empty
    ///      or wiped tranche (SPEC.md §8.6). The returned `stableQuote` is S after all of it; J is the vault's residual.
    /// @custom:access Vault only
    function settleEpoch(
        uint160 sqrtPriceX96,
        uint256 d1Quote,
        uint256 vestQuote,
        uint256 poolQuote
    ) external onlyVault returns (EpochOutput memory out) {
        // Vault storage (`forge inspect HoldfastVault storage-layout`): slot 1 holds `periodIndex` at byte 21, slot 2 `periodStart`
        // at byte 21, slots 13 and 14 hold `S` and `J`, slot 18 holds `seniorTargetBps` at byte 6 and `minJuniorBps` at byte 8.
        IFlowsVault v = IFlowsVault(vault);
        uint64 epoch = v.periodIndex();
        bytes32[] memory led = v.extsload(bytes32(uint256(13)), 2);
        uint256 params = uint256(v.extsload(bytes32(uint256(18)), 1)[0]);
        uint256 periodStart = uint64(uint256(v.extsload(bytes32(uint256(2)), 1)[0]) >> 168);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint16 seniorTargetBps = uint16(params >> 48);
        (uint256 s, uint256 j) = Waterfall.allocate(
            d1Quote, uint256(led[0]), uint256(led[1]), seniorTargetBps, block.timestamp - periodStart
        );
        // `minJuniorBps` is read below.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 minJuniorBps = uint16(params >> 64);

        EpochTranche storage es = _epochs[epoch][Tranche.Stable];
        EpochTranche storage ea = _epochs[epoch][Tranche.Active];
        es.settled = true;
        ea.settled = true;
        es.price = sqrtPriceX96;
        ea.price = sqrtPriceX96;

        // Withdrawals leave at the post-waterfall price.
        uint256 supplyS = IERC20(stableToken).totalSupply();
        uint256 supplyJ = IERC20(activeToken).totalSupply();
        uint256 outS = _priceWithdrawals(es, stableToken, s, supplyS);
        uint256 outJ = _priceWithdrawals(ea, activeToken, j, supplyJ);
        s -= outS;
        j -= outJ;
        supplyS -= es.withdrawShares;
        supplyJ -= ea.withdrawShares;
        out.withdrawQuote = outS + outJ;
        out.outflowFractionE18 = EpochMath.outflowFraction(vestQuote + out.withdrawQuote, poolQuote);

        // Deposits enter at the post-outflow price; ActiveLP first, so StableLP's cap sees the new junior capital.
        uint256 depS = PriceMath.valueInQuote(es.dep0, es.dep1, sqrtPriceX96);
        uint256 depJ = PriceMath.valueInQuote(ea.dep0, ea.dep1, sqrtPriceX96);
        uint256 filledS;
        (filledS, out.fillRatioE18) = EpochMath.fillStable(depS, s, j, depJ, minJuniorBps);
        es.depositValueQuote = depS;
        ea.depositValueQuote = depJ;
        es.fillRatioE18 = out.fillRatioE18;
        ea.fillRatioE18 = EpochMath.FRACTION_SCALE;
        es.sharesMinted = EpochMath.sharesFor(filledS, s, supplyS, VIRTUAL_SHARES);
        ea.sharesMinted = EpochMath.sharesFor(depJ, j, supplyJ, VIRTUAL_SHARES);
        if (es.sharesMinted != 0) ITrancheToken(stableToken).mint(address(this), es.sharesMinted);
        if (ea.sharesMinted != 0) ITrancheToken(activeToken).mint(address(this), ea.sharesMinted);
        out.stableQuote = s + filledS;

        // forge-lint: disable-next-line(reentrancy-events)
        emit EpochSettled(epoch, out.withdrawQuote, out.fillRatioE18, out.stableQuote, es.sharesMinted, ea.sharesMinted);
    }

    /// @inheritdoc IHoldfastFlows
    /// @dev Splits the tokens between the two tranches' withdrawers by the value each was paid. The tranche with no
    ///      withdrawals gets nothing; any rounding dust goes to StableLP's withdrawers, which are paid last.
    /// @custom:access Vault only
    function recordPayout(
        uint64 epoch,
        uint256 payout0,
        uint256 payout1
    ) external onlyVault {
        EpochTranche storage es = _epochs[epoch][Tranche.Stable];
        EpochTranche storage ea = _epochs[epoch][Tranche.Active];
        uint256 total = es.withdrawValueQuote + ea.withdrawValueQuote;
        if (total == 0) return;
        uint256 a0 = EpochMath.proRata(payout0, ea.withdrawValueQuote, total);
        uint256 a1 = EpochMath.proRata(payout1, ea.withdrawValueQuote, total);
        ea.pay0 = a0.toUint128();
        ea.pay1 = a1.toUint128();
        es.pay0 = (payout0 - a0).toUint128();
        es.pay1 = (payout1 - a1).toUint128();
    }

    // ─── Views ────────────────────────────────────────────────────────────────────────────────────

    /// @inheritdoc IHoldfastFlows
    function tokenOf(
        Tranche tranche
    ) public view returns (address) {
        return tranche == Tranche.Stable ? stableToken : activeToken;
    }

    /// @notice A user's open request in one (epoch, tranche).
    function positionOf(
        uint64 epoch,
        Tranche tranche,
        address user
    ) external view returns (UserEpochPosition memory) {
        return _users[epoch][tranche][user];
    }

    /// @notice The aggregate of one (epoch, tranche).
    function epochOf(
        uint64 epoch,
        Tranche tranche
    ) external view returns (EpochTranche memory) {
        return _epochs[epoch][tranche];
    }

    // ─── Internal ─────────────────────────────────────────────────────────────────────────────────

    /// @dev The epoch new requests join: the running period, which must be `Open`.
    function _openEpoch() private view returns (uint64) {
        if (IFlowsVault(vault).state() != PeriodState.Open) revert RequestsClosed();
        return IFlowsVault(vault).periodIndex();
    }

    function _bucketOf(
        Tranche tranche
    ) private pure returns (FlowBucket) {
        return tranche == Tranche.Stable ? FlowBucket.PendingStable : FlowBucket.PendingActive;
    }

    /// @dev Prices the escrowed shares of one tranche at its post-waterfall claim, burns them and records the value.
    function _priceWithdrawals(
        EpochTranche storage e,
        address token,
        uint256 claimQuote,
        uint256 supply
    ) private returns (uint256 valueQuote) {
        uint256 shares = e.withdrawShares;
        if (shares == 0) return 0;
        valueQuote = EpochMath.valueFor(shares, claimQuote, supply, VIRTUAL_SHARES);
        e.withdrawValueQuote = valueQuote;
        ITrancheToken(token).burn(shares);
    }
}
