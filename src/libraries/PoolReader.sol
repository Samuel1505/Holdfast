// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {FrozenPosition} from "../types/HoldfastTypes.sol";
import {PositionValuation} from "./PositionValuation.sol";

/// @title PoolReader
/// @notice Reads everything the period freeze needs about two positions of one pool in a single
///         `IExtsload.extsload(bytes32[])` call, and decodes it.
/// @dev ADR-027, V4_INTEGRATION.md §5. The freeze runs inside a trader's swap, so it may not call a state-changing
///      PoolManager function and must be cheap: one external call replaces the ~30 separate `extsload` calls the
///      per-field `StateLibrary` accessors would make. Slots come from `StateLibrary`'s own derivation helpers and
///      the fee-growth-inside arithmetic mirrors `StateLibrary.getFeeGrowthInside`; `PoolReader.t.sol` asserts
///      equality with `PositionValuation.freezePosition` (which uses `StateLibrary`) on live pool state.
///
///      Slot layout of the batch (`FREEZE_SLOT_COUNT = 17`):
///      `0` slot0 · `1,2` global fee growth · `3..5` position A (liquidity, last0, last1) · `6..8` position B ·
///      `9,10` A lower tick outside growth · `11,12` A upper · `13,14` B lower · `15,16` B upper.
library PoolReader {
    /// @notice A position's identity inside the pool, apart from its owner.
    struct PositionKey {
        int24 lower;
        int24 upper;
        bytes32 salt;
    }

    /// @notice Number of slots in one freeze batch.
    uint256 internal constant FREEZE_SLOT_COUNT = 17;

    /// @notice `decodeFreeze` was given a batch of the wrong length.
    /// @param got Words supplied.
    /// @param expected Words required (`FREEZE_SLOT_COUNT`).
    error UnexpectedWordCount(uint256 got, uint256 expected);

    /// @notice The storage slots of one freeze batch, in the layout documented on this library.
    /// @param poolId The pool.
    /// @param owner Owner of both positions (the vault).
    /// @param a First position.
    /// @param b Second position.
    /// @return slots The 17 slots to pass to `extsload`.
    function freezeSlots(
        PoolId poolId,
        address owner,
        PositionKey memory a,
        PositionKey memory b
    ) internal pure returns (bytes32[] memory slots) {
        slots = new bytes32[](FREEZE_SLOT_COUNT);
        bytes32 state = StateLibrary._getPoolStateSlot(poolId);
        slots[0] = state;
        slots[1] = bytes32(uint256(state) + StateLibrary.FEE_GROWTH_GLOBAL0_OFFSET);
        slots[2] = bytes32(uint256(state) + StateLibrary.FEE_GROWTH_GLOBAL0_OFFSET + 1);

        _positionSlots(slots, 3, poolId, owner, a);
        _positionSlots(slots, 6, poolId, owner, b);
        _tickSlots(slots, 9, poolId, a.lower);
        _tickSlots(slots, 11, poolId, a.upper);
        _tickSlots(slots, 13, poolId, b.lower);
        _tickSlots(slots, 15, poolId, b.upper);
    }

    /// @notice Decodes a batch returned by `extsload(freezeSlots(...))` into two frozen positions.
    /// @dev Fees are `mulDiv(feeGrowthInside - feeGrowthInsideLast, liquidity, 2^128)`, rounded down, with the
    ///      subtraction unchecked because fee growth wraps by design (ACCOUNTING.md §3.2). A position with no
    ///      liquidity reports zero fees. Reverts `UnexpectedWordCount` for a batch of the wrong length.
    /// @param words The values `extsload` returned, in slot order.
    /// @param a First position.
    /// @param b Second position.
    /// @return positionA First position's ticks, liquidity and uncollected fees.
    /// @return positionB Second position's ticks, liquidity and uncollected fees.
    function decodeFreeze(
        bytes32[] memory words,
        PositionKey memory a,
        PositionKey memory b
    ) internal pure returns (FrozenPosition memory positionA, FrozenPosition memory positionB) {
        if (words.length != FREEZE_SLOT_COUNT) revert UnexpectedWordCount(words.length, FREEZE_SLOT_COUNT);

        int24 tick = _tick(words[0]);
        // Two iterations through one copy of `_decodePosition`: the compiler would otherwise clone it per literal offset
        // (ADR-031a: vault size).
        FrozenPosition[2] memory decoded;
        PositionKey[2] memory keys = [a, b];
        for (uint256 i; i < 2; ++i) {
            decoded[i] = _decodePosition(words, 3 + 3 * i, 9 + 4 * i, 11 + 4 * i, tick, keys[i], words[1], words[2]);
        }
        (positionA, positionB) = (decoded[0], decoded[1]);
    }

    /// @notice Reads and decodes both positions with one external call.
    /// @param poolManager The PoolManager.
    /// @param poolId The pool.
    /// @param owner Owner of both positions.
    /// @param a First position.
    /// @param b Second position.
    /// @return positionA First position.
    /// @return positionB Second position.
    function readFreeze(
        IPoolManager poolManager,
        PoolId poolId,
        address owner,
        PositionKey memory a,
        PositionKey memory b
    ) internal view returns (FrozenPosition memory positionA, FrozenPosition memory positionB) {
        bytes32[] memory words = poolManager.extsload(freezeSlots(poolId, owner, a, b));
        return decodeFreeze(words, a, b);
    }

    // ─── Internal ─────────────────────────────────────────────────────────────────────────────────

    function _positionSlots(
        bytes32[] memory slots,
        uint256 at,
        PoolId poolId,
        address owner,
        PositionKey memory k
    ) private pure {
        bytes32 info =
            StateLibrary._getPositionInfoSlot(poolId, Position.calculatePositionKey(owner, k.lower, k.upper, k.salt));
        slots[at] = info; // liquidity
        slots[at + 1] = bytes32(uint256(info) + 1); // feeGrowthInside0LastX128
        slots[at + 2] = bytes32(uint256(info) + 2); // feeGrowthInside1LastX128
    }

    function _tickSlots(
        bytes32[] memory slots,
        uint256 at,
        PoolId poolId,
        int24 tick
    ) private pure {
        bytes32 info = StateLibrary._getTickInfoSlot(poolId, tick);
        slots[at] = bytes32(uint256(info) + 1); // feeGrowthOutside0X128
        slots[at + 1] = bytes32(uint256(info) + 2); // feeGrowthOutside1X128
    }

    /// @dev `slot0` packs `lpFee | protocolFee | tick | sqrtPriceX96` from the top; the tick is the 24 bits above the
    ///      lowest 160, sign-extended.
    function _tick(
        bytes32 slot0
    ) private pure returns (int24 tick) {
        // forge-lint: disable-next-line(unsafe-typecast)
        tick = int24(uint24(uint256(slot0) >> 160));
    }

    function _decodePosition(
        bytes32[] memory w,
        uint256 pos,
        uint256 lowerTick,
        uint256 upperTick,
        int24 tick,
        PositionKey memory k,
        bytes32 global0,
        bytes32 global1
    ) private pure returns (FrozenPosition memory p) {
        p.lower = k.lower;
        p.upper = k.upper;
        // The liquidity slot holds a `uint128` in its low 128 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        p.liquidity = uint128(uint256(w[pos]));
        if (p.liquidity == 0) return p;

        uint256 g0;
        uint256 g1;
        unchecked {
            if (tick < k.lower) {
                g0 = uint256(w[lowerTick]) - uint256(w[upperTick]);
                g1 = uint256(w[lowerTick + 1]) - uint256(w[upperTick + 1]);
            } else if (tick >= k.upper) {
                g0 = uint256(w[upperTick]) - uint256(w[lowerTick]);
                g1 = uint256(w[upperTick + 1]) - uint256(w[lowerTick + 1]);
            } else {
                g0 = uint256(global0) - uint256(w[lowerTick]) - uint256(w[upperTick]);
                g1 = uint256(global1) - uint256(w[lowerTick + 1]) - uint256(w[upperTick + 1]);
            }
        }
        p.fees0 = SafeCast.toUint128(PositionValuation.uncollectedFee(g0, uint256(w[pos + 1]), p.liquidity));
        p.fees1 = SafeCast.toUint128(PositionValuation.uncollectedFee(g1, uint256(w[pos + 2]), p.liquidity));
    }
}
