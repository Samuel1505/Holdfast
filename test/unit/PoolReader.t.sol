// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolReader} from "src/libraries/PoolReader.sol";
import {PositionValuation} from "src/libraries/PositionValuation.sol";
import {FrozenPosition} from "src/types/HoldfastTypes.sol";

/// @dev Exposes the internal library so tests (and `vm.expectRevert`) can call it.
contract PoolReaderHarness {
    function freezeSlots(
        PoolId poolId,
        address owner,
        PoolReader.PositionKey memory a,
        PoolReader.PositionKey memory b
    ) external pure returns (bytes32[] memory) {
        return PoolReader.freezeSlots(poolId, owner, a, b);
    }

    function decodeFreeze(
        bytes32[] memory words,
        PoolReader.PositionKey memory a,
        PoolReader.PositionKey memory b
    ) external pure returns (FrozenPosition memory, FrozenPosition memory) {
        return PoolReader.decodeFreeze(words, a, b);
    }

    function readFreeze(
        IPoolManager pm,
        PoolId poolId,
        address owner,
        PoolReader.PositionKey memory a,
        PoolReader.PositionKey memory b
    ) external view returns (FrozenPosition memory, FrozenPosition memory) {
        return PoolReader.readFreeze(pm, poolId, owner, a, b);
    }
}

