// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {PeriodRecord, PeriodState} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice M7 (reduced, ADR-035): the curator's `rebalance` and DEMO.md scenarios A and B end to end. A: a tighter range than the
///         benchmark beats it and earns an escrowed fee. B: the curator chases the price, loses to the benchmark, and the loss is
///         paid by the escrow earned in A and then the bond.
contract RebalanceIntegrationTest is HoldfastFixture {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    function _tick() internal view returns (int24 t) {
        (, t,,) = manager.getSlot0(curatedKey.toId());
    }

    function setUp() public {
        _setUpSeededWithBondAndReference(50e18);
    }

    function _rebalance(
        int24 lo,
        int24 hi
    ) internal {
        vm.prank(curator);
        vault.rebalance(lo, hi);
    }

    // ─── authorization and rules ─────────────────────────────────────────────────────────────────

    function test_rebalance_movesThePosition_andTheHookRange_andConservesValue() public {
        (,, uint256 e0,,) = lens.ledger();
        _rebalance(-60, 60);
        assertEq(vault.vaultLower(), -60);
        assertEq(vault.vaultUpper(), 60);
        (, int24 lo, int24 hi) = (0, vault.vaultLower(), vault.vaultUpper());
        assertEq(hi - lo, 120);
        assertGt(lens.frozenQuantities().periodIndex, 0, "primed placeholder untouched");
        assertEq(e0, 0);
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    function test_rebalance_onlyTheActiveCurator() public {
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.OnlyCurator.selector, address(this)));
        vault.rebalance(-60, 60);
    }

    function test_rebalance_cooldown_alignment_width() public {
        _rebalance(-60, 60);
        vm.prank(curator);
        vm.expectPartialRevert(IHoldfastVault.RebalanceCooldownActive.selector);
        vault.rebalance(-120, 120);

        vm.warp(START_TIME + 900);
        _syncOracleToSpot();
        vm.prank(curator);
        vm.expectPartialRevert(IHoldfastVault.TickNotAligned.selector);
        vault.rebalance(-61, 60);
        vm.prank(curator);
        vm.expectPartialRevert(IHoldfastVault.RangeWidthOutOfBounds.selector);
        vault.rebalance(-60, 0);
        vm.prank(curator);
        vm.expectPartialRevert(IHoldfastVault.InvalidTickRange.selector);
        vault.rebalance(60, -60);
    }

    function test_rebalance_afterTheBoundary_reverts() public {
        _syncOracleToSpot();
        _warpToPeriodEnd();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidState.selector, PeriodState.Closing));
        vault.rebalance(-60, 60);
    }

    function test_rebalance_staleOracle_reverts() public {
        vm.warp(block.timestamp + 3601 - 1 + 1); // past `maxOracleAge` (3600) and the boundary would also fire; stay inside the period
        vm.prank(curator);
        vm.expectRevert();
        vault.rebalance(-60, 60);
    }

    // ─── scenarios A and B ───────────────────────────────────────────────────────────────────────

    function test_scenarioA_B_curatorBeatsThenLosesToTheBenchmark() public {
        // A: a range tighter than the benchmark's (±0.6% against ±1.2%) over a quiet, fee-rich period.
        _rebalance(-60, 60);
        _chop(4, 3e18);
        PeriodRecord memory a = _closePeriod();
        assertGt(a.gradeQuote, 0, "A: the curator beats the benchmark");
        assertGt(a.feeQuote, 0, "A: a fee is escrowed");
        (,, uint256 escrow,,) = lens.ledger();
        assertEq(escrow, a.feeQuote, "the fee sits in escrow, not paid");

        // B: the curator chases the price. Every exit is answered with a re-centre, which without a swap leaves the tokens it
        // could not place single-sided idle (Q-13), so the position earns nothing while the benchmark keeps earning.
        uint256 bondBefore = lens.bondInfo().bond1;
        // Time is tracked in a local: the optimiser may cache `block.timestamp` across `vm.warp`.
        uint256 t = vault.periodStart();
        for (int24 i; i < 3; ++i) {
            int24 tick = i % 2 == 0 ? int24(95) : int24(-95);
            _moveMarketTo(TickMath.getSqrtPriceAtTick(tick));
            t += 900;
            vm.warp(t);
            _syncOracleToSpot();
            int24 centre = (tick / 60) * 60;
            _rebalance(centre - 60, centre + 60);
            _chop(2, 3e18);
        }
        {
            (uint128 liqV, uint256 l0, uint256 l1) = manager.getPositionInfo(
                curatedKey.toId(), address(vault), vault.vaultLower(), vault.vaultUpper(), bytes32(uint256(1))
            );
            (uint256 gV0, uint256 gV1) =
                manager.getFeeGrowthInside(curatedKey.toId(), vault.vaultLower(), vault.vaultUpper());
            emit log_named_uint("vault liq", liqV);
            emit log_named_uint("vault last0", l0);
            emit log_named_uint("vault inside0", gV0);
            emit log_named_int("vault lower", vault.vaultLower());
            emit log_named_int("spot tick", _tick());
            (uint128 liqB, uint256 m0,) = manager.getPositionInfo(
                curatedKey.toId(), address(vault), vault.benchLower(), vault.benchUpper(), bytes32(uint256(2))
            );
            (uint256 gB0,) = manager.getFeeGrowthInside(curatedKey.toId(), vault.benchLower(), vault.benchUpper());
            emit log_named_uint("bench liq", liqB);
            emit log_named_uint("bench last0", m0);
            emit log_named_uint("bench inside0", gB0);
            emit log_named_int("bench lower", vault.benchLower());
            l1;
            gV1;
        }
        PeriodRecord memory b = _closePeriod();
        emit log_named_int("grade", b.gradeQuote);
        emit log_named_uint("v0", b.v0Quote);
        emit log_named_uint("v1", b.v1Quote);
        emit log_named_uint("b0", b.b0Quote);
        emit log_named_uint("b1", b.b1Quote);
        assertLt(b.gradeQuote, 0, "B: the curator loses to the benchmark");
        uint256 loss = uint256(-b.gradeQuote);
        uint256 covered = b.coverEscrowQuote + b.coverBondQuote;
        assertGt(b.coverEscrowQuote, 0, "B: the fee earned in A is clawed back first");
        assertEq(b.coverEscrowQuote, escrow < loss ? escrow : loss, "escrow pays first");
        assertEq(covered, loss, "the whole shortfall is repaid to depositors");
        assertEq(lens.bondInfo().bond1, bondBefore - b.coverBondQuote, "the bond pays what the escrow could not");
        assertEq(b.feeQuote, 0, "no fee on a loss");
        _assertLedgerReconciles();
    }
}
