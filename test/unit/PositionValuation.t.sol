// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {FrozenPosition} from "src/types/HoldfastTypes.sol";

contract PositionValuationTest is Test {
    uint160 internal constant Q96 = 79_228_162_514_264_337_593_543_950_336;

    // ─── amountsAt: in range, below, above ───────────────────────────────────────────────────────

    function test_amountsAt_inRange_bothTokens() public pure {
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(Q96, -600, 600, 1e18);
        assertGt(a0, 0);
        assertGt(a1, 0);
        assertApproxEqAbs(a0, a1, 1); // symmetric range around price 1
    }

    function test_amountsAt_belowRange_isAllToken0() public pure {
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(TickMath.getSqrtPriceAtTick(-1200), -600, 600, 1e18);
        assertGt(a0, 0);
        assertEq(a1, 0);
    }

    function test_amountsAt_atLowerEdge_isAllToken0() public pure {
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(TickMath.getSqrtPriceAtTick(-600), -600, 600, 1e18);
        assertGt(a0, 0);
        assertEq(a1, 0);
    }

    function test_amountsAt_aboveRange_isAllToken1() public pure {
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(TickMath.getSqrtPriceAtTick(1200), -600, 600, 1e18);
        assertEq(a0, 0);
        assertGt(a1, 0);
    }

    function test_amountsAt_zeroLiquidity_isZero() public pure {
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(Q96, -600, 600, 0);
        assertEq(a0, 0);
        assertEq(a1, 0);
    }

    function testFuzz_amountsAt_valueContinuousAcrossRangeEdge(
        uint128 liquidity
    ) public pure {
        liquidity = uint128(bound(liquidity, 1e6, type(uint96).max));
        // Just inside and just outside the upper edge differ by at most a few units (no discontinuity).
        uint160 edge = TickMath.getSqrtPriceAtTick(600);
        (uint256 in0, uint256 in1) = PositionValuation.amountsAt(edge - 1, -600, 600, liquidity);
        (uint256 out0, uint256 out1) = PositionValuation.amountsAt(edge + 1, -600, 600, liquidity);
        assertLe(in0, 2);
        assertEq(out0, 0);
        assertApproxEqAbs(in1, out1, 2);
    }

    // ─── uncollectedFee (wraparound) ─────────────────────────────────────────────────────────────

    function test_uncollectedFee_simple() public pure {
        // growth delta of 2^128 per unit liquidity on 5 liquidity -> 5 fee units
        assertEq(PositionValuation.uncollectedFee(2 ** 128 + 7, 7, 5), 5);
    }

    function test_uncollectedFee_zeroLiquidity_isZero() public pure {
        assertEq(PositionValuation.uncollectedFee(2 ** 200, 1, 0), 0);
    }

    function test_uncollectedFee_growthWrapsAround() public pure {
        // current = 5 after wrapping, last = 2^256 - 5: delta = 10 (unchecked subtraction by design)
        uint256 last = type(uint256).max - 4; // 2^256 - 5
        assertEq(PositionValuation.uncollectedFee(5, last, 2 ** 127), 5); // delta 10 * L / 2^128 = 5
    }

    function test_uncollectedFee_roundsDown() public pure {
        assertEq(PositionValuation.uncollectedFee(2 ** 127, 0, 1), 0); // 0.5 -> 0
    }

    function testFuzz_uncollectedFee_matchesWrappedDelta(
        uint256 current,
        uint256 last,
        uint128 liquidity
    ) public pure {
        uint256 delta;
        unchecked {
            delta = current - last;
        }
        uint256 fee = PositionValuation.uncollectedFee(current, last, liquidity);
        // fee * 2^128 <= delta * L < (fee + 1) * 2^128, checked via the high/low split of a 128-bit multiplier.
        if (delta <= type(uint128).max) {
            assertLe(fee * 2 ** 128, delta * uint256(liquidity));
            assertGt((fee + 1) * 2 ** 128, delta * uint256(liquidity));
        } else {
            assertLe(fee, delta); // L < 2^128 => fee < delta
        }
    }

    // ─── valueOf ─────────────────────────────────────────────────────────────────────────────────

    function test_valueOf_sumsPrincipalFeesAndIdle_atOraclePrice() public pure {
        FrozenPosition memory p = FrozenPosition(-600, 600, 1e18, 11, 22);
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(Q96, -600, 600, 1e18);
        uint256 expected = PriceMath.valueInQuote(a0 + 11 + 100, a1 + 22 + 200, Q96);
        assertEq(PositionValuation.valueOf(p, 100, 200, Q96), expected);
    }

    function test_valueOf_emptyPosition_isIdleOnly() public pure {
        FrozenPosition memory p;
        assertEq(PositionValuation.valueOf(p, 5, 7, Q96), 12);
    }

    function testFuzz_valueOf_monotoneInIdleAndAtLeastIdleValue(
        uint96 idle0,
        uint96 idle1,
        uint96 extra,
        uint128 liquidity
    ) public pure {
        FrozenPosition memory p = FrozenPosition(-600, 600, liquidity, 0, 0);
        uint256 base = PositionValuation.valueOf(p, idle0, idle1, Q96);
        assertGe(base, PriceMath.valueInQuote(idle0, idle1, Q96)); // principal only adds
        assertGe(PositionValuation.valueOf(p, uint256(idle0) + extra, idle1, Q96), base);
    }
}

