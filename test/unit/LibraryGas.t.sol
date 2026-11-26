// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {BpsMath} from "src/libraries/BpsMath.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {RangeLib} from "src/libraries/RangeLib.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {Grading} from "src/libraries/Grading.sol";
import {Waterfall} from "src/libraries/Waterfall.sol";
import {EpochMath} from "src/libraries/EpochMath.sol";
import {FrozenPosition, RangeTracking} from "src/types/HoldfastTypes.sol";

/// @notice Loop harness: each `bench_*` calls one library function `n` times with a varying argument
///         (so the optimiser can neither fold nor hoist it) and accumulates the result. `bench_loop` is the same
///         loop with a trivial body; subtract it to get the function's own cost (inlined, as in the vault).
contract LibraryGasHarness {
    uint160 internal constant Q96 = 79_228_162_514_264_337_593_543_950_336;

    function bench_loop(
        uint256 a,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += a ^ i;
            }
        }
    }

    function bench_mulBpsDown(
        uint256 a,
        uint256 b,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += BpsMath.mulBpsDown(a ^ i, b);
            }
        }
    }

    function bench_mulBpsUp(
        uint256 a,
        uint256 b,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += BpsMath.mulBpsUp(a ^ i, b);
            }
        }
    }

    function bench_ratioBpsUp(
        uint256 a,
        uint256 b,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += BpsMath.ratioBpsUp(a ^ i, b);
            }
        }
    }

    function bench_valueInQuote(
        uint256 a0,
        uint256 a1,
        uint160 sp,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PriceMath.valueInQuote(a0 ^ i, a1, sp);
            }
        }
    }

    function bench_swapValue(
        uint256 a,
        uint160 sp,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PriceMath.swapValue(a ^ i, true, sp);
            }
        }
    }

    function bench_oracleQuote(
        uint256 a,
        uint160 sp,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PriceMath.oracleQuote(a ^ i, false, sp);
            }
        }
    }

    function bench_oracleMinOut(
        uint256 a,
        uint160 sp,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PriceMath.oracleMinOut(a ^ i, true, sp, 30);
            }
        }
    }

    function bench_deviationBps(
        uint160 spot,
        uint160 oracle,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PriceMath.deviationBps(spot + uint160(i), oracle);
            }
        }
    }

    function bench_alignDown(
        int24 t,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += uint256(uint24(RangeLib.alignDown(t + int24(uint24(i)), 60)));
            }
        }
    }

    function bench_centredRange(
        uint160 sp,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _c(sp + uint160(i));
            }
        }
    }

    function bench_validateRange(
        int24 lo,
        int24 up,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _v(lo, up, i);
            }
        }
    }

    function bench_track(
        uint64 t0,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += RangeLib.track(RangeTracking(true, t0, 0, 5), 10, t0 + uint64(i), -60, 60)
                .cumulativeInRangeSeconds;
            }
        }
    }

    function bench_accrued(
        uint64 t0,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _acc(t0 + uint64(i));
            }
        }
    }

    function bench_amountsAt(
        uint160 sp,
        uint128 liq,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _amt(sp, liq + uint128(i));
            }
        }
    }

    function bench_uncollectedFee(
        uint256 g,
        uint256 last,
        uint128 liq,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PositionValuation.uncollectedFee(g ^ i, last, liq);
            }
        }
    }

    function bench_valueOf(
        uint160 sp,
        uint128 liq,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += PositionValuation.valueOf(FrozenPosition(-600, 600, liq + uint128(i), 11, 22), 100, 200, sp);
            }
        }
    }

    function bench_grade(
        uint256 v0,
        uint256 v1,
        uint256 b0,
        uint256 b1,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += uint256(Grading.grade(v0, v1 ^ i, b0, b1));
            }
        }
    }

    function bench_performanceFee(
        int256 g,
        uint256 bps,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += Grading.performanceFee(g + int256(i), true, bps);
            }
        }
    }

    function bench_skillCover(
        int256 g,
        uint256 ePrev,
        uint256 bond,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _sc(g - int256(i), ePrev, bond);
            }
        }
    }

    function bench_coupon(
        uint256 s0,
        uint256 bps,
        uint256 el,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += Waterfall.coupon(s0 ^ i, bps, el);
            }
        }
    }

    function bench_allocateGain(
        uint256 d1,
        uint256 s0,
        uint256 j0,
        uint256 el,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _al(d1 + i, s0, j0, el);
            }
        }
    }

    function bench_allocateLoss(
        uint256 d1,
        uint256 s0,
        uint256 j0,
        uint256 el,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _al(d1 - i, s0, j0, el);
            }
        }
    }

    function bench_reconcile(
        uint256 a,
        uint256 sIn,
        uint256 e,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _rc(a ^ i, sIn, e);
            }
        }
    }

    function bench_pps(
        uint256 c,
        uint256 su,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.pps(c ^ i, su, 1e6);
            }
        }
    }

    function bench_sharesFor(
        uint256 v,
        uint256 c,
        uint256 su,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.sharesFor(v ^ i, c, su, 1e6);
            }
        }
    }

    function bench_valueFor(
        uint256 sh,
        uint256 c,
        uint256 su,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.valueFor(sh ^ i, c, su, 1e6);
            }
        }
    }

    function bench_fillStable(
        uint256 dS,
        uint256 sIn,
        uint256 j,
        uint256 dJ,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += _fs(dS ^ i, sIn, j, dJ);
            }
        }
    }

    function bench_refundAmount(
        uint256 amt,
        uint256 r,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.refundAmount(amt ^ i, r);
            }
        }
    }

    function bench_outflowFraction(
        uint256 o,
        uint256 pool,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.outflowFraction(o ^ i, pool);
            }
        }
    }

    function bench_portion(
        uint256 amt,
        uint256 f,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.portion(amt ^ i, f);
            }
        }
    }

    function bench_proRata(
        uint256 amt,
        uint256 part,
        uint256 tot,
        uint256 n
    ) external pure returns (uint256 acc) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                acc += EpochMath.proRata(amt ^ i, part, tot);
            }
        }
    }

    function _c(
        uint160 sp
    ) internal pure returns (uint256) {
        (int24 lo, int24 up) = RangeLib.centredRange(sp, 60, 120);
        return uint256(uint24(up - lo));
    }

    function _v(
        int24 lo,
        int24 up,
        uint256 i
    ) internal pure returns (uint256) {
        RangeLib.validateRange(lo, up, 60, 120, 4000);
        return i;
    }

    function _acc(
        uint64 nowTs
    ) internal pure returns (uint256) {
        (,, uint64 secs) = RangeLib.accrued(RangeTracking(true, 100, 0, 5), nowTs);
        return secs;
    }

    function _amt(
        uint160 sp,
        uint128 liq
    ) internal pure returns (uint256) {
        (uint256 a0, uint256 a1) = PositionValuation.amountsAt(sp, -600, 600, liq);
        return a0 + a1;
    }

    function _sc(
        int256 g,
        uint256 ePrev,
        uint256 bond
    ) internal pure returns (uint256) {
        (uint256 e, uint256 b, uint256 u) = Grading.skillCover(g, ePrev, bond, true, 10_000);
        return e + b + u;
    }

    function _al(
        uint256 d1,
        uint256 s0,
        uint256 j0,
        uint256 el
    ) internal pure returns (uint256) {
        (uint256 s1, uint256 j1) = Waterfall.allocate(d1, s0, j0, 500, el);
        return s1 + j1;
    }

    function _rc(
        uint256 a,
        uint256 sIn,
        uint256 e
    ) internal pure returns (uint256) {
        (uint256 s1, uint256 j, uint256 cut) = Waterfall.reconcile(a, sIn, e);
        return s1 + j + cut;
    }

    function _fs(
        uint256 dS,
        uint256 sIn,
        uint256 j,
        uint256 dJ
    ) internal pure returns (uint256) {
        (uint256 f, uint256 r) = EpochMath.fillStable(dS, sIn, j, dJ, 2000);
        return f + r;
    }

    function freezePosition(
        IPoolManager pm,
        PoolId id,
        address owner,
        bytes32 salt
    ) external view returns (FrozenPosition memory) {
        return PositionValuation.freezePosition(pm, id, owner, -600, 600, salt);
    }
}

