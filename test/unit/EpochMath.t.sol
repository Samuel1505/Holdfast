// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {EpochMath} from "src/libraries/EpochMath.sol";

contract EpochMathTest is Test {
    uint256 internal constant V = 1e6; // virtual shares for an 18-decimal quote token (offset 6)
    uint256 internal constant V6 = 1e12; // virtual shares for a 6-decimal quote token (offset 12)
    uint256 internal constant F = 1e18; // FRACTION_SCALE

    // ─── constants ───────────────────────────────────────────────────────────────────────────────

    function test_constants_matchAdr026() public pure {
        assertEq(EpochMath.SHARE_DECIMALS, 18);
        assertEq(EpochMath.MIN_SHARE_DECIMALS_OFFSET, 6);
        assertEq(EpochMath.PPS_SCALE, 1e18);
        assertEq(EpochMath.FRACTION_SCALE, 1e18);
    }

    // ─── pricing: empty, normal, wiped ───────────────────────────────────────────────────────────

    function test_pps_emptyTranche_isScaleOverVirtualShares() public pure {
        assertEq(EpochMath.pps(0, 0, V), 1e18 / 1e6);
    }

    function test_sharesFor_emptyTranche_mintsOffsetMultiple() public pure {
        assertEq(EpochMath.sharesFor(1000, 0, 0, V), 1000 * V);
    }

    function test_valueFor_emptyTranche_roundsDown() public pure {
        assertEq(EpochMath.valueFor(1000 * V, 0, 0, V), 1000);
        assertEq(EpochMath.valueFor(V - 1, 0, 0, V), 0); // below one unit
    }

    function test_pps_afterFirstDeposit_isNearInitial() public pure {
        // claim 100e6 quote, supply 100e6 * 1e6 shares -> pps = (1e8+1) * 1e18 / (1e14 + 1e6)
        uint256 p = EpochMath.pps(100e6, 100e6 * V, V);
        assertApproxEqRel(p, 1e12, 1e10); // within 1e-8
    }

    function test_pps_growsWithClaim() public pure {
        assertGt(EpochMath.pps(200e6, 100e6 * V, V), EpochMath.pps(100e6, 100e6 * V, V));
    }

    function test_wipedTranche_stillPricesAndAcceptsDeposits() public pure {
        uint256 supply = 100e6 * V; // outstanding shares, claim wiped to 0
        uint256 shares = EpochMath.sharesFor(50e6, 0, supply, V);
        assertGt(shares, 0);
        // Old holders are worth ~nothing, the new depositor gets back ~their deposit.
        assertEq(EpochMath.valueFor(supply, 0, supply, V), 0);
        uint256 back = EpochMath.valueFor(shares, 50e6, supply + shares, V);
        assertLe(back, 50e6);
        assertGe(back, 50e6 - 1);
    }

    function test_pps_hugeWipedSupply_canFloorToZero_butMintAndPayStayDefined() public pure {
        uint256 supply = 1e30;
        assertEq(EpochMath.pps(0, supply, V), 0); // display value floors; never used for minting
        assertGt(EpochMath.sharesFor(1e6, 0, supply, V), 0);
        assertEq(EpochMath.valueFor(supply, 0, supply, V), 0);
    }

    function testFuzz_roundTrip_neverProfits(
        uint96 value,
        uint96 claim,
        uint96 supply
    ) public pure {
        uint256 shares = EpochMath.sharesFor(value, claim, supply, V);
        // Depositing then immediately redeeming at the unchanged price returns at most the deposit.
        assertLe(EpochMath.valueFor(shares, claim, supply, V), value);
    }

    function testFuzz_roundTrip_lossBoundedByOnePriceStep(
        uint96 value,
        uint96 claim,
        uint96 supply
    ) public pure {
        value = uint96(bound(value, 1, type(uint96).max));
        uint256 shares = EpochMath.sharesFor(value, claim, supply, V);
        uint256 back = EpochMath.valueFor(shares, claim, supply, V);
        // One share-wei is worth (claim + 1) / (supply + V); flooring loses less than one share-wei plus one unit.
        uint256 shareWeiValueCeil = (uint256(claim) + 1 + uint256(supply) + V - 1) / (uint256(supply) + V);
        assertGe(back + shareWeiValueCeil + 1, value);
    }

    function testFuzz_valueForAllShares_neverExceedsClaim(
        uint96 claim,
        uint96 supply
    ) public pure {
        // I-10: no over-minting. (claim + 1) * supply / (supply + V) < claim + 1, so the floor is <= claim.
        assertLe(EpochMath.valueFor(supply, claim, supply, V), claim);
    }

    function testFuzz_sharesFor_monotoneInValue(
        uint96 a,
        uint96 b,
        uint96 claim,
        uint96 supply
    ) public pure {
        (uint256 lo, uint256 hi) = a < b ? (a, b) : (b, a);
        assertLe(EpochMath.sharesFor(lo, claim, supply, V), EpochMath.sharesFor(hi, claim, supply, V));
    }

    function testFuzz_valueFor_monotoneInShares(
        uint96 a,
        uint96 b,
        uint96 claim,
        uint96 supply
    ) public pure {
        (uint256 lo, uint256 hi) = a < b ? (a, b) : (b, a);
        assertLe(EpochMath.valueFor(lo, claim, supply, V), EpochMath.valueFor(hi, claim, supply, V));
    }

    function testFuzz_inflationAttack_donationGivesVictimAtLeastFairShare(
        uint64 donation,
        uint32 victimDeposit
    ) public pure {
        // Attacker owns the first 1 raw unit (1e6 share-wei) and "donates" `donation` to the claim before the
        // victim deposits. The offset caps the victim's loss: they get back at least deposit - 1 when
        // donation <= 1e6 * deposit... check the standard bound: loss <= deposit * V / (V + attackerShares).
        victimDeposit = uint32(bound(victimDeposit, 1e6, type(uint32).max));
        uint256 attackerShares = EpochMath.sharesFor(1, 0, 0, V);
        uint256 claim = 1 + uint256(donation);
        uint256 victimShares = EpochMath.sharesFor(victimDeposit, claim, attackerShares, V);
        uint256 victimValue = EpochMath.valueFor(victimShares, claim + victimDeposit, attackerShares + victimShares, V);
        // Attacker's profit = donation lost - value captured; the victim's shortfall is the attacker's gain.
        uint256 shortfall = victimDeposit > victimValue ? victimDeposit - victimValue : 0;
        assertLe(shortfall, uint256(donation) + 1); // attacker cannot extract more than they donated (+ rounding)
    }

    // ─── fillStable ──────────────────────────────────────────────────────────────────────────────

    function test_fillStable_noStableDeposits_isFullRatioZeroFill() public pure {
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(0, 800, 200, 50, 2000);
        assertEq(fill, 0);
        assertEq(ratio, F);
    }

    function test_fillStable_fullFill_whenRoomAbundant() public pure {
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(100, 800, 1000, 0, 2000);
        assertEq(fill, 100);
        assertEq(ratio, F);
    }

    function test_fillStable_exactCap_fillsExactlyToCap() public pure {
        // J' = 200 -> maxS' = 800; S = 700 -> room 100 == deposit
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(100, 700, 200, 0, 2000);
        assertEq(fill, 100);
        assertEq(ratio, F);
    }

    function test_fillStable_partialFill_roundsRatioDown() public pure {
        // room 1, deposit 3 -> ratio = floor(1e18 / 3)
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(3, 799, 200, 0, 2000);
        assertEq(fill, 1);
        assertEq(ratio, 333_333_333_333_333_333);
    }

    function test_fillStable_ratioBreached_zeroFill() public pure {
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(100, 800, 100, 0, 2000); // maxS' = 400 < S
        assertEq(fill, 0);
        assertEq(ratio, 0);
    }

    function test_fillStable_wipedActive_recapitalisedByActiveDepositsInSameEpoch() public pure {
        // J = 0 but 50 of ActiveLP arrives in the same epoch: ActiveLP fills first, then S up to the cap.
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(100, 0, 0, 50, 2000);
        assertEq(fill, 100); // maxS' = 50 * 4 = 200
        assertEq(ratio, F);
    }

    function test_fillStable_minJuniorAtBase_neverFillsWhenStableExists() public pure {
        (uint256 fill,) = EpochMath.fillStable(100, 1, 1000, 0, 10_000);
        assertEq(fill, 0);
    }

    function test_fillStable_invalidMinJunior_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(EpochMath.InvalidMinJuniorBps.selector, 0));
        EpochMath.fillStable(1, 1, 1, 1, 0);
        vm.expectRevert(abi.encodeWithSelector(EpochMath.InvalidMinJuniorBps.selector, 10_001));
        EpochMath.fillStable(1, 1, 1, 1, 10_001);
    }

    function testFuzz_fillStable_neverBreachesMinJunior(
        uint64 depS,
        uint64 s,
        uint64 j,
        uint64 depJ,
        uint16 minJuniorBps
    ) public pure {
        minJuniorBps = uint16(bound(minJuniorBps, 1000, 5000));
        (uint256 fill, uint256 ratio) = EpochMath.fillStable(depS, s, j, depJ, minJuniorBps);
        assertLe(fill, depS);
        assertLe(ratio, F);
        if (depS == 0) {
            assertEq(ratio, F);
            return;
        }
        // Applying the whole fill keeps J' / (S + fill + J') >= minJunior unless S already breached it.
        uint256 jPost = uint256(j) + depJ;
        uint256 maxS = jPost * (10_000 - minJuniorBps) / minJuniorBps;
        if (fill > 0) assertLe(uint256(s) + fill, maxS);
        // a rounded-down ratio applied to the deposit never fills more than `fill`
        assertLe(EpochMath.userFilledValue(depS, ratio), fill);
        assertEq(ratio == F, fill == depS);
    }

    // ─── userFilledValue / refundAmount ──────────────────────────────────────────────────────────

    function test_userFilledValue_and_refund_split() public pure {
        assertEq(EpochMath.userFilledValue(40e6, 0.5e18), 20e6);
        assertEq(EpochMath.refundAmount(40e6, 0.5e18), 20e6);
        assertEq(EpochMath.refundAmount(40e6, F), 0);
        assertEq(EpochMath.userFilledValue(40e6, 0), 0);
        assertEq(EpochMath.refundAmount(40e6, 0), 40e6);
    }

    function testFuzz_filledPlusRefund_neverExceedsDeposit(
        uint96 amount,
        uint64 ratio
    ) public pure {
        ratio = uint64(bound(ratio, 0, F));
        assertLe(EpochMath.userFilledValue(amount, ratio) + EpochMath.refundAmount(amount, ratio), amount);
    }

    function test_refundAmount_ratioAboveBase_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(EpochMath.FractionAboveBase.selector, F + 1));
        EpochMath.refundAmount(1, F + 1);
    }

    // ─── outflowFraction / portion / proRata ─────────────────────────────────────────────────────

    function test_outflowFraction_basic() public pure {
        assertEq(EpochMath.outflowFraction(25, 100), 0.25e18);
        assertEq(EpochMath.outflowFraction(1, 3), 333_333_333_333_333_333); // rounds down
        assertEq(EpochMath.outflowFraction(0, 100), 0);
    }

    function test_outflowFraction_emptyPool_isZero() public pure {
        assertEq(EpochMath.outflowFraction(50, 0), 0);
    }

    function test_outflowFraction_outflowAbovePool_clampsToOne() public pure {
        assertEq(EpochMath.outflowFraction(101, 100), F);
    }

    function testFuzz_outflowFraction_neverAboveOne(
        uint128 outflow,
        uint128 pool
    ) public pure {
        assertLe(EpochMath.outflowFraction(outflow, pool), F);
    }

    function test_portion_roundsDown() public pure {
        assertEq(EpochMath.portion(10, 0.25e18), 2); // 2.5 -> 2
        assertEq(EpochMath.portion(10, F), 10);
        assertEq(EpochMath.portion(10, 0), 0);
    }

    function test_portion_fractionAboveBase_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(EpochMath.FractionAboveBase.selector, F + 1));
        EpochMath.portion(10, F + 1);
    }

    function test_proRata_roundsDown_and_zeroTotal() public pure {
        assertEq(EpochMath.proRata(100, 1, 3), 33);
        assertEq(EpochMath.proRata(100, 3, 3), 100);
        assertEq(EpochMath.proRata(100, 5, 0), 0);
    }

    function testFuzz_proRata_partsNeverExceedWhole(
        uint96 amount,
        uint64 a,
        uint64 b
    ) public pure {
        uint256 total = uint256(a) + b;
        if (total == 0) return;
        assertLe(EpochMath.proRata(amount, a, total) + EpochMath.proRata(amount, b, total), amount);
    }

    function testFuzz_portion_neverExceedsInput(
        uint128 amount,
        uint64 fraction
    ) public pure {
        fraction = uint64(bound(fraction, 0, F));
        assertLe(EpochMath.portion(amount, fraction), amount);
    }

    function testFuzz_pps_isFlooredDisplayPrice(
        uint96 claim,
        uint96 supply
    ) public pure {
        uint256 p = EpochMath.pps(claim, supply, V);
        uint256 den = uint256(supply) + V;
        assertLe(p * den, (uint256(claim) + 1) * 1e18);
        assertGt((p + 1) * den, (uint256(claim) + 1) * 1e18);
    }

    // ─── ADR-026: offset depends on the quote token's decimals ───────────────────────────────────

    function test_offsetFor_sixDecimals_isTwelve() public pure {
        assertEq(EpochMath.offsetFor(6), 12);
        assertEq(EpochMath.virtualSharesFor(12), V6);
    }

    function test_offsetFor_eighteenDecimals_isFloor() public pure {
        assertEq(EpochMath.offsetFor(18), 6);
        assertEq(EpochMath.virtualSharesFor(6), V);
    }

    function test_offsetFor_floorsAtSix() public pure {
        assertEq(EpochMath.offsetFor(13), 6); // 18 - 13 = 5 < 6
        assertEq(EpochMath.offsetFor(12), 6);
        assertEq(EpochMath.offsetFor(8), 10);
        assertEq(EpochMath.offsetFor(0), 18);
    }

    function test_offsetFor_revertsAboveEighteen() public {
        vm.expectRevert(abi.encodeWithSelector(EpochMath.QuoteDecimalsTooLarge.selector, uint8(19)));
        this.callOffsetFor(19);
    }

    function callOffsetFor(
        uint8 d
    ) external pure returns (uint8) {
        return EpochMath.offsetFor(d);
    }

    function testFuzz_offsetFor_matchesFormula(
        uint8 d
    ) public pure {
        d = uint8(bound(d, 0, 18));
        uint256 expected = 18 - d;
        if (expected < 6) expected = 6;
        assertEq(EpochMath.offsetFor(d), expected);
    }

    function test_sixDecimalQuote_oneWholeTokenMintsOneWholeShare() public pure {
        // 1 USDC = 1e6 raw units; an empty tranche must mint 1e18 share-wei = 1 share.
        assertEq(EpochMath.sharesFor(1e6, 0, 0, V6), 1e18);
        assertEq(EpochMath.valueFor(1e18, 0, 0, V6), 1e6);
    }

    function test_sixDecimalQuote_wipedTranche_stillPricesAndAcceptsDeposits() public pure {
        uint256 supply = 100e6 * V6;
        uint256 shares = EpochMath.sharesFor(50e6, 0, supply, V6);
        assertGt(shares, 0);
        assertEq(EpochMath.valueFor(supply, 0, supply, V6), 0);
        uint256 back = EpochMath.valueFor(shares, 50e6, supply + shares, V6);
        assertLe(back, 50e6);
        assertGe(back, 50e6 - 1);
    }

    function test_eighteenDecimalQuote_oneWholeTokenMintsOffsetMultiple() public pure {
        // 1 token = 1e18 raw units; offset 6 mints 1e24 share-wei (1e6 shares).
        assertEq(EpochMath.sharesFor(1e18, 0, 0, V), 1e24);
        assertEq(EpochMath.valueFor(1e24, 0, 0, V), 1e18);
    }

    /// @dev Round-trip and I-10 hold for both quote decimals the product supports.
    function testFuzz_roundTrip_bothDecimals(
        uint96 claim,
        uint96 value,
        bool sixDecimals
    ) public pure {
        uint256 v = sixDecimals ? V6 : V;
        uint256 supply = uint256(claim) * v;
        uint256 shares = EpochMath.sharesFor(value, claim, supply, v);
        assertLe(EpochMath.valueFor(shares, claim, supply, v), value);
        assertLe(EpochMath.valueFor(supply, claim, supply, v), claim);
    }
}
