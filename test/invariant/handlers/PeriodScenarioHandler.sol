// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {HoldfastCurator} from "src/HoldfastCurator.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {LedgerBuckets, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {MockERC20Decimals} from "../../utils/MockERC20Decimals.sol";

/// @notice M4 close-out handler (TESTING.md §2 `PeriodScenarioHandler`): drives the grading, escrow and bond-cover branches
///         that random swaps seldom reach. The random swaps of `PoolHandler` push the price out of every range within a few
///         calls, so a period almost never shows a real grade. This handler instead plays *in-range* trading (round trips,
///         which the narrow benchmark monetises better than the wide vault: a losing grade) and *bounded price moves* (which
///         the vault, being wider, can win), then settles with the oracle at spot. Every settlement is checked against its own
///         record, and every branch it reaches is counted so the suite can prove the branches were exercised (`reach*`).
contract PeriodScenarioHandler is CommonBase, StdUtils {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    HoldfastVault internal immutable vault;
    HoldfastCurator internal immutable book;
    HoldfastLens internal immutable lens;
    IPoolManager internal immutable pm;
    MockPriceOracle internal immutable oracle;
    PoolSwapTest internal immutable swapRouter;
    address internal immutable owner;
    PoolKey internal curatedKey;
    PoolKey internal referenceKey;

    // ─── reach counters: how often each branch was actually taken ───────────────────────────────
    uint256 public reachSettled;
    uint256 public reachNegativeGrade;
    uint256 public reachPositiveGrade;
    uint256 public reachFeeAccrued;
    uint256 public reachNotLiable;
    uint256 public reachBondCover;
    uint256 public reachEscrowCover;
    uint256 public reachBondExhausted;
    uint256 public reachEscrowVested;
    /// @notice Settlements that reverted, and the selector of the latest revert (a silent `try` hides a blind suite).
    uint256 public settleReverts;
    bytes4 public lastRevertSelector;

    // ─── violation counters: each must stay zero ────────────────────────────────────────────────
    /// @notice A non-liable period paid cover or accrued a fee (ACCOUNTING.md §4.1).
    uint256 public violationNotLiableCharged;
    /// @notice A positive or zero grade drew cover.
    uint256 public violationCoverWithoutLoss;
    /// @notice Cover exceeded the skill loss.
    uint256 public violationOverCovered;
    /// @notice A liable loss was left uncovered while escrow or bond remained to cover it.
    uint256 public violationUnderCovered;
    /// @notice `S + J + E != A_live` after the settlement.
    uint256 public violationIdentity;
    /// @notice The bond fell by something other than the bond cover the record reports.
    uint256 public violationBondDelta;

    constructor(
        HoldfastVault vault_,
        HoldfastLens lens_,
        IPoolManager pm_,
        MockPriceOracle oracle_,
        PoolSwapTest swapRouter_,
        PoolKey memory curatedKey_,
        PoolKey memory referenceKey_,
        MockERC20Decimals token0,
        MockERC20Decimals token1,
        address owner_
    ) {
        vault = vault_;
        book = HoldfastCurator(address(vault_.curatorBook()));
        lens = lens_;
        pm = pm_;
        oracle = oracle_;
        swapRouter = swapRouter_;
        owner = owner_;
        curatedKey = curatedKey_;
        referenceKey = referenceKey_;
        MockERC20Decimals[2] memory tokens = [token0, token1];
        for (uint256 i; i < 2; ++i) {
            tokens[i].mint(address(this), type(uint128).max);
            tokens[i].approve(address(swapRouter_), type(uint256).max);
        }
    }

    /// @dev In-range round trips, then a settlement: the usual losing period for a wide vault against a narrow benchmark.
    function chopThenSettle(
        uint8 rounds,
        uint256 amount
    ) external {
        rounds = uint8(bound(rounds, 1, 14));
        amount = bound(amount, 1e18, 20e18);
        for (uint256 i; i < rounds; ++i) {
            _swap(curatedKey, true, amount, TickMath.MIN_SQRT_PRICE + 1);
            _swap(curatedKey, false, amount, TickMath.MAX_SQRT_PRICE - 1);
        }
        _settle();
    }

    /// @dev Heavy in-range volume (about 2.4x to 4.8x the pool, as in `Bond.t.sol`'s cap test): a loss large enough to
    ///      exhaust a thin bond.
    function heavyChopThenSettle(
        uint8 rounds,
        uint256 amount
    ) external {
        rounds = uint8(bound(rounds, 30, 60));
        amount = bound(amount, 20e18, 40e18);
        for (uint256 i; i < rounds; ++i) {
            _swap(curatedKey, true, amount, TickMath.MIN_SQRT_PRICE + 1);
            _swap(curatedKey, false, amount, TickMath.MAX_SQRT_PRICE - 1);
        }
        _settle();
    }

    /// @dev A bounded price move of up to ~5% (inside the benchmark's range or just past it), then a settlement.
    function moveThenSettle(
        int16 tickOffset
    ) external {
        int24 target = int24(int256(bound(int256(tickOffset), -520, 520)));
        uint160 sqrtTarget = TickMath.getSqrtPriceAtTick(target);
        _moveTo(curatedKey, sqrtTarget);
        vm.prank(owner);
        oracle.setPrice(sqrtTarget);
        _moveTo(referenceKey, sqrtTarget);
        _settle();
    }

    /// @dev The curator steps down (rare in the mix): the next periods are not liable, which exercises the passive branch.
    function retireCurator(
        uint8 dice
    ) external {
        if (dice % 12 != 0) return;
        vm.prank(book.curator());
        try book.retire() {} catch {}
    }

    /// @dev The owner seats a new curator once the seat is clear, and a bond tops the seat up so it can become active again.
    function replaceAndRebond(
        uint8 which,
        uint256 topUp
    ) external {
        topUp = bound(topUp, 20e18, 60e18);
        if (lens.curatorInfo().active) return;
        try book.claimCuratorFees() {} catch {}
        vm.prank(owner);
        try book.replaceCurator(address(uint160(0xC0FFEE00 + (which % 3)))) {} catch {}
        vm.prank(owner);
        try book.postBond(topUp) {} catch {}
    }

    function _settle() internal {
        (uint160 spot,,,) = pm.getSlot0(curatedKey.toId());
        vm.prank(owner);
        oracle.setPrice(spot);
        vm.warp(vault.periodEnd());

        LedgerBuckets memory before_ = lens.buckets();
        (,, uint256 eBefore,,) = lens.ledger();

        try vault.settlePeriod() {
            PeriodRecord memory r = lens.periodRecord(vault.periodIndex() - 1);
            _check(r, before_, eBefore);
            if (eBefore != 0) _countVest(before_);
        } catch (bytes memory reason) {
            ++settleReverts;
            lastRevertSelector = bytes4(reason);
        }
    }

    function _check(
        PeriodRecord memory r,
        LedgerBuckets memory before_,
        uint256 eBefore
    ) internal {
        ++reachSettled;
        LedgerBuckets memory after_ = lens.buckets();
        bool loss = r.gradeQuote < 0;
        uint256 lossAbs = loss ? uint256(-r.gradeQuote) : 0;
        uint256 cover = r.coverEscrowQuote + r.coverBondQuote;

        if (loss) ++reachNegativeGrade;
        else if (r.gradeQuote > 0) ++reachPositiveGrade;
        if (r.feeQuote > 0) ++reachFeeAccrued;
        if (!r.curatorLiable) ++reachNotLiable;
        if (r.coverBondQuote > 0) ++reachBondCover;
        if (r.coverEscrowQuote > 0) ++reachEscrowCover;

        if (!r.curatorLiable && (cover != 0 || r.feeQuote != 0)) ++violationNotLiableCharged;
        if (!loss && cover != 0) ++violationCoverWithoutLoss;
        if (cover > lossAbs) ++violationOverCovered;
        if (after_.bond1 != before_.bond1 - r.coverBondQuote) ++violationBondDelta;

        if (r.curatorLiable && loss) {
            bool bondExhausted = after_.bond1 == 0;
            if (bondExhausted && r.coverBondQuote > 0) ++reachBondExhausted;
            if (cover < lossAbs && !(bondExhausted && r.coverEscrowQuote == eBefore)) ++violationUnderCovered;
        }

        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = lens.ledger();
        if (s + j + e != v0 + b0) ++violationIdentity;
    }

    function _countVest(
        LedgerBuckets memory before_
    ) internal {
        LedgerBuckets memory after_ = lens.buckets();
        if (
            after_.curatorPayable.amount0 > before_.curatorPayable.amount0
                || after_.curatorPayable.amount1 > before_.curatorPayable.amount1
        ) ++reachEscrowVested;
    }

    function _swap(
        PoolKey memory key,
        bool zeroForOne,
        uint256 amount,
        uint160 limit
    ) internal {
        (uint160 current,,,) = pm.getSlot0(key.toId());
        if (zeroForOne ? current <= TickMath.MIN_SQRT_PRICE + 1 : current >= TickMath.MAX_SQRT_PRICE - 1) return;
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amount), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _moveTo(
        PoolKey memory key,
        uint160 sqrtTarget
    ) internal {
        if (key.tickSpacing == 0) return;
        (uint160 current,,,) = pm.getSlot0(key.toId());
        if (current == sqrtTarget) return;
        _swap(key, sqrtTarget < current, 1e30, sqrtTarget);
    }
}