/// @title LibraryGasTest
/// @notice Per-function gas written to `snapshots/<Library>.json` (M1 report). Each value is
///         `(gas of N looped calls - gas of the empty loop) / N` with `N = 64`: the cost of the function body as
///         inlined into the vault, excluding call overhead. Values are rounded down; sub-10 figures are noise.
contract LibraryGasTest is Test, Deployers {
    uint256 internal constant N = 64;
    LibraryGasHarness internal h;
    uint256 internal loopGas;

    uint160 internal sqrtP = 3_543_191_142_285_914_327_220_224; // ETH/USDC-like raw price
    uint160 internal q96 = 79_228_162_514_264_337_593_543_950_336;
    uint256 internal yearOver100 = 31_536_000 / 100;

    function setUp() public {
        h = new LibraryGasHarness();
        h.bench_loop(1, 1); // warm the harness account so measurements exclude the cold-account surcharge
        uint256 g = gasleft();
        h.bench_loop(123_456_789, N);
        loopGas = g - gasleft();
    }

    function _record(
        string memory group,
        string memory name,
        uint256 totalGas
    ) internal {
        uint256 perCall = totalGas > loopGas ? (totalGas - loopGas) / N : 0;
        vm.snapshotValue(group, name, perCall);
    }

    function test_gas_BpsMath_mulBpsDown() public {
        uint256 g = gasleft();
        h.bench_mulBpsDown(123_456_789, 2000, N);
        _record("BpsMath", "mulBpsDown", g - gasleft());
    }

    function test_gas_BpsMath_mulBpsUp() public {
        uint256 g = gasleft();
        h.bench_mulBpsUp(123_456_789, 2000, N);
        _record("BpsMath", "mulBpsUp", g - gasleft());
    }

    function test_gas_BpsMath_ratioBpsUp() public {
        uint256 g = gasleft();
        h.bench_ratioBpsUp(123_456_789, 987_654_321, N);
        _record("BpsMath", "ratioBpsUp", g - gasleft());
    }

    function test_gas_PriceMath_valueInQuote() public {
        uint256 g = gasleft();
        h.bench_valueInQuote(1e18, 2000e6, sqrtP, N);
        _record("PriceMath", "valueInQuote", g - gasleft());
    }

    function test_gas_PriceMath_swapValue() public {
        uint256 g = gasleft();
        h.bench_swapValue(1e18, sqrtP, N);
        _record("PriceMath", "swapValue", g - gasleft());
    }

    function test_gas_PriceMath_oracleQuote() public {
        uint256 g = gasleft();
        h.bench_oracleQuote(2000e6, sqrtP, N);
        _record("PriceMath", "oracleQuote", g - gasleft());
    }

    function test_gas_PriceMath_oracleMinOut() public {
        uint256 g = gasleft();
        h.bench_oracleMinOut(1e18, sqrtP, N);
        _record("PriceMath", "oracleMinOut", g - gasleft());
    }

    function test_gas_PriceMath_deviationBps() public {
        uint256 g = gasleft();
        h.bench_deviationBps(TickMath.getSqrtPriceAtTick(100), TickMath.getSqrtPriceAtTick(0), N);
        _record("PriceMath", "deviationBps", g - gasleft());
    }

    function test_gas_RangeLib_alignDown() public {
        uint256 g = gasleft();
        h.bench_alignDown(-887_000, N);
        _record("RangeLib", "alignDown", g - gasleft());
    }

    function test_gas_RangeLib_centredRange() public {
        uint256 g = gasleft();
        h.bench_centredRange(sqrtP, N);
        _record("RangeLib", "centredRange", g - gasleft());
    }

    function test_gas_RangeLib_validateRange() public {
        uint256 g = gasleft();
        h.bench_validateRange(-120, 120, N);
        _record("RangeLib", "validateRange", g - gasleft());
    }

    function test_gas_RangeLib_track() public {
        uint256 g = gasleft();
        h.bench_track(100, N);
        _record("RangeLib", "track", g - gasleft());
    }

    function test_gas_RangeLib_accrued() public {
        uint256 g = gasleft();
        h.bench_accrued(130, N);
        _record("RangeLib", "accrued", g - gasleft());
    }

    function test_gas_PositionValuation_amountsAt() public {
        uint256 g = gasleft();
        h.bench_amountsAt(q96, 1e18, N);
        _record("PositionValuation", "amountsAt", g - gasleft());
    }

    function test_gas_PositionValuation_uncollectedFee() public {
        uint256 g = gasleft();
        h.bench_uncollectedFee(2 ** 130, 2 ** 129, 1e18, N);
        _record("PositionValuation", "uncollectedFee", g - gasleft());
    }

    function test_gas_PositionValuation_valueOf() public {
        uint256 g = gasleft();
        h.bench_valueOf(q96, 1e18, N);
        _record("PositionValuation", "valueOf", g - gasleft());
    }

    function test_gas_Grading_grade() public {
        uint256 g = gasleft();
        h.bench_grade(999e6, 1005e6, 1e6, 1_010_000, N);
        _record("Grading", "grade", g - gasleft());
    }

    function test_gas_Grading_performanceFee() public {
        uint256 g = gasleft();
        h.bench_performanceFee(10_950_000, 2000, N);
        _record("Grading", "performanceFee", g - gasleft());
    }

    function test_gas_Grading_skillCover() public {
        uint256 g = gasleft();
        h.bench_skillCover(-5e6, 2_190_000, 30e6, N);
        _record("Grading", "skillCover", g - gasleft());
    }

    function test_gas_Waterfall_coupon() public {
        uint256 g = gasleft();
        h.bench_coupon(800e6, 500, yearOver100, N);
        _record("Waterfall", "coupon", g - gasleft());
    }

    function test_gas_Waterfall_allocateGain() public {
        uint256 g = gasleft();
        h.bench_allocateGain(1010e6, 800e6, 200e6, yearOver100, N);
        _record("Waterfall", "allocateGain", g - gasleft());
    }

    function test_gas_Waterfall_allocateLoss() public {
        uint256 g = gasleft();
        h.bench_allocateLoss(750e6, 800e6, 200e6, yearOver100, N);
        _record("Waterfall", "allocateLoss", g - gasleft());
    }

    function test_gas_Waterfall_reconcile() public {
        uint256 g = gasleft();
        h.bench_reconcile(1000e6, 800e6, 2e6, N);
        _record("Waterfall", "reconcile", g - gasleft());
    }

    function test_gas_EpochMath_pps() public {
        uint256 g = gasleft();
        h.bench_pps(100e6, 100e12, N);
        _record("EpochMath", "pps", g - gasleft());
    }

    function test_gas_EpochMath_sharesFor() public {
        uint256 g = gasleft();
        h.bench_sharesFor(50e6, 100e6, 100e12, N);
        _record("EpochMath", "sharesFor", g - gasleft());
    }

    function test_gas_EpochMath_valueFor() public {
        uint256 g = gasleft();
        h.bench_valueFor(50e12, 100e6, 100e12, N);
        _record("EpochMath", "valueFor", g - gasleft());
    }

    function test_gas_EpochMath_fillStable() public {
        uint256 g = gasleft();
        h.bench_fillStable(400e6, 800e6, 200e6, 50e6, N);
        _record("EpochMath", "fillStable", g - gasleft());
    }

    function test_gas_EpochMath_refundAmount() public {
        uint256 g = gasleft();
        h.bench_refundAmount(40e6, 0.5e18, N);
        _record("EpochMath", "refundAmount", g - gasleft());
    }

    function test_gas_EpochMath_outflowFraction() public {
        uint256 g = gasleft();
        h.bench_outflowFraction(25e6, 1000e6, N);
        _record("EpochMath", "outflowFraction", g - gasleft());
    }

    function test_gas_EpochMath_portion() public {
        uint256 g = gasleft();
        h.bench_portion(1e18, 0.25e18, N);
        _record("EpochMath", "portion", g - gasleft());
    }

    function test_gas_EpochMath_proRata() public {
        uint256 g = gasleft();
        h.bench_proRata(1000e6, 3e18, 7e18, N);
        _record("EpochMath", "proRata", g - gasleft());
    }

    /// @dev State-reading helper: single cold call against a real PoolManager (storage reads are cold at the
    ///      first freeze of a period), measured with `snapshotGasLastCall`; includes ~0.7k of call overhead.
    function test_gas_PositionValuation_freezePosition() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        PoolId id;
        (key, id) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        bytes32 salt = bytes32(uint256(1));
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1e18, salt: salt}), ZERO_BYTES
        );
        h.freezePosition(manager, id, address(modifyLiquidityRouter), salt);
        vm.snapshotGasLastCall("PositionValuation", "freezePosition");
    }
}
