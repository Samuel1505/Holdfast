// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {BpsMath} from "src/libraries/BpsMath.sol";

contract PriceMathTest is Test {
    uint160 internal constant Q96 = 79_228_162_514_264_337_593_543_950_336; // 2^96, price 1.0

    // ─── priceX96 / valueInQuote ─────────────────────────────────────────────────────────────────

    function test_priceX96_atParity_isQ96() public pure {
        assertEq(PriceMath.priceX96(Q96), Q96);
    }

    function test_valueInQuote_atParity_sumsAmounts() public pure {
        assertEq(PriceMath.valueInQuote(1000, 234, Q96), 1234);
    }

    function test_valueInQuote_priceFour_quadruplesToken0() public pure {
        // sqrtP = 2 * 2^96 -> price 4 token1 per token0
        assertEq(PriceMath.valueInQuote(1000, 5, 2 * Q96), 4005);
    }

    function test_valueInQuote_zeroAmounts_isZero() public pure {
        assertEq(PriceMath.valueInQuote(0, 0, Q96), 0);
    }

    function test_valueInQuote_mixedDecimals_ethUsdc() public pure {
        // 1 ETH (18 dec) = 2000 USDC (6 dec): raw price = 2000e6 / 1e18 = 2e-9; sqrt = 4.4721359e-5.
        uint160 sqrtP = uint160(FullMath.mulDiv(Q96, 44_721_359, 1e12));
        uint256 value = PriceMath.valueInQuote(1e18, 0, sqrtP);
        assertApproxEqRel(value, 2000e6, 1e12);
    }

    function test_valueInQuote_atMinSqrtPrice_roundsDownToZero() public pure {
        assertEq(PriceMath.valueInQuote(1e18, 0, TickMath.MIN_SQRT_PRICE), 0);
        assertEq(PriceMath.valueInQuote(0, 77, TickMath.MIN_SQRT_PRICE), 77);
    }

    function test_valueInQuote_atMaxSqrtPrice_isLarge() public pure {
        assertGt(PriceMath.valueInQuote(1, 0, TickMath.MAX_SQRT_PRICE), 1e38);
    }

    function testFuzz_valueInQuote_roundsDown_neverExceedsExact(
        uint96 a0,
        uint96 a1,
        uint160 sqrtP
    ) public pure {
        sqrtP = uint160(bound(sqrtP, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        uint256 v = PriceMath.valueInQuote(a0, a1, sqrtP);
        // exact = a0 * sqrtP^2 / 2^192 + a1 evaluated with the two chained floors; each floor loses < 1 unit
        // of the next stage, so the result is within [exact - ceil(sqrtP/2^96) - 1, exact]. Check the upper bound
        // against a bound computed with no intermediate floor via mulDiv on the squared price in 2 steps up.
        uint256 up = FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(a0, sqrtP, Q96), sqrtP, Q96) + a1;
        assertLe(v, up);
    }

    function testFuzz_valueInQuote_monotoneInToken0(
        uint96 a0,
        uint96 extra,
        uint160 sqrtP
    ) public pure {
        sqrtP = uint160(bound(sqrtP, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        assertLe(PriceMath.valueInQuote(a0, 0, sqrtP), PriceMath.valueInQuote(uint256(a0) + extra, 0, sqrtP));
    }

    // ─── swapValue / oracleQuote / oracleMinOut ──────────────────────────────────────────────────

    function test_swapValue_token1Input_isIdentity() public pure {
        assertEq(PriceMath.swapValue(999, false, 3 * Q96), 999);
    }

    function test_swapValue_token0Input_roundsUp() public pure {
        // price 1 and amount 1 -> exactly 1; fractional case: sqrtP slightly above Q96 so value rounds up
        assertEq(PriceMath.swapValue(1000, true, 2 * Q96), 4000);
        // Each of the two chained divisions rounds up (2, then 3): conservative, never below the exact 1.0000...
        assertEq(PriceMath.swapValue(1, true, Q96 + 1), 3);
    }

    function test_oracleQuote_directions() public pure {
        assertEq(PriceMath.oracleQuote(1000, true, 2 * Q96), 4000); // token0 -> token1 at price 4
        assertEq(PriceMath.oracleQuote(4000, false, 2 * Q96), 1000); // token1 -> token0 at price 4
        assertEq(PriceMath.oracleQuote(7, false, 2 * Q96), 1); // 7 / 4 = 1.75 -> 1 (rounds down)
    }

    function test_oracleQuote_zeroPrice_reverts() public {
        vm.expectRevert(PriceMath.ZeroSqrtPrice.selector);
        PriceMath.oracleQuote(1, false, 0);
    }

    function test_oracleMinOut_appliesSlippage_roundsUp() public pure {
        // 1000 token0 at price 1 -> quote 1000; 30 bps slippage -> 997 exactly
        assertEq(PriceMath.oracleMinOut(1000, true, Q96, 30), 997);
        // 1001 * 9970 / 10000 = 998.0 -> exact; 1003 * 9970 / 10000 = 999.99 -> rounds up to 1000
        assertEq(PriceMath.oracleMinOut(1003, true, Q96, 30), 1000);
        assertEq(PriceMath.oracleMinOut(1000, true, Q96, 0), 1000);
        assertEq(PriceMath.oracleMinOut(1000, true, Q96, 10_000), 0);
    }

    function test_oracleMinOut_slippageAboveBase_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(BpsMath.BpsAboveBase.selector, 10_001));
        PriceMath.oracleMinOut(1000, true, Q96, 10_001);
    }

    function testFuzz_oracleMinOut_neverExceedsQuote(
        uint96 amountIn,
        bool zeroForOne,
        uint160 sqrtP,
        uint16 slip
    ) public pure {
        sqrtP = uint160(bound(sqrtP, 2 ** 80, 2 ** 112)); // keeps both directions within 256 bits
        slip = uint16(bound(slip, 0, 10_000));
        uint256 quote = PriceMath.oracleQuote(amountIn, zeroForOne, sqrtP);
        uint256 minOut = PriceMath.oracleMinOut(amountIn, zeroForOne, sqrtP, slip);
        assertLe(minOut, quote);
        if (slip == 0) assertEq(minOut, quote);
        assertGe(minOut, BpsMath.mulBpsDown(quote, BpsMath.complementBps(slip)));
    }

    function testFuzz_swapValue_roundsUpAboveQuote(
        uint96 amountIn,
        uint160 sqrtP
    ) public pure {
        sqrtP = uint160(bound(sqrtP, 2 ** 80, 2 ** 112));
        assertGe(PriceMath.swapValue(amountIn, true, sqrtP), PriceMath.oracleQuote(amountIn, true, sqrtP));
    }

    // ─── deviationBps ────────────────────────────────────────────────────────────────────────────

    function test_deviationBps_equalPrices_isZero() public pure {
        assertEq(PriceMath.deviationBps(Q96, Q96), 0);
    }

    function test_deviationBps_onePercentUp() public pure {
        // +100 ticks is a price ratio of 1.0001^100 = 1.010049..., i.e. about 100.5 bps -> rounded up to 101
        uint160 oracle = TickMath.getSqrtPriceAtTick(0);
        uint160 spot = TickMath.getSqrtPriceAtTick(100);
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        assertEq(dev, 101);
    }

    function test_deviationBps_oneTickDown_isRelativeToOracle() public pure {
        uint160 oracle = TickMath.getSqrtPriceAtTick(0);
        uint160 spot = TickMath.getSqrtPriceAtTick(-100);
        // price falls by 1 - 1.0001^-100 = 0.9950... percent: just under 100 bps -> rounded up to 100
        assertEq(PriceMath.deviationBps(spot, oracle), 100);
    }

    function test_deviationBps_spotFarBelowOracle_isAtMostBase() public pure {
        assertLe(PriceMath.deviationBps(TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1), 10_000);
        assertEq(PriceMath.deviationBps(TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1), 10_000);
    }

    function test_deviationBps_spotFarAboveOracle_saturates() public pure {
        assertEq(PriceMath.deviationBps(TickMath.MAX_SQRT_PRICE - 1, TickMath.MIN_SQRT_PRICE), type(uint256).max);
    }

    function test_deviationBps_zeroPrices_revert() public {
        vm.expectRevert(PriceMath.ZeroSqrtPrice.selector);
        PriceMath.deviationBps(0, Q96);
        vm.expectRevert(PriceMath.ZeroSqrtPrice.selector);
        PriceMath.deviationBps(Q96, 0);
    }

    function testFuzz_deviationBps_roundsUp_withinOneOfExact(
        uint160 spot,
        uint160 oracle
    ) public pure {
        spot = uint160(bound(spot, TickMath.MIN_SQRT_PRICE, 2 ** 96));
        oracle = uint160(bound(oracle, TickMath.MIN_SQRT_PRICE, 2 ** 96));
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        (uint256 hi, uint256 lo) = spot >= oracle ? (uint256(spot), uint256(oracle)) : (uint256(oracle), uint256(spot));
        // exact |spot^2 - oracle^2| * BPS / oracle^2, rounded up (all terms < 2^206)
        uint256 exact = FullMath.mulDivRoundingUp((hi * hi - lo * lo), BpsMath.BPS, uint256(oracle) * uint256(oracle));
        assertGe(dev, exact); // never understated
        assertLe(dev - exact, 1); // double rounding adds at most one bps
    }

    function testFuzz_deviationBps_zeroIffEqual(
        uint160 a,
        uint160 b
    ) public pure {
        a = uint160(bound(a, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        b = uint160(bound(b, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        if (a == b) assertEq(PriceMath.deviationBps(a, b), 0);
        else assertGt(PriceMath.deviationBps(a, b), 0);
    }

    function testFuzz_priceX96_matchesSquareAndMonotone(
        uint160 a,
        uint160 b
    ) public pure {
        a = uint160(bound(a, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        b = uint160(bound(b, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        assertEq(PriceMath.priceX96(a), FullMath.mulDiv(a, a, Q96));
        if (a <= b) assertLe(PriceMath.priceX96(a), PriceMath.priceX96(b));
    }

    function testFuzz_oracleQuote_roundTripNeverGains(
        uint96 amount,
        uint160 sqrtP
    ) public pure {
        sqrtP = uint160(bound(sqrtP, 2 ** 80, 2 ** 112));
        uint256 token1 = PriceMath.oracleQuote(amount, true, sqrtP);
        // converting back can only lose to rounding, never gain
        assertLe(PriceMath.oracleQuote(token1, false, sqrtP), amount);
    }

    // ─── deviationBps reports PRICE deviation, not sqrt deviation (ADR-025) ──────────────────────

    /// @dev Reference: exact price deviation in bps, rounded down, from the squared roots (valid below 2^127).
    function _exactPriceDeviationBpsFloor(
        uint256 spot,
        uint256 oracle
    ) internal pure returns (uint256) {
        (uint256 hi, uint256 lo) = spot >= oracle ? (spot, oracle) : (oracle, spot);
        return FullMath.mulDiv(hi * hi - lo * lo, BpsMath.BPS, oracle * oracle);
    }

    function test_deviationBps_isPriceDeviation_notSqrtDeviation_atParity() public pure {
        // Price +1.0% means the root rises by only ~0.4988%. A sqrt-deviation implementation would report ~50.
        uint160 oracle = Q96;
        uint160 spot = uint160(FullMath.mulDiv(Q96, 1_004_988, 1_000_000)); // sqrt(1.01) ~ 1.004988
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        assertGe(dev, 99);
        assertLe(dev, 101);
    }

    function test_deviationBps_isPriceDeviation_atLowExtremePrice() public pure {
        uint160 oracle = TickMath.MIN_SQRT_PRICE * 1000; // price near 1e-12 of the minimum
        uint160 spot = uint160(FullMath.mulDiv(oracle, 1_004_988, 1_000_000));
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        // Integer roots this small lose precision, so compare to the exact figure computed from the same inputs.
        uint256 exact = _exactPriceDeviationBpsFloor(spot, oracle);
        assertGe(dev, exact);
        assertLe(dev, exact + 1);
        assertGe(dev, 99);
        assertLe(dev, 101);
    }

    function test_deviationBps_isPriceDeviation_atHighExtremePrice() public pure {
        uint160 oracle = uint160(2 ** 120); // price 2^48 token1 per token0 raw
        uint160 spot = uint160(FullMath.mulDiv(oracle, 1_004_988, 1_000_000));
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        assertGe(dev, 99);
        assertLe(dev, 101);
    }

    function test_deviationBps_spotBelowOracle_isMeasuredOnOraclePrice() public pure {
        // Price -1.0% against the oracle: root falls to sqrt(0.99).
        uint160 oracle = Q96;
        uint160 spot = uint160(FullMath.mulDiv(Q96, 994_987, 1_000_000)); // sqrt(0.99) ~ 0.994987
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        assertGe(dev, 99);
        assertLe(dev, 101);
    }

    /// @dev Fuzzed across the full practical range, including both extremes, against the exact price deviation.
    function testFuzz_deviationBps_equalsExactPriceDeviation_acrossAllPrices(
        uint160 spot,
        uint160 oracle
    ) public pure {
        spot = uint160(bound(spot, TickMath.MIN_SQRT_PRICE, 2 ** 127 - 1));
        oracle = uint160(bound(oracle, TickMath.MIN_SQRT_PRICE, 2 ** 127 - 1));
        uint256 dev = PriceMath.deviationBps(spot, oracle);
        if (spot > oracle && (uint256(spot) >> 64) >= uint256(oracle)) {
            assertEq(dev, type(uint256).max); // saturation region: any bound rejects it
            return;
        }
        uint256 exactFloor = _exactPriceDeviationBpsFloor(spot, oracle);
        assertGe(dev, exactFloor); // never understated
        assertLe(dev, exactFloor + 1); // at most 1 bps above exact
    }

    // ─── isFresh (ADR-018: the vault owns staleness) ─────────────────────────────────────────────

    function test_isFresh_acceptsAgeUpToAndIncludingMax() public pure {
        assertTrue(PriceMath.isFresh(Q96, 1000, 1000, 3600));
        assertTrue(PriceMath.isFresh(Q96, 1000, 4600, 3600));
        assertFalse(PriceMath.isFresh(Q96, 1000, 4601, 3600));
    }

    function test_isFresh_rejectsZeroPriceAndFutureTimestamps() public pure {
        assertFalse(PriceMath.isFresh(0, 1000, 1000, 3600));
        assertFalse(PriceMath.isFresh(Q96, 1001, 1000, 3600));
    }

    function testFuzz_isFresh_matchesDefinition(
        uint160 p,
        uint64 updatedAt,
        uint64 nowTs,
        uint32 maxAge
    ) public pure {
        bool expected = p != 0 && updatedAt <= nowTs && uint256(nowTs) - updatedAt <= maxAge;
        assertEq(PriceMath.isFresh(p, updatedAt, nowTs, maxAge), expected);
    }

    // ─── swapPriceLimit (ADR-032) ────────────────────────────────────────────────────────────────

    uint160 internal constant PX = 2 ** 96;

    function test_swapPriceLimit_slippageAboveFee_putsTheLimitBelowForATokenZeroSale() public pure {
        uint160 limit = PriceMath.swapPriceLimit(PX, true, 500, 30); // fee 0.05% < slippage 0.30%
        assertLt(limit, PX);
        assertGt(limit, PX - PX / 100, "within 1% of the oracle in root terms");
    }

    function test_swapPriceLimit_slippageAboveFee_putsTheLimitAboveForATokenOneSale() public pure {
        uint160 limit = PriceMath.swapPriceLimit(PX, false, 500, 30);
        assertGt(limit, PX);
        assertLt(limit, PX + PX / 100);
    }

    function test_swapPriceLimit_feeAboveSlippage_putsTheLimitOnTheOtherSideOfTheOracle() public pure {
        assertGt(
            PriceMath.swapPriceLimit(PX, true, 10_000, 30),
            PX,
            "a 1% fee leaves no room: the pool must pay better than the oracle"
        );
        assertLt(PriceMath.swapPriceLimit(PX, false, 10_000, 30), PX);
    }

    function test_swapPriceLimit_feeOfOneHundredPercent_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(PriceMath.InvalidRefFee.selector, uint24(1_000_000)));
        PriceMath.swapPriceLimit(PX, true, 1_000_000, 30);
    }

    function test_swapPriceLimit_slippageAboveBase_reverts() public {
        vm.expectRevert();
        PriceMath.swapPriceLimit(PX, true, 500, 10_001);
    }

    function test_swapPriceLimit_isClampedInsideThePoolBounds() public pure {
        uint160 lo = PriceMath.swapPriceLimit(TickMath.MIN_SQRT_PRICE + 1, true, 500, 300);
        assertGt(lo, TickMath.MIN_SQRT_PRICE);
        uint160 hi = PriceMath.swapPriceLimit(TickMath.MAX_SQRT_PRICE - 1, false, 500, 300);
        assertLt(hi, TickMath.MAX_SQRT_PRICE);
    }

    /// @dev The property the limit exists for: every unit executes at no worse than the limit price, net of the pool's fee, and
    ///      that is at least the oracle price less the slippage bound. Checked in exact integer arithmetic.
    function testFuzz_swapPriceLimit_guaranteesTheOracleBound(
        uint160 sqrtP,
        bool zeroForOne,
        uint24 fee,
        uint16 slip
    ) public pure {
        sqrtP = uint160(bound(uint256(sqrtP), 2 ** 64, uint256(TickMath.MAX_SQRT_PRICE) / 4));
        fee = uint24(bound(uint256(fee), 0, 999_999));
        slip = uint16(bound(uint256(slip), 0, 10_000));
        uint160 limit = PriceMath.swapPriceLimit(sqrtP, zeroForOne, fee, slip);
        // A clamped limit only arises where the fee leaves no room at all (the limit would lie outside the pool's price range);
        // it is then on the wrong side of any real pool price, and the engine skips the swap, so the bound is vacuous.
        vm.assume(limit > TickMath.MIN_SQRT_PRICE + 1 && limit < TickMath.MAX_SQRT_PRICE - 1);

        // zeroForOne: limitPrice * (1 - fee) >= oraclePrice * (1 - slip); token1 input: the same with the roles swapped, since
        // the output per input is 1 / price. Compared as price ratios scaled by 1e18, from the root ratio, so nothing overflows.
        uint256 rootRatio = FullMath.mulDiv(zeroForOne ? limit : sqrtP, 1e18, zeroForOne ? sqrtP : limit);
        uint256 priceRatio = FullMath.mulDiv(rootRatio, rootRatio, 1e18);
        uint256 lhs = priceRatio * (1_000_000 - uint256(fee)) * 10_000;
        uint256 rhs = 1e18 * (10_000 - uint256(slip)) * 1_000_000;
        // The limit is an integer root rounded in the safe direction; allow one part per billion for the flooring of the
        // ratios.
        assertGe(lhs + lhs / 1e9, rhs, "average output >= oracleMinOut by construction");
    }
}