/// @notice Reads against a real PoolManager (TESTING.md §1): `freezePosition` must agree with what v4 itself
///         pays out on a zero-delta poke.
contract PositionValuationPoolTest is Test, Deployers {
    bytes32 internal constant SALT = bytes32(uint256(1));
    int24 internal constant LOWER = -600;
    int24 internal constant UPPER = 600;

    PoolId internal id;

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        (key, id) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: 1e18, salt: SALT}),
            ZERO_BYTES
        );
    }

    function _swap(
        bool zeroForOne,
        int256 amountSpecified
    ) internal {
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function test_freezePosition_noSwaps_hasLiquidityAndZeroFees() public view {
        FrozenPosition memory p =
            PositionValuation.freezePosition(manager, id, address(modifyLiquidityRouter), LOWER, UPPER, SALT);
        assertEq(p.lower, LOWER);
        assertEq(p.upper, UPPER);
        assertEq(p.liquidity, 1e18);
        assertEq(p.fees0, 0);
        assertEq(p.fees1, 0);
    }

    function test_freezePosition_afterSwaps_matchesV4PokeFees() public {
        _swap(true, -1e15);
        _swap(false, -1e15);
        _swap(true, -3e14);

        FrozenPosition memory p =
            PositionValuation.freezePosition(manager, id, address(modifyLiquidityRouter), LOWER, UPPER, SALT);
        assertGt(p.fees0, 0);
        assertGt(p.fees1, 0);

        // A zero-delta poke returns exactly the accrued fees as the caller delta (V4_INTEGRATION.md §5).
        BalanceDelta fees = modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: 0, salt: SALT}), ZERO_BYTES
        );
        assertEq(int256(uint256(p.fees0)), int256(fees.amount0()));
        assertEq(int256(uint256(p.fees1)), int256(fees.amount1()));
    }

    function testFuzz_freezePosition_alwaysMatchesV4PokeFees(
        uint64 amountA,
        uint64 amountB,
        bool firstDirection
    ) public {
        amountA = uint64(bound(amountA, 1e12, 1e16));
        amountB = uint64(bound(amountB, 1e12, 1e16));
        _swap(firstDirection, -int256(uint256(amountA)));
        _swap(!firstDirection, -int256(uint256(amountB)));

        FrozenPosition memory p =
            PositionValuation.freezePosition(manager, id, address(modifyLiquidityRouter), LOWER, UPPER, SALT);
        BalanceDelta fees = modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: 0, salt: SALT}), ZERO_BYTES
        );
        assertEq(int256(uint256(p.fees0)), int256(fees.amount0()));
        assertEq(int256(uint256(p.fees1)), int256(fees.amount1()));
    }

    function test_freezePosition_unknownPosition_isEmpty() public view {
        FrozenPosition memory p =
            PositionValuation.freezePosition(manager, id, address(modifyLiquidityRouter), -1200, 1200, SALT);
        assertEq(p.liquidity, 0);
        assertEq(p.fees0, 0);
        assertEq(p.fees1, 0);
    }
}
