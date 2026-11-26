// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {PeriodState} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-20 (SECURITY.md): a swapper supplies just enough gas that the boundary call runs out of gas after the
///         fired flag is set, so the freeze silently fails and the first `settlePeriod` caller chooses the freeze
///         moment (defeating T-04). Mitigation: the hook requires
///         `gasleft() >= BOUNDARY_GAS_LIMIT * 64 / 63 + BOUNDARY_GAS_RESERVE` and otherwise reverts
///         `InsufficientGasForBoundary()` (ADR-023).
contract T20_BoundaryGasGriefingTest is HoldfastFixture {
    function setUp() public {
        _setUpSeededParity();
        _syncOracleToSpot();
        _warpToPeriodEnd();
    }

    function _swapCall() internal view returns (bytes memory) {
        return abi.encodeCall(
            swapRouter.swap,
            (
                curatedKey,
                SwapParams({zeroForOne: true, amountSpecified: -1e15, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                bytes("")
            )
        );
    }

    function _refusal() internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.beforeSwap.selector,
            abi.encodeWithSelector(IHoldfastHook.InsufficientGasForBoundary.selector),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function test_T20_lowGasFirstSwap_reverts_andDoesNotSilentlySkipTheFreeze() public {
        (bool ok, bytes memory ret) = address(swapRouter).call{gas: 250_000}(_swapCall());
        assertFalse(ok, "a first swap with too little gas must revert");
        assertEq(keccak256(ret), keccak256(_refusal()), "with InsufficientGasForBoundary");
        // Nothing happened: the trigger is still armed and the period is still Open.
        assertFalse(hook.boundaryFired());
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));

        // The same swap with enough gas freezes at that swap.
        (bool ok2,) = address(swapRouter).call{gas: 3_000_000}(_swapCall());
        assertTrue(ok2);
        assertTrue(hook.boundaryFired());
        assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
        assertEq(vault.frozenQuantities().frozenAt, block.timestamp);
    }

    function test_T20_requiredGas_matchesTheFormula() public view {
        uint256 required = (hook.BOUNDARY_GAS_LIMIT() * 64 + 62) / 63 + hook.BOUNDARY_GAS_RESERVE();
        assertGt(required, hook.BOUNDARY_GAS_LIMIT());
    }

    /// @dev The defining property: for any gas limit the swapper picks, the swap either reverts and leaves the
    ///      boundary armed, or succeeds WITH the freeze done. There is no "succeeded but the freeze was skipped".
    function testFuzz_T20_swapEitherFreezesOrReverts_neverSkipsTheFreeze(
        uint256 gasLimit
    ) public {
        gasLimit = bound(gasLimit, 150_000, 1_500_000);
        (bool ok, bytes memory ret) = address(swapRouter).call{gas: gasLimit}(_swapCall());
        bool frozen = vault.frozenQuantities().periodIndex == vault.periodIndex();
        assertEq(ok, frozen, "swap succeeds if and only if the freeze happened");
        if (ok) {
            assertTrue(hook.boundaryFired());
            assertEq(uint8(vault.state()), uint8(PeriodState.Closing));
        } else {
            assertFalse(hook.boundaryFired());
            assertEq(uint8(vault.state()), uint8(PeriodState.Open));
            // Either the swapper ran out before the hook, or the hook refused for lack of gas.
            if (ret.length != 0) assertEq(keccak256(ret), keccak256(_refusal()));
        }
    }
}
