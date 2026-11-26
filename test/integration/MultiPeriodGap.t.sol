// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PeriodRecord, PeriodState} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice SPEC.md §5: if several periods elapse with no swap and no settlement, the next settlement closes ONE
///         period covering the whole interval; no empty periods are created.
contract MultiPeriodGapTest is HoldfastFixture {
    uint256 internal constant LEN = 3600;

    function setUp() public {
        _setUpSeededParity();
    }

    function test_noSwapNoSettlement_oneSettlementClosesOnePeriod() public {
        uint64 start0 = vault.periodStart();
        vm.warp(start0 + 5 * LEN + 123);
        _syncOracleToSpot();
        PeriodRecord memory r = vault.settlePeriod();

        assertEq(r.periodIndex, 0, "the open period closes");
        assertEq(r.periodStart, start0);
        assertEq(r.settledAt, start0 + 5 * LEN + 123);
        assertEq(r.inRangeSeconds, 5 * LEN + 123, "the record covers the whole gap");
        assertEq(vault.periodIndex(), 1, "one index step, not five");
        assertEq(vault.periodStart(), block.timestamp, "the next period starts at settlement");
        assertEq(vault.periodEnd(), block.timestamp + LEN);

        // No empty periods exist in between.
        for (uint64 i = 1; i <= 5; ++i) {
            assertEq(vault.periodRecord(i).settledAt, 0);
        }
        _assertLedgerReconciles();
    }

    function test_oneSwapAfterTheGap_freezesAtThatSwap_thenSettlesOnePeriod() public {
        uint64 start0 = vault.periodStart();
        vm.warp(start0 + 4 * LEN);
        _syncOracleToSpot();
        _swapExactIn(true, 10e18); // first swap after the boundary: the hook freezes here
        uint256 freezeAt = vm.getBlockTimestamp();
        assertEq(vault.frozenQuantities().frozenAt, freezeAt);

        vm.warp(freezeAt + 3 * LEN); // more periods pass with no settlement
        _syncOracleToSpot();
        PeriodRecord memory r = vault.settlePeriod();
        assertEq(r.periodIndex, 0);
        assertEq(vault.periodIndex(), 1);
        assertEq(vault.periodRecord(1).settledAt, 0);
        assertEq(vault.frozenQuantities().frozenAt, freezeAt, "freeze moment was the swap, not the late settlement");
    }

    function test_afterTheGap_nextPeriodIsNormal() public {
        vm.warp(vault.periodStart() + 7 * LEN);
        _syncOracleToSpot();
        vault.settlePeriod();

        // The new period is a full, ordinary period: not due until its own end.
        vm.warp(vault.periodEnd() - 1);
        _swapExactIn(true, 1e15);
        assertFalse(hook.boundaryFired());
        vm.warp(vault.periodEnd());
        _syncOracleToSpot();
        PeriodRecord memory r = vault.settlePeriod();
        assertEq(r.periodIndex, 1);
        assertEq(r.settledAt - r.periodStart, LEN);
        assertEq(vault.periodIndex(), 2);
    }
}