/// @notice The batched `extsload` reader must agree with `StateLibrary` on live pool state (ADR-027): same slots,
///         same decoded fee growth, same frozen quantities.
contract PoolReaderTest is Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    PoolReaderHarness internal harness;
    PoolId internal poolId;
    address internal owner;

    PoolReader.PositionKey internal a = PoolReader.PositionKey(-600, 600, bytes32(uint256(1)));
    PoolReader.PositionKey internal b = PoolReader.PositionKey(-120, 120, bytes32(uint256(2)));

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        (key,) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        poolId = key.toId();
        harness = new PoolReaderHarness();
        // The test contract is the position owner through the router, which is the `owner` v4 records.
        owner = address(modifyLiquidityRouter);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(a.lower, a.upper, 50e18, a.salt), ZERO_BYTES);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(b.lower, b.upper, 5e18, b.salt), ZERO_BYTES);
    }

    function _assertSameAsStateLibrary() internal view {
        (FrozenPosition memory fa, FrozenPosition memory fb) = harness.readFreeze(manager, poolId, owner, a, b);
        FrozenPosition memory ra = PositionValuation.freezePosition(manager, poolId, owner, a.lower, a.upper, a.salt);
        FrozenPosition memory rb = PositionValuation.freezePosition(manager, poolId, owner, b.lower, b.upper, b.salt);
        _eq(fa, ra);
        _eq(fb, rb);
    }

    function _eq(
        FrozenPosition memory x,
        FrozenPosition memory y
    ) internal pure {
        assertEq(x.lower, y.lower, "lower");
        assertEq(x.upper, y.upper, "upper");
        assertEq(x.liquidity, y.liquidity, "liquidity");
        assertEq(x.fees0, y.fees0, "fees0");
        assertEq(x.fees1, y.fees1, "fees1");
    }

    // ─── slot derivation ─────────────────────────────────────────────────────────────────────────

    function test_slots_matchIndependentKeccakDerivation() public view {
        bytes32[] memory slots = harness.freezeSlots(poolId, owner, a, b);
        assertEq(slots.length, PoolReader.FREEZE_SLOT_COUNT);
        assertEq(slots.length, 17);

        uint256 state = uint256(keccak256(abi.encodePacked(PoolId.unwrap(poolId), bytes32(uint256(6)))));
        assertEq(slots[0], bytes32(state), "slot0");
        assertEq(slots[1], bytes32(state + 1), "feeGrowthGlobal0");
        assertEq(slots[2], bytes32(state + 2), "feeGrowthGlobal1");

        uint256 posBase = uint256(
            keccak256(
                abi.encodePacked(Position.calculatePositionKey(owner, a.lower, a.upper, a.salt), bytes32(state + 6))
            )
        );
        assertEq(slots[3], bytes32(posBase), "position a liquidity");
        assertEq(slots[4], bytes32(posBase + 1), "position a last0");
        assertEq(slots[5], bytes32(posBase + 2), "position a last1");

        uint256 posBaseB = uint256(
            keccak256(
                abi.encodePacked(Position.calculatePositionKey(owner, b.lower, b.upper, b.salt), bytes32(state + 6))
            )
        );
        assertEq(slots[6], bytes32(posBaseB), "position b liquidity");

        uint256 tickLowerA = uint256(keccak256(abi.encodePacked(int256(a.lower), bytes32(state + 4))));
        assertEq(slots[9], bytes32(tickLowerA + 1), "a lower outside0");
        assertEq(slots[10], bytes32(tickLowerA + 2), "a lower outside1");
        uint256 tickUpperB = uint256(keccak256(abi.encodePacked(int256(b.upper), bytes32(state + 4))));
        assertEq(slots[15], bytes32(tickUpperB + 1), "b upper outside0");
        assertEq(slots[16], bytes32(tickUpperB + 2), "b upper outside1");
    }

    // ─── agreement on live pool state ────────────────────────────────────────────────────────────

    function test_read_freshPositions_matchStateLibrary_withZeroFees() public view {
        _assertSameAsStateLibrary();
        (FrozenPosition memory fa,) = harness.readFreeze(manager, poolId, owner, a, b);
        assertEq(fa.liquidity, 50e18);
        assertEq(fa.fees0 + fa.fees1, 0);
    }

    function test_read_afterSwapsBothDirections_matchesStateLibrary_andFeesAreNonZero() public {
        swap(key, true, -3e18, ZERO_BYTES);
        swap(key, false, -2e18, ZERO_BYTES);
        swap(key, true, -1e18, ZERO_BYTES);
        _assertSameAsStateLibrary();
        (FrozenPosition memory fa, FrozenPosition memory fb) = harness.readFreeze(manager, poolId, owner, a, b);
        assertGt(fa.fees0 + fa.fees1, 0);
        assertGt(fb.fees0 + fb.fees1, 0);
    }

    function test_read_tickBelowBothRanges_matchesStateLibrary() public {
        swap(key, true, -500e18, ZERO_BYTES); // exhausts both ranges downwards
        (, int24 tick,,) = manager.getSlot0(poolId);
        assertLt(tick, a.lower);
        _assertSameAsStateLibrary();
    }

    function test_read_tickAboveBothRanges_matchesStateLibrary() public {
        swap(key, false, -500e18, ZERO_BYTES);
        (, int24 tick,,) = manager.getSlot0(poolId);
        assertGe(tick, a.upper);
        _assertSameAsStateLibrary();
    }

    function test_read_tickBetweenTheTwoRanges_matchesStateLibrary() public {
        // The narrow range [-120, 120] is exhausted first; the wide one still holds the price.
        swap(key, true, -1e18, ZERO_BYTES);
        (, int24 tick,,) = manager.getSlot0(poolId);
        if (tick >= b.lower) swap(key, true, -1e18, ZERO_BYTES);
        _assertSameAsStateLibrary();
    }

    function test_read_unknownPosition_isEmptyWithRangeKept() public view {
        PoolReader.PositionKey memory ghost = PoolReader.PositionKey(-60, 60, bytes32(uint256(99)));
        (FrozenPosition memory fg,) = harness.readFreeze(manager, poolId, owner, ghost, b);
        assertEq(fg.liquidity, 0);
        assertEq(fg.fees0, 0);
        assertEq(fg.fees1, 0);
        assertEq(fg.lower, -60);
        assertEq(fg.upper, 60);
    }

    function test_read_afterPositionPoke_feesReset_matchesStateLibrary() public {
        swap(key, true, -3e18, ZERO_BYTES);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(a.lower, a.upper, 0, a.salt), ZERO_BYTES);
        _assertSameAsStateLibrary();
        (FrozenPosition memory fa,) = harness.readFreeze(manager, poolId, owner, a, b);
        assertEq(fa.fees0 + fa.fees1, 0);
    }

    function testFuzz_read_alwaysMatchesStateLibrary(
        uint64[4] memory amounts,
        bool[4] memory dirs
    ) public {
        for (uint256 i; i < 4; ++i) {
            // v4 refuses a swap whose limit equals the current price, which repeated one-way swaps can reach.
            (uint160 sqrtP,,,) = manager.getSlot0(poolId);
            if (dirs[i] ? sqrtP <= MIN_PRICE_LIMIT : sqrtP >= MAX_PRICE_LIMIT) continue;
            swap(key, dirs[i], -int256(bound(amounts[i], 1e12, 5e18)), ZERO_BYTES);
        }
        _assertSameAsStateLibrary();
    }

    // ─── decode ──────────────────────────────────────────────────────────────────────────────────

    function test_decode_wrongWordCount_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(PoolReader.UnexpectedWordCount.selector, uint256(3), uint256(17)));
        harness.decodeFreeze(new bytes32[](3), a, b);
    }
}
