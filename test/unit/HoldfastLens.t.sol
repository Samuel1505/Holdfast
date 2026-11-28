// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastCurator} from "src/HoldfastCurator.sol";
import {IExtsload} from "src/interfaces/IExtsload.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {
    BondInfo,
    BondWithdrawal,
    CuratorInfo,
    CuratorPolicy,
    CuratorState,
    FrozenPosition,
    FrozenQuantities,
    LedgerBuckets,
    PairAmounts,
    Params,
    PeriodRecord,
    ReferencePool,
    SettlementRecord
} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice A contract with the vault's storage order for every variable the lens reads, written by the compiler's own
///         packing. Decoding it with the lens, with a distinct value in every field, proves each byte offset in the lens.
///         The slot numbers are tied to the real vault by `HoldfastLensVaultTest` below.
contract LayoutMirror is IExtsload {
    // slots 0..4: Ownable2Step (2), then the period fields of `HoldfastVault` (slot 1 holds `_pendingOwner`, `state`, `periodIndex`)
    uint256 private _s0;
    uint256 private _s1;
    uint256 private _s2;
    uint256 private _s3;
    uint256 private _s4;
    LedgerBuckets private buckets_; // slots 5..12
    uint256[5] private _ledger; // slots 13..17
    Params private params_; // 18..20
    FrozenQuantities private frozen_; // 21..28
    mapping(uint64 => PeriodRecord) private records_; // 29
    ReferencePool private ref_; // 30

    address public token0 = address(0xA0);
    address public token1 = address(0xA1);

    /// @dev The curator contract the lens reads; settable so each test builds the book it needs with this mirror as its vault.
    address public curatorBook;

    function setBook(
        address b
    ) external {
        curatorBook = b;
    }

    /// @dev The running period the book dates a withdrawal with.
    function periodIndex() external pure returns (uint64) {
        return 3;
    }

    function owner() external pure returns (address) {
        return address(0);
    }

    /// @dev Acts as the vault toward the book: only the vault may call its recording functions.
    function callBook(
        bytes calldata data
    ) external {
        (bool ok, bytes memory ret) = curatorBook.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function setReference(
        ReferencePool memory r
    ) external {
        ref_ = r;
    }

    function setBuckets(
        LedgerBuckets memory b
    ) external {
        buckets_ = b;
    }

    function setParams(
        Params memory p
    ) external {
        params_ = p;
    }

    function setFrozen(
        FrozenQuantities memory f
    ) external {
        frozen_ = f;
    }

    function setRecord(
        uint64 i,
        PeriodRecord memory r
    ) external {
        records_[i] = r;
    }

    function extsload(
        bytes32 startSlot,
        uint256 nSlots
    ) external view returns (bytes32[] memory values) {
        values = new bytes32[](nSlots);
        for (uint256 i; i < nSlots; ++i) {
            bytes32 s = bytes32(uint256(startSlot) + i);
            bytes32 v;
            assembly ("memory-safe") {
                v := sload(s)
            }
            values[i] = v;
        }
    }
}

/// @notice The lens decodes every field of every struct view exactly as the compiler packed it.
contract HoldfastLensLayoutTest is Test {
    LayoutMirror internal mirror;
    HoldfastLens internal lens;

    function setUp() public {
        mirror = new LayoutMirror();
        lens = new HoldfastLens(address(mirror));
    }

    function test_params_everyFieldDecoded() public {
        Params memory p = Params({
            periodLength: 0x01020304,
            performanceFeeBps: 0x0506,
            seniorTargetBps: 0x0708,
            minJuniorBps: 0x090A,
            benchmarkBps: 0x0B0C,
            minBondBps: 0x0D0E,
            bondUnlockPeriods: 0x0F,
            bondCoverCapBps: 0x1011,
            maxOracleAge: 0x12131415,
            maxOracleOutage: 0x16171819,
            maxOracleDeviationBps: 0x1A1B,
            maxSwapBps: 0x1C1D,
            maxSwapSlippageBps: 0x1E1F,
            rebalanceCooldown: 0x20212223,
            minRangeWidthTicks: 0x242526,
            maxRangeWidthTicks: 0x272829,
            paramDelay: 0x2A2B2C2D,
            maxTvlQuote: 0x1234567890abcdef1234567890abcdef
        });
        mirror.setParams(p);
        Params memory got = lens.params();
        assertEq(abi.encode(got), abi.encode(p));
    }

    /// @dev A lens over a mirror whose curator contract is a real `HoldfastCurator` with `policy` and `curator`, the mirror being its vault.
    function _withBook(
        CuratorPolicy memory policy,
        address curator
    ) internal returns (HoldfastLens l) {
        mirror.setBook(address(new HoldfastCurator(address(mirror), curator, policy)));
        l = new HoldfastLens(address(mirror));
    }

    function test_policy_everyFieldDecoded() public {
        CuratorPolicy memory p = CuratorPolicy({
            minWidthTicks: 0x010203,
            maxWidthTicks: 0x040506,
            keeperHalfWidthTicks: 0x070809,
            keeperDelaySeconds: 0x0A0B0C0D,
            requireInRange: true
        });
        assertEq(abi.encode(_withBook(p, address(0xC0FFEE)).policy()), abi.encode(p));
    }

    function test_buckets_everyFieldDecoded() public {
        LedgerBuckets memory b;
        b.strategyIdle = PairAmounts(11, 12);
        b.benchmarkIdle = PairAmounts(21, 22);
        b.pendingDeposit[0] = PairAmounts(31, 32);
        b.pendingDeposit[1] = PairAmounts(41, 42);
        b.withdrawalPayout = PairAmounts(51, 52);
        b.curatorPayable = PairAmounts(61, 62);
        b.refund = PairAmounts(71, 72);
        b.bond1 = 81;
        mirror.setBuckets(b);
        assertEq(abi.encode(lens.buckets()), abi.encode(b));
    }

    function test_accountedBalance_sumsEveryBucketPerCurrency() public {
        LedgerBuckets memory b;
        b.strategyIdle = PairAmounts(1, 100);
        b.benchmarkIdle = PairAmounts(2, 200);
        b.pendingDeposit[0] = PairAmounts(4, 400);
        b.pendingDeposit[1] = PairAmounts(8, 800);
        b.withdrawalPayout = PairAmounts(16, 1600);
        b.curatorPayable = PairAmounts(32, 3200);
        b.refund = PairAmounts(64, 6400);
        b.bond1 = 10_000;
        mirror.setBuckets(b);
        assertEq(lens.accountedBalance(Currency.wrap(address(0xA0))), 127);
        assertEq(lens.accountedBalance(Currency.wrap(address(0xA1))), 12_700 + 10_000);
        assertEq(lens.accountedBalance(Currency.wrap(address(0xBEEF))), 0);
    }

    function test_frozenQuantities_everyFieldDecoded() public {
        FrozenQuantities memory f = FrozenQuantities({
            vault: FrozenPosition(-887_220, 887_220, 0x0102030405060708090a0b0c0d0e0f10, 0x11, 0x12),
            bench: FrozenPosition(-120, 60, 0x2102030405060708090a0b0c0d0e0f10, 0x21, 0x22),
            strategyIdle0: 0x31,
            strategyIdle1: 0x32,
            benchIdle0: 0x41,
            benchIdle1: 0x42,
            frozenPrice: uint160(bytes20(hex"5152535455565758595a5b5c5d5e5f6061626364")),
            frozenAt: 0x7172737475767778,
            periodIndex: 0x8182838485868788
        });
        mirror.setFrozen(f);
        assertEq(abi.encode(lens.frozenQuantities()), abi.encode(f));
    }

    function test_periodRecord_everyFieldDecoded_andIsPerIndex() public {
        PeriodRecord memory r = PeriodRecord({
            periodIndex: 0x0102030405060708,
            periodStart: 0x1112131415161718,
            settledAt: 0x2122232425262728,
            curatorLiable: true,
            degraded: true,
            sqrtPriceX96: uint160(bytes20(hex"3132333435363738393a3b3c3d3e3f4041424344")),
            v0Quote: 41,
            v1Quote: 42,
            b0Quote: 43,
            b1Quote: 44,
            gradeQuote: -45,
            feeQuote: 46,
            coverEscrowQuote: 47,
            coverBondQuote: 48,
            stableQuote: 49,
            activeQuote: 50,
            escrowQuote: 51,
            inRangeSeconds: 0x5152535455565758,
            rebalanceCount: 0x61626364
        });
        mirror.setRecord(7, r);
        assertEq(abi.encode(lens.periodRecord(7)), abi.encode(r));
        assertEq(lens.periodRecord(8).periodIndex, 0, "another index is untouched");
    }

    function test_bondInfo_everyFieldDecoded() public {
        CuratorPolicy memory pol;
        HoldfastLens l = _withBook(pol, address(0xC0FFEE));
        Params memory p;
        p.bondUnlockPeriods = 0x0F;
        mirror.setParams(p);
        vm.store(mirror.curatorBook(), bytes32(uint256(5)), bytes32(uint256(500))); // the book's `_bond1`
        mirror.callBook(abi.encodeCall(HoldfastCurator.recordSeed, (99)));
        HoldfastCurator book = HoldfastCurator(mirror.curatorBook());
        vm.prank(address(0xC0FFEE));
        book.requestBondWithdrawal(7);
        BondInfo memory got = l.bondInfo();
        assertEq(got.bond1, 500);
        assertEq(got.pendingWithdrawal1, 7);
        assertEq(
            got.withdrawalReadyPeriodIndex, 3 + 0x0F, "periodIndex 3 plus the unlock period read from the params slot"
        );
        assertEq(got.requiredBond1, 99);
    }

    function test_curatorInfo_everyFieldDecoded() public {
        CuratorPolicy memory pol;
        address c = address(0xC0FFEE);
        HoldfastLens l = _withBook(pol, c);
        vm.store(mirror.curatorBook(), bytes32(uint256(5)), bytes32(uint256(500))); // the book's `_bond1`
        mirror.callBook(
            abi.encodeCall(
                HoldfastCurator.recordSettlement,
                (SettlementRecord({
                        periodIndex: 0,
                        coverBond1: 0,
                        coverEscrowQuote: 0,
                        vestQuote: 0,
                        feeQuote: 51,
                        vested0: 61,
                        vested1: 62,
                        requiredBond1: 99,
                        benchRedeployFailed: false
                    }))
            )
        );
        CuratorInfo memory got = l.curatorInfo();
        assertEq(got.curator, c);
        assertTrue(got.active);
        assertFalse(got.retired);
        assertTrue(got.liableThisPeriod);
        assertEq(got.payable0, 61);
        assertEq(got.payable1, 62);
        assertEq(got.escrowQuote, 51);

        HoldfastCurator book = HoldfastCurator(mirror.curatorBook());
        vm.prank(c);
        book.retire();
        got = l.curatorInfo();
        assertFalse(got.active, "retired is inactive at once");
        assertTrue(got.retired);
        assertTrue(got.liableThisPeriod, "ADR-010: liability is fixed at period open");
    }

    function test_referencePoolKey_decodedAndEmptyWhenUnset() public {
        assertEq(lens.referencePoolKey().tickSpacing, 0);
        mirror.setReference(ReferencePool({hooks: address(0xABCD), fee: 0x0a0b0c, tickSpacing: 10}));
        PoolKey memory k = lens.referencePoolKey();
        assertEq(address(k.hooks), address(0xABCD));
        assertEq(k.fee, 0x0a0b0c);
        assertEq(k.tickSpacing, 10);
        assertEq(Currency.unwrap(k.currency0), address(0xA0));
        assertEq(Currency.unwrap(k.currency1), address(0xA1));
    }

    function test_constructor_zeroVault_reverts() public {
        vm.expectRevert(HoldfastLens.ZeroVault.selector);
        new HoldfastLens(address(0));
    }
}

/// @notice The slot constants in the lens point at the real vault's variables.
contract HoldfastLensVaultTest is HoldfastFixture {
    function test_slots_matchTheRealVault() public {
        // Non-default values so that a wrong slot cannot pass by reading a neighbour.
        _deployManagerAndTokens(18, 18);
        Params memory p = _defaultParams(18);
        p.periodLength = 4321;
        p.performanceFeeBps = 1234;
        p.seniorTargetBps = 777;
        p.minJuniorBps = 2500;
        p.benchmarkBps = 25;
        p.minBondBps = 321;
        p.bondUnlockPeriods = 3;
        p.bondCoverCapBps = 9000;
        p.maxOracleAge = 3601;
        p.maxOracleOutage = 90_000;
        p.maxOracleDeviationBps = 60;
        p.maxSwapBps = 4000;
        p.maxSwapSlippageBps = 31;
        p.rebalanceCooldown = 901;
        p.minRangeWidthTicks = 180;
        p.maxRangeWidthTicks = 4200;
        p.paramDelay = 7;
        p.maxTvlQuote = 999_999e18;
        CuratorPolicy memory pol = CuratorPolicy({
            minWidthTicks: 180,
            maxWidthTicks: 4140,
            keeperHalfWidthTicks: 660,
            keeperDelaySeconds: 1234,
            requireInRange: true
        });
        _wire(0, p, pol, 1);
        assertEq(abi.encode(lens.params()), abi.encode(p), "params slot");
        assertEq(abi.encode(lens.policy()), abi.encode(pol), "policy slot");

        _initializePool(0);
        _seed(1000e18, 1000e18);

        // Frozen quantities: the freeze event and the decoded slots agree.
        _warpToPeriodEnd();
        _syncOracleToSpot(); // after the warp: this period is longer than `maxOracleAge`
        PeriodRecord memory r = _settle();
        PeriodRecord memory stored = lens.periodRecord(0);
        assertEq(abi.encode(stored), abi.encode(r), "record slot");

        FrozenQuantities memory f = lens.frozenQuantities();
        assertEq(f.periodIndex, 0, "frozen slot: period index");
        assertEq(f.frozenPrice, _spot(), "frozen slot: price");
        assertEq(f.frozenAt, uint64(block.timestamp), "frozen slot: time");
        assertGt(f.vault.liquidity, 0, "frozen slot: vault liquidity");
        assertGt(f.bench.liquidity, 0, "frozen slot: bench liquidity");

        // The M4 slots: bond, requirement, curator state and (unset) reference pool read from the real vault.
        assertApproxEqAbs(
            lens.bondInfo().requiredBond1,
            64.2e18,
            1e18,
            "requirement slot: 3.21% (this test's minBondBps) of about 2000"
        );
        assertEq(lens.curatorInfo().curator, curator, "curator slot");
        assertFalse(lens.curatorInfo().active, "no bond posted, so the seat is inactive");
        assertEq(lens.referencePoolKey().tickSpacing, 0, "reference pool slot (none configured)");

        // Buckets: every currency's buckets sum to the PoolManager balance (I-01).
        _assertLedgerReconciles();
        LedgerBuckets memory b = lens.buckets();
        assertEq(b.bond1, 0);
    }
}
