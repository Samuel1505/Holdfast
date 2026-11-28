// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {PositionManager} from "v4-periphery/src/PositionManager.sol";
import {IPositionDescriptor} from "v4-periphery/src/interfaces/IPositionDescriptor.sol";
import {IWETH9} from "v4-periphery/src/interfaces/external/IWETH9.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {Planner, Plan} from "v4-periphery/test/shared/Planner.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-01 (SECURITY.md): external liquidity in the curated pool. Mitigation: `beforeAddLiquidity` reverts unless
///         `sender == vault` (SPEC.md §4.3). The pool serves only the vault, so no foreign position can dilute fees or
///         game the benchmark.
contract T01_ExternalLiquidityTest is HoldfastFixture {
    using StateLibrary for *;

    PositionManager internal posm;

    function setUp() public {
        _setUpSeededParity();
        // The real v4 PositionManager. Permit2, the descriptor and WETH are never reached because the add is
        // refused first, so inert addresses are enough to construct it.
        posm = new PositionManager(
            manager,
            IAllowanceTransfer(makeAddr("permit2")),
            100_000,
            IPositionDescriptor(makeAddr("descriptor")),
            IWETH9(makeAddr("weth"))
        );
        token0.approve(address(posm), type(uint256).max);
        token1.approve(address(posm), type(uint256).max);
    }

    function _refusal() internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.beforeAddLiquidity.selector,
            abi.encodeWithSelector(IHoldfastHook.OnlyVaultLiquidity.selector),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    // ─── via the v4 test router (PoolModifyLiquidityTest) ───────────────────────────────────────

    function test_T01_routerAdd_reverts() public {
        vm.expectRevert(_refusal());
        modifyLiquidityRouter.modifyLiquidity(curatedKey, ModifyLiquidityParams(-60, 60, 1e18, bytes32(0)), "");
    }

    function test_T01_routerAdd_atTheVaultsExactRangeAndSalt_reverts() public {
        // Same range and salt as the strategy position: the owner differs, so it would be a separate position;
        // the hook refuses it because the sender is the router.
        vm.expectRevert(_refusal());
        modifyLiquidityRouter.modifyLiquidity(
            curatedKey, ModifyLiquidityParams(-600, 600, 1e18, bytes32(uint256(1))), ""
        );
        vm.expectRevert(_refusal());
        modifyLiquidityRouter.modifyLiquidity(
            curatedKey, ModifyLiquidityParams(-120, 120, 1e18, bytes32(uint256(2))), ""
        );
    }

    function test_T01_routerAdd_fullRange_reverts() public {
        int24 lo = TickMath.minUsableTick(TICK_SPACING);
        int24 hi = TickMath.maxUsableTick(TICK_SPACING);
        vm.expectRevert(_refusal());
        modifyLiquidityRouter.modifyLiquidity(curatedKey, ModifyLiquidityParams(lo, hi, 1e18, bytes32(0)), "");
    }

    function test_T01_routerAdd_noDelta_poolStateUnchanged() public {
        uint128 before_ = manager.getLiquidity(vault.poolId());
        vm.expectRevert(_refusal());
        modifyLiquidityRouter.modifyLiquidity(curatedKey, ModifyLiquidityParams(-60, 60, 1e18, bytes32(0)), "");
        assertEq(manager.getLiquidity(vault.poolId()), before_);
    }

    function test_T01_curatorCannotAddEither() public {
        token0.mint(curator, 1000e18);
        token1.mint(curator, 1000e18);
        vm.startPrank(curator);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.expectRevert(_refusal());
        modifyLiquidityRouter.modifyLiquidity(curatedKey, ModifyLiquidityParams(-60, 60, 1e18, bytes32(0)), "");
        vm.stopPrank();
    }

    /// @dev A foreign account cannot remove the vault's liquidity either: positions are keyed by owner, so it would
    ///      address its own, empty, position and the PoolManager refuses.
    function test_T01_foreignRemoveCannotTouchVaultPosition() public {
        (uint128 liqBefore,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), bytes32(uint256(1))
        );
        vm.expectRevert(); // CannotUpdateEmptyPosition from the PoolManager (not a Holdfast error)
        modifyLiquidityRouter.modifyLiquidity(
            curatedKey, ModifyLiquidityParams(vault.vaultLower(), vault.vaultUpper(), -1e18, bytes32(uint256(1))), ""
        );
        (uint128 liqAfter,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), bytes32(uint256(1))
        );
        assertEq(liqAfter, liqBefore);
    }

    // ─── via the v4 PositionManager ──────────────────────────────────────────────────────────────

    function test_T01_positionManagerMint_reverts() public {
        Plan memory plan = Planner.init();
        plan.add(
            Actions.MINT_POSITION,
            abi.encode(
                curatedKey,
                int24(-60),
                int24(60),
                uint256(1e18),
                type(uint128).max,
                type(uint128).max,
                address(this),
                bytes("")
            )
        );
        bytes memory calls = plan.finalizeModifyLiquidityWithSettlePair(curatedKey);
        vm.expectRevert(_refusal());
        posm.modifyLiquidities(calls, block.timestamp + 1);
    }

    function test_T01_positionManagerMint_atVaultRange_reverts() public {
        Plan memory plan = Planner.init();
        plan.add(
            Actions.MINT_POSITION,
            abi.encode(
                curatedKey,
                vault.vaultLower(),
                vault.vaultUpper(),
                uint256(1e18),
                type(uint128).max,
                type(uint128).max,
                address(this),
                bytes("")
            )
        );
        bytes memory calls = plan.finalizeModifyLiquidityWithSettlePair(curatedKey);
        vm.expectRevert(_refusal());
        posm.modifyLiquidities(calls, block.timestamp + 1);
    }

    // ─── fuzz: no foreign add of any shape succeeds ──────────────────────────────────────────────

    function testFuzz_T01_noForeignAddEverSucceeds(
        int24 lowerSteps,
        uint16 widthSteps,
        uint128 liquidity,
        bytes32 salt
    ) public {
        // A valid, aligned range anywhere in the usable span, so the hook (not the PoolManager's own checks) is what
        // must refuse.
        int24 minT = TickMath.minUsableTick(TICK_SPACING) / TICK_SPACING;
        int24 maxT = TickMath.maxUsableTick(TICK_SPACING) / TICK_SPACING;
        lowerSteps = int24(bound(int256(lowerSteps), minT, maxT - 1));
        int24 widthMax = maxT - lowerSteps;
        int24 width = int24(int256(bound(uint256(widthSteps), 1, uint256(int256(widthMax)))));
        int24 lower = lowerSteps * TICK_SPACING;
        int24 upper = (lowerSteps + width) * TICK_SPACING;
        liquidity = uint128(bound(liquidity, 1, type(uint64).max));
        uint128 before_ = manager.getLiquidity(vault.poolId());

        try modifyLiquidityRouter.modifyLiquidity(
            curatedKey, ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), salt), ""
        ) {
            revert("foreign liquidity was added");
        } catch (bytes memory reason) {
            assertEq(keccak256(reason), keccak256(_refusal()), "refused by the hook, for the right reason");
        }
        assertEq(manager.getLiquidity(vault.poolId()), before_);
    }
}
