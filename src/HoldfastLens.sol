// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IExtsload} from "./interfaces/IExtsload.sol";
import {IHoldfastCurator} from "./interfaces/IHoldfastCurator.sol";
import {IHoldfastLens} from "./interfaces/IHoldfastLens.sol";
import {
    BondInfo,
    BondWithdrawal,
    CuratorState,
    CuratorInfo,
    CuratorPolicy,
    FrozenPosition,
    FrozenQuantities,
    LedgerBuckets,
    PairAmounts,
    Params,
    PeriodRecord
} from "./types/HoldfastTypes.sol";

/// @dev The two immutables of the vault the lens needs.
interface IVaultTokens {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function curatorBook() external view returns (address);
}

/// @title HoldfastLens
/// @notice Decodes the vault's struct views from raw storage (ADR-031a). Stateless; holds no assets; a wrong decode
///         can only misreport, never move value.
/// @dev The slot constants and the byte offsets inside each packed slot mirror `forge inspect HoldfastVault
///      storage-layout`. They are pinned by `test/unit/HoldfastLens.t.sol`, which compares every decoded field with the
///      value the vault wrote. Any change to the vault's storage order or to a struct in `HoldfastTypes` must update
///      this file and that test in the same change.
contract HoldfastLens is IHoldfastLens {
    /// @notice The vault whose storage is decoded.
    IExtsload public immutable VAULT;

    /// @notice The lens was constructed with the zero address.
    error ZeroVault();

    /// @dev token0 and token1 of the vault's pool, read once at construction.
    address private immutable TOKEN0;
    address private immutable TOKEN1;
    /// @dev The vault's curator contract (ADR-034), which holds the seat, the policy and the books; read through its getters.
    IHoldfastCurator private immutable BOOK;

    /// @dev First slot of `LedgerBuckets _buckets` (8 slots).
    uint256 private constant SLOT_BUCKETS = 5;
    /// @dev First slot of `Params _params` (3 slots).
    uint256 private constant SLOT_PARAMS = 18;
    /// @dev First slot of `FrozenQuantities _frozen` (8 slots).
    uint256 private constant SLOT_FROZEN = 21;
    /// @dev Slot of `mapping(uint64 => PeriodRecord) _records` (14 slots per record).
    uint256 private constant SLOT_RECORDS = 29;
    /// @dev Slot of `LedgerState _ledger` (5 slots: S, J, E, V0, B0).
    uint256 private constant SLOT_LEDGER = 13;
    /// @dev Slot of `ReferencePool _ref`.
    uint256 private constant SLOT_REFERENCE = 30;

    /// @param vault_ The vault to read.
    constructor(
        address vault_
    ) {
        if (vault_ == address(0)) revert ZeroVault();
        VAULT = IExtsload(vault_);
        TOKEN0 = IVaultTokens(vault_).token0();
        TOKEN1 = IVaultTokens(vault_).token1();
        BOOK = IHoldfastCurator(IVaultTokens(vault_).curatorBook());
    }

    /// @inheritdoc IHoldfastLens
    function accountedBalance(
        Currency currency
    ) external view returns (uint256 amount) {
        address token = Currency.unwrap(currency);
        if (token != TOKEN0 && token != TOKEN1) return 0;
        bytes32[] memory w = VAULT.extsload(bytes32(SLOT_BUCKETS), 8);
        // Offset of the currency inside each pair: token0 in the low half, token1 in the high half.
        uint256 off = token == TOKEN0 ? 0 : 16;
        // strategyIdle, benchmarkIdle, pendingDeposit[0..1], withdrawalPayout, curatorPayable, refund
        for (uint256 i; i < 7; ++i) {
            amount += _f(w[i], off, 16);
        }
        if (token == TOKEN1) amount += uint256(w[7]); // bond1
    }

    /// @inheritdoc IHoldfastLens
    function params() external view returns (Params memory p) {
        bytes32[] memory w = VAULT.extsload(bytes32(SLOT_PARAMS), 3);
        // forge-lint: disable-start(unsafe-typecast)
        p.periodLength = uint32(_f(w[0], 0, 4));
        p.performanceFeeBps = uint16(_f(w[0], 4, 2));
        p.seniorTargetBps = uint16(_f(w[0], 6, 2));
        p.minJuniorBps = uint16(_f(w[0], 8, 2));
        p.benchmarkBps = uint16(_f(w[0], 10, 2));
        p.minBondBps = uint16(_f(w[0], 12, 2));
        p.bondUnlockPeriods = uint8(_f(w[0], 14, 1));
        p.bondCoverCapBps = uint16(_f(w[0], 15, 2));
        p.maxOracleAge = uint32(_f(w[0], 17, 4));
        p.maxOracleOutage = uint32(_f(w[0], 21, 4));
        p.maxOracleDeviationBps = uint16(_f(w[0], 25, 2));
        p.maxSwapBps = uint16(_f(w[0], 27, 2));
        p.maxSwapSlippageBps = uint16(_f(w[0], 29, 2));
        p.rebalanceCooldown = uint32(_f(w[1], 0, 4));
        p.minRangeWidthTicks = uint24(_f(w[1], 4, 3));
        p.maxRangeWidthTicks = uint24(_f(w[1], 7, 3));
        p.paramDelay = uint32(_f(w[1], 10, 4));
        // forge-lint: disable-end(unsafe-typecast)
        p.maxTvlQuote = uint256(w[2]);
    }

    /// @inheritdoc IHoldfastLens
    function policy() external view returns (CuratorPolicy memory) {
        return BOOK.policy();
    }

    /// @inheritdoc IHoldfastLens
    function buckets() external view returns (LedgerBuckets memory b) {
        bytes32[] memory w = VAULT.extsload(bytes32(SLOT_BUCKETS), 8);
        b.strategyIdle = _pair(w[0]);
        b.benchmarkIdle = _pair(w[1]);
        b.pendingDeposit[0] = _pair(w[2]);
        b.pendingDeposit[1] = _pair(w[3]);
        b.withdrawalPayout = _pair(w[4]);
        b.curatorPayable = _pair(w[5]);
        b.refund = _pair(w[6]);
        b.bond1 = uint256(w[7]);
    }

    /// @inheritdoc IHoldfastLens
    function bondInfo() external view returns (BondInfo memory b) {
        // forge-lint: disable-next-line(unused-return)
        (,, BondWithdrawal memory w, uint256 required, uint256 bond1,,) = BOOK.snapshot();
        b.bond1 = bond1;
        b.withdrawalReadyPeriodIndex = w.readyPeriodIndex;
        b.pendingWithdrawal1 = w.amount1;
        b.requiredBond1 = required;
    }

    /// @inheritdoc IHoldfastLens
    function curatorInfo() external view returns (CuratorInfo memory c) {
        // forge-lint: disable-next-line(unused-return)
        (address curator, CuratorState memory cs,,,, uint256 escrow, PairAmounts memory vested) = BOOK.snapshot();
        c.curator = curator;
        c.active = cs.active;
        c.retired = cs.retired;
        c.liableThisPeriod = cs.liable;
        c.lastRebalanceAt = cs.lastRebalanceAt;
        c.payable0 = vested.amount0; // the curator's own vested balance (the book's, I-13)
        c.payable1 = vested.amount1;
        c.escrowQuote = escrow;
    }

    /// @inheritdoc IHoldfastLens
    function ledger()
        external
        view
        returns (uint256 stableQuote, uint256 activeQuote, uint256 escrowQuote, uint256 v0Quote, uint256 b0Quote)
    {
        bytes32[] memory w = VAULT.extsload(bytes32(SLOT_LEDGER), 5);
        return (uint256(w[0]), uint256(w[1]), uint256(w[2]), uint256(w[3]), uint256(w[4]));
    }

    /// @inheritdoc IHoldfastLens
    function currentPeriod() external view returns (uint64 index, uint64 start, uint64 end) {
        bytes32[] memory w = VAULT.extsload(bytes32(uint256(1)), 2);
        // forge-lint: disable-start(unsafe-typecast)
        return (uint64(_f(w[0], 21, 8)), uint64(_f(w[1], 21, 8)), uint64(_f(w[1], 0, 8)));
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @inheritdoc IHoldfastLens
    function referencePoolKey() external view returns (PoolKey memory k) {
        bytes32 w = _slot(bytes32(SLOT_REFERENCE));
        // forge-lint: disable-start(unsafe-typecast)
        int24 spacing = int24(uint24(_f(w, 23, 3)));
        if (spacing == 0) return k;
        k.currency0 = Currency.wrap(TOKEN0);
        k.currency1 = Currency.wrap(TOKEN1);
        k.hooks = IHooks(address(uint160(_f(w, 0, 20))));
        k.fee = uint24(_f(w, 20, 3));
        k.tickSpacing = spacing;
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @inheritdoc IHoldfastLens
    function frozenQuantities() external view returns (FrozenQuantities memory f) {
        bytes32[] memory w = VAULT.extsload(bytes32(SLOT_FROZEN), 8);
        f.vault = _position(w[0], w[1]);
        f.bench = _position(w[2], w[3]);
        // forge-lint: disable-start(unsafe-typecast)
        f.strategyIdle0 = uint128(_f(w[4], 0, 16));
        f.strategyIdle1 = uint128(_f(w[4], 16, 16));
        f.benchIdle0 = uint128(_f(w[5], 0, 16));
        f.benchIdle1 = uint128(_f(w[5], 16, 16));
        f.frozenPrice = uint160(_f(w[6], 0, 20));
        f.frozenAt = uint64(_f(w[6], 20, 8));
        f.periodIndex = uint64(_f(w[7], 0, 8));
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @inheritdoc IHoldfastLens
    function periodRecord(
        uint64 index
    ) external view returns (PeriodRecord memory r) {
        bytes32[] memory w = VAULT.extsload(keccak256(abi.encode(index, SLOT_RECORDS)), 14);
        // forge-lint: disable-start(unsafe-typecast)
        r.periodIndex = uint64(_f(w[0], 0, 8));
        r.periodStart = uint64(_f(w[0], 8, 8));
        r.settledAt = uint64(_f(w[0], 16, 8));
        r.curatorLiable = _f(w[0], 24, 1) != 0;
        r.degraded = _f(w[0], 25, 1) != 0;
        r.sqrtPriceX96 = uint160(uint256(w[1]));
        r.v0Quote = uint256(w[2]);
        r.v1Quote = uint256(w[3]);
        r.b0Quote = uint256(w[4]);
        r.b1Quote = uint256(w[5]);
        r.gradeQuote = int256(uint256(w[6]));
        r.feeQuote = uint256(w[7]);
        r.coverEscrowQuote = uint256(w[8]);
        r.coverBondQuote = uint256(w[9]);
        r.stableQuote = uint256(w[10]);
        r.activeQuote = uint256(w[11]);
        r.escrowQuote = uint256(w[12]);
        r.inRangeSeconds = uint64(_f(w[13], 0, 8));
        r.rebalanceCount = uint32(_f(w[13], 8, 4));
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @dev One slot of the vault, through the bulk read.
    function _slot(
        bytes32 slot
    ) private view returns (bytes32) {
        return VAULT.extsload(slot, 1)[0];
    }

    /// @dev `size` bytes of `word` starting `offset` bytes from its low end (Solidity's packing order).
    function _f(
        bytes32 word,
        uint256 offset,
        uint256 size
    ) private pure returns (uint256) {
        return (uint256(word) >> (offset * 8)) & ((uint256(1) << (size * 8)) - 1);
    }

    function _pair(
        bytes32 word
    ) private pure returns (PairAmounts memory) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return PairAmounts(uint128(_f(word, 0, 16)), uint128(_f(word, 16, 16)));
    }

    function _position(
        bytes32 w0,
        bytes32 w1
    ) private pure returns (FrozenPosition memory p) {
        // forge-lint: disable-start(unsafe-typecast)
        p.lower = int24(uint24(_f(w0, 0, 3)));
        p.upper = int24(uint24(_f(w0, 3, 3)));
        p.liquidity = uint128(_f(w0, 6, 16));
        p.fees0 = uint128(_f(w1, 0, 16));
        p.fees1 = uint128(_f(w1, 16, 16));
        // forge-lint: disable-end(unsafe-typecast)
    }
}
