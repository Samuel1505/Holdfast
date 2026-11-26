// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {FrozenPosition, FrozenQuantities, LedgerBuckets, PeriodState} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";
import {GasHogOracle, MalformedOracle} from "../utils/BoundaryStubs.sol";
import {ZeroPriceOracle} from "../utils/ZeroPriceOracle.sol";

/// @notice `HoldfastVault.onBoundary` and the frozen-quantities storage (SPEC.md §5.1, ADR-023, ADR-027).
contract HoldfastVaultFreezeTest is HoldfastFixture {
    using StateLibrary for *;

    address internal attacker = makeAddr("attacker");

    function setUp() public {
        _setUpSeededParity();
    }

    function _freezeNow() internal {
        vm.prank(address(hook));
        vault.onBoundary();
    }

    function _liveFrozen(
        int24 lower,
        int24 upper,
        bytes32 salt
    ) internal view returns (FrozenPosition memory) {
        return PositionValuation.freezePosition(manager, vault.poolId(), address(vault), lower, upper, salt);
    }

    // ─── storage: primed, never zeroed, valid by period index (ADR-023) ─────────────────────────

    function test_seed_primesEveryFrozenSlotNonZero_andLeavesThemInvalid() public view {
        for (uint256 i; i < 8; ++i) {
            assertTrue(vm.load(address(vault), bytes32(FROZEN_SLOT + i)) != bytes32(0), "slot is non-zero");
        }
        FrozenQuantities memory f = vault.frozenQuantities();
        assertTrue(f.periodIndex != vault.periodIndex(), "placeholder is not valid for period 0");
    }

    function test_freeze_replacesThePlaceholderInEverySlot() public {
        _swapExactIn(true, 1e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();
        _freezeNow();
        FrozenQuantities memory f = vault.frozenQuantities();
        assertEq(f.periodIndex, vault.periodIndex(), "valid for the running period");
        assertEq(f.frozenAt, block.timestamp, "placeholder frozenAt was 1");
        assertTrue(f.frozenPrice != 1, "placeholder frozenPrice was 1");
        assertGt(f.vault.liquidity, 1);
    }

    // ─── access and timing ───────────────────────────────────────────────────────────────────────

    function test_onBoundary_nonHook_reverts() public {
        _warpToPeriodEnd();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.OnlyHook.selector, attacker));
        vm.prank(attacker);
        vault.onBoundary();
    }

    function test_onBoundary_beforePeriodEnd_reverts() public {
        vm.warp(vault.periodEnd() - 1);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.PeriodNotEnded.selector, uint256(vault.periodEnd())));
        _freezeNow();
    }

    // ─── what is frozen ──────────────────────────────────────────────────────────────────────────

    function test_onBoundary_freezesLiveQuantities_andEmits() public {
        _swapExactIn(true, 30e18);
        _swapExactIn(false, 20e18);
        _syncOracleToSpot();
        _warpToPeriodEnd();

        uint160 p = _spot();
        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.PeriodFrozen(0, uint64(block.timestamp), p);
        _freezeNow();

        FrozenQuantities memory f = vault.frozenQuantities();
        FrozenPosition memory v = _liveFrozen(vault.vaultLower(), vault.vaultUpper(), vault.VAULT_SALT());
        FrozenPosition memory b = _liveFrozen(vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT());
        assertEq(f.vault.lower, v.lower);
        assertEq(f.vault.upper, v.upper);
        assertEq(f.vault.liquidity, v.liquidity);
        assertEq(f.vault.fees0, v.fees0);
        assertEq(f.vault.fees1, v.fees1);
        assertEq(f.bench.lower, b.lower);
        assertEq(f.bench.upper, b.upper);
        assertEq(f.bench.liquidity, b.liquidity);
        assertEq(f.bench.fees0, b.fees0);
        assertEq(f.bench.fees1, b.fees1);
        assertGt(f.vault.fees0 + f.vault.fees1, 0, "swaps accrued fees");

        LedgerBuckets memory buckets = vault.buckets();
        assertEq(f.strategyIdle0, buckets.strategyIdle.amount0);
        assertEq(f.strategyIdle1, buckets.strategyIdle.amount1);
        assertEq(f.benchIdle0, buckets.benchmarkIdle.amount0);
        assertEq(f.benchIdle1, buckets.benchmarkIdle.amount1);
        assertEq(f.frozenPrice, p);
        assertEq(f.frozenAt, block.timestamp);
        assertEq(f.periodIndex, 0);
        assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
    }

    function test_onBoundary_isIdempotentPerPeriod() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        _freezeNow();
        uint64 firstAt = vault.frozenQuantities().frozenAt;

        vm.warp(block.timestamp + 100);
        vm.recordLogs();
        _freezeNow();
        assertEq(vm.getRecordedLogs().length, 0, "second call emits nothing");
        assertEq(vault.frozenQuantities().frozenAt, firstAt, "second call changes nothing");
    }

    function test_onBoundary_doesNotMoveAnyAsset() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        uint256 c0 = manager.balanceOf(address(vault), currency0Id());
        uint256 c1 = manager.balanceOf(address(vault), currency1Id());
        LedgerBuckets memory before_ = vault.buckets();
        _freezeNow();
        assertEq(manager.balanceOf(address(vault), currency0Id()), c0);
        assertEq(manager.balanceOf(address(vault), currency1Id()), c1);
        LedgerBuckets memory after_ = vault.buckets();
        assertEq(after_.strategyIdle.amount0, before_.strategyIdle.amount0);
        assertEq(after_.benchmarkIdle.amount1, before_.benchmarkIdle.amount1);
    }

    // ─── oracle read inside the freeze: capped, never blocks it (ADR-027) ────────────────────────

    function test_onBoundary_staleOracle_freezesWithZeroPrice() public {
        _warpToPeriodEnd();
        oracle.setPriceAt(_spot(), uint64(block.timestamp - 3601));
        _freezeNow();
        FrozenQuantities memory f = vault.frozenQuantities();
        assertEq(f.frozenPrice, 0);
        assertEq(f.periodIndex, 0);
        assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
    }

    function test_onBoundary_oracleAtExactMaxAge_isAccepted() public {
        _warpToPeriodEnd();
        oracle.setPriceAt(_spot(), uint64(block.timestamp - 3600));
        _freezeNow();
        assertEq(vault.frozenQuantities().frozenPrice, _spot());
    }

    function test_onBoundary_oracleDown_freezesWithZeroPrice() public {
        _warpToPeriodEnd();
        oracle.setUnavailable(true);
        _freezeNow();
        assertEq(vault.frozenQuantities().frozenPrice, 0);
        assertEq(vault.frozenQuantities().periodIndex, 0);
    }

    function test_onBoundary_oracleFutureTimestamp_freezesWithZeroPrice() public {
        _warpToPeriodEnd();
        oracle.setPriceAt(_spot(), uint64(block.timestamp + 1));
        _freezeNow();
        assertEq(vault.frozenQuantities().frozenPrice, 0);
    }

    function test_onBoundary_oracleZeroPrice_freezesWithZeroPrice() public {
        _warpToPeriodEnd();
        vm.etch(address(oracle), address(new ZeroPriceOracle()).code);
        _freezeNow();
        assertEq(vault.frozenQuantities().frozenPrice, 0);
    }

    /// @dev A malformed reply must not revert the freeze: a `try` would not catch an ABI decode failure.
    function test_onBoundary_malformedOracleReplies_freezeWithZeroPrice() public {
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < 4; ++k) {
            vm.revertToState(snap);
            _warpToPeriodEnd();
            // Runtime code of a fresh instance carries its immutable `kind`.
            vm.etch(address(oracle), address(new MalformedOracle(MalformedOracle.Kind(k))).code);
            _freezeNow();
            assertEq(vault.frozenQuantities().frozenPrice, 0, "malformed reply is no price");
            assertEq(vault.frozenQuantities().periodIndex, 0, "but the freeze still happened");
            assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
        }
    }

    function test_onBoundary_gasHogOracle_isCappedAndFreezeCompletes() public {
        _warpToPeriodEnd();
        uint256 snap = vm.snapshotState();
        _syncOracleToSpot();
        _freezeNow();
        uint256 normal = vm.lastCallGas().gasTotalUsed;

        vm.revertToState(snap);
        vm.etch(address(oracle), address(new GasHogOracle()).code);
        _freezeNow();
        uint256 hogged = vm.lastCallGas().gasTotalUsed;
        assertEq(vault.frozenQuantities().frozenPrice, 0);
        assertEq(vault.frozenQuantities().periodIndex, 0);
        // The hog burns its 30k cap and no more.
        assertLe(hogged, normal + vault.ORACLE_GAS_CAP());
    }

    function test_oracleGasCap_isThirtyThousand() public view {
        assertEq(vault.ORACLE_GAS_CAP(), 30_000);
    }

    /// @dev Slot of `_frozen` in `HoldfastVault` (`forge inspect HoldfastVault storage-layout`); the first test above
    ///      fails loudly if the layout moves.
    uint256 internal constant FROZEN_SLOT = 23;
}
