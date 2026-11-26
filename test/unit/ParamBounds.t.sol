// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {ParamBounds} from "src/libraries/ParamBounds.sol";
import {CuratorPolicy, ParamId, Params} from "src/types/HoldfastTypes.sol";

contract ParamBoundsTest is Test {
    int24 internal constant TS = 60;

    function _p() internal pure returns (Params memory) {
        return Params({
            periodLength: 3600,
            performanceFeeBps: 2000,
            seniorTargetBps: 500,
            minJuniorBps: 2000,
            benchmarkBps: 10,
            minBondBps: 200,
            bondUnlockPeriods: 2,
            bondCoverCapBps: 10_000,
            maxOracleAge: 3600,
            maxOracleOutage: 86_400,
            maxOracleDeviationBps: 50,
            maxSwapBps: 5000,
            maxSwapSlippageBps: 30,
            rebalanceCooldown: 900,
            minRangeWidthTicks: 120,
            maxRangeWidthTicks: 4000,
            paramDelay: 0,
            maxTvlQuote: 1_000_000e6
        });
    }

    function _policy() internal pure returns (CuratorPolicy memory) {
        return CuratorPolicy({
            minWidthTicks: 120,
            maxWidthTicks: 4000,
            keeperHalfWidthTicks: 600,
            keeperDelaySeconds: 3600,
            requireInRange: false
        });
    }

    // The tests call through `this` so `vm.expectRevert` sees a real external call.
    function callCheck(
        ParamId id,
        uint256 value,
        Params memory p
    ) external pure {
        ParamBounds.check(id, value, p, TS);
    }

    function callValidate(
        Params memory p
    ) external pure {
        ParamBounds.validate(p, TS);
    }

    function callValidatePolicy(
        CuratorPolicy memory policy,
        Params memory p
    ) external pure {
        ParamBounds.validatePolicy(policy, p, TS);
    }

    // ─── constants ───────────────────────────────────────────────────────────────────────────────

    function test_tickSpan_matchesTickMath() public pure {
        assertEq(ParamBounds.TICK_SPAN, uint256(int256(TickMath.MAX_TICK) - int256(TickMath.MIN_TICK)));
    }

    // ─── bounds table (PARAMETERS.md §2), one assertion per row ─────────────────────────────────

    function test_bounds_matchParametersTable() public pure {
        Params memory p = _p();
        _expect(ParamId.PeriodLength, p, 600, 30 days);
        _expect(ParamId.PerformanceFeeBps, p, 0, 3000);
        _expect(ParamId.SeniorTargetBps, p, 0, 2000);
        _expect(ParamId.MinJuniorBps, p, 1000, 5000);
        _expect(ParamId.BenchmarkBps, p, 1, 100);
        _expect(ParamId.MinBondBps, p, 50, 2000);
        _expect(ParamId.BondUnlockPeriods, p, 1, 10);
        _expect(ParamId.BondCoverCapBps, p, 1000, 10_000);
        _expect(ParamId.MaxOracleAge, p, 60, 86_400);
        _expect(ParamId.MaxOracleOutage, p, 3600, 3 days);
        _expect(ParamId.MaxOracleDeviationBps, p, 5, 500);
        _expect(ParamId.MaxSwapBps, p, 0, 10_000);
        _expect(ParamId.MaxSwapSlippageBps, p, 1, 300);
        _expect(ParamId.RebalanceCooldown, p, 0, 1 days);
        _expect(ParamId.MinRangeWidthTicks, p, 60, 4000);
        _expect(ParamId.MaxRangeWidthTicks, p, 120, ParamBounds.TICK_SPAN);
        _expect(ParamId.MaxTvlQuote, p, 0, 2 ** 255);
        _expect(ParamId.ParamDelay, p, 0, 14 days);
    }

    function _expect(
        ParamId id,
        Params memory p,
        uint256 min,
        uint256 max
    ) internal pure {
        (uint256 lo, uint256 hi) = ParamBounds.bounds(id, p, TS);
        assertEq(lo, min, "min");
        assertEq(hi, max, "max");
    }

    // ─── check: every id reverts one below min and one above max, accepts both edges ─────────────

    function test_check_everyId_edgesAcceptedOutsideRejected() public {
        Params memory p = _p();
        for (uint256 i; i <= uint256(type(ParamId).max); ++i) {
            ParamId id = ParamId(i);
            (uint256 min, uint256 max) = ParamBounds.bounds(id, p, TS);
            this.callCheck(id, min, p);
            this.callCheck(id, max, p);
            if (min > 0) {
                vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.ParamOutOfBounds.selector, id, min - 1, min, max));
                this.callCheck(id, min - 1, p);
            }
            vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.ParamOutOfBounds.selector, id, max + 1, min, max));
            this.callCheck(id, max + 1, p);
        }
    }

    function testFuzz_check_acceptsExactlyTheRange(
        uint8 idRaw,
        uint256 value
    ) public view {
        ParamId id = ParamId(bound(idRaw, 0, uint256(type(ParamId).max)));
        Params memory p = _p();
        (uint256 min, uint256 max) = ParamBounds.bounds(id, p, TS);
        bool ok = value >= min && value <= max;
        try this.callCheck(id, value, p) {
            assertTrue(ok);
        } catch {
            assertFalse(ok);
        }
    }

    // ─── validate ────────────────────────────────────────────────────────────────────────────────

    function test_validate_acceptsDefaults() public view {
        this.callValidate(_p());
    }

    function test_validate_rejectsEachFieldOutOfBounds() public {
        for (uint256 i; i <= uint256(type(ParamId).max); ++i) {
            ParamId id = ParamId(i);
            Params memory p = _p();
            (, uint256 max) = ParamBounds.bounds(id, p, TS);
            p = _with(p, id, max + 1);
            vm.expectPartialRevert(IHoldfastVault.ParamOutOfBounds.selector);
            this.callValidate(p);
        }
    }

    function test_validate_rangeWidthsCannotCross() public {
        Params memory p = _p();
        p.minRangeWidthTicks = 4001; // above maxRangeWidthTicks
        vm.expectPartialRevert(IHoldfastVault.ParamOutOfBounds.selector);
        this.callValidate(p);

        p = _p();
        p.maxRangeWidthTicks = 119; // below minRangeWidthTicks
        vm.expectPartialRevert(IHoldfastVault.ParamOutOfBounds.selector);
        this.callValidate(p);
    }

    function test_validate_minRangeWidthBelowTickSpacing_reverts() public {
        Params memory p = _p();
        p.minRangeWidthTicks = 59;
        vm.expectPartialRevert(IHoldfastVault.ParamOutOfBounds.selector);
        this.callValidate(p);
    }

    function _with(
        Params memory p,
        ParamId id,
        uint256 v
    ) internal pure returns (Params memory) {
        if (id == ParamId.PeriodLength) p.periodLength = uint32(v);
        else if (id == ParamId.PerformanceFeeBps) p.performanceFeeBps = uint16(v);
        else if (id == ParamId.SeniorTargetBps) p.seniorTargetBps = uint16(v);
        else if (id == ParamId.MinJuniorBps) p.minJuniorBps = uint16(v);
        else if (id == ParamId.BenchmarkBps) p.benchmarkBps = uint16(v);
        else if (id == ParamId.MinBondBps) p.minBondBps = uint16(v);
        else if (id == ParamId.BondUnlockPeriods) p.bondUnlockPeriods = uint8(v);
        else if (id == ParamId.BondCoverCapBps) p.bondCoverCapBps = uint16(v);
        else if (id == ParamId.MaxOracleAge) p.maxOracleAge = uint32(v);
        else if (id == ParamId.MaxOracleOutage) p.maxOracleOutage = uint32(v);
        else if (id == ParamId.MaxOracleDeviationBps) p.maxOracleDeviationBps = uint16(v);
        else if (id == ParamId.MaxSwapBps) p.maxSwapBps = uint16(v);
        else if (id == ParamId.MaxSwapSlippageBps) p.maxSwapSlippageBps = uint16(v);
        else if (id == ParamId.RebalanceCooldown) p.rebalanceCooldown = uint32(v);
        else if (id == ParamId.MinRangeWidthTicks) p.minRangeWidthTicks = uint24(v);
        else if (id == ParamId.MaxRangeWidthTicks) p.maxRangeWidthTicks = uint24(v);
        else if (id == ParamId.MaxTvlQuote) p.maxTvlQuote = v;
        else p.paramDelay = uint32(v);
        return p;
    }

    // ─── validatePolicy ──────────────────────────────────────────────────────────────────────────

    function test_validatePolicy_acceptsDefault() public view {
        this.callValidatePolicy(_policy(), _p());
    }

    function _expectPolicyRevert(
        CuratorPolicy memory pol
    ) internal {
        vm.expectRevert(
            abi.encodeWithSelector(IHoldfastVault.PolicyOutOfBounds.selector, pol.minWidthTicks, pol.maxWidthTicks)
        );
        this.callValidatePolicy(pol, _p());
    }

    function test_validatePolicy_minWidthBelowGlobalMin_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.minWidthTicks = 119;
        _expectPolicyRevert(pol);
    }

    function test_validatePolicy_maxWidthAboveGlobalMax_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.maxWidthTicks = 4001;
        _expectPolicyRevert(pol);
    }

    function test_validatePolicy_minAboveMax_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.minWidthTicks = 600;
        pol.maxWidthTicks = 480;
        _expectPolicyRevert(pol);
    }

    function test_validatePolicy_zeroKeeperHalfWidth_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.keeperHalfWidthTicks = 0;
        _expectPolicyRevert(pol);
    }

    function test_validatePolicy_keeperHalfWidthNotAligned_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.keeperHalfWidthTicks = 601;
        _expectPolicyRevert(pol);
    }

    function test_validatePolicy_keeperWidthBelowMin_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.keeperHalfWidthTicks = 60; // width 120 passes...
        pol.minWidthTicks = 180; // ...but is now below the policy minimum
        _expectPolicyRevert(pol);
    }

    function test_validatePolicy_keeperWidthAboveMax_reverts() public {
        CuratorPolicy memory pol = _policy();
        pol.keeperHalfWidthTicks = 2040; // width 4080 > 4000
        _expectPolicyRevert(pol);
    }
}
