// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {HoldfastHook} from "src/HoldfastHook.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";
import {BoundaryStubVault} from "../utils/BoundaryStubs.sol";

/// @notice T-12 (SECURITY.md): make the boundary callback revert or burn gas on every swap. Mitigation: `try/catch`
///         with `BOUNDARY_GAS_LIMIT`, the fired flag set before the call, and an O(1) `afterSwap`. The vault behind
///         the hook is replaced by a stub that misbehaves on purpose.
contract T12_SwapDoSTest is HoldfastFixture {
    BoundaryStubVault internal stub;
    uint64 internal end;

    function setUp() public {
        _deployManagerAndTokens(18, 18);
        hook = _deployHook(address(this));
        stub = new BoundaryStubVault(manager, IHoldfastHook(address(hook)));
        hook.bindVault(address(stub));
        curatedKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(hook))
        });
        stub.initializePool(curatedKey, TickMath.getSqrtPriceAtTick(0));
        end = uint64(block.timestamp + 1000);
        stub.setPeriod(0, end);
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.warp(end);
    }

    function test_T12_revertingVault_swapStillSucceeds_andIsNotRetried() public {
        stub.setMode(BoundaryStubVault.Mode.Revert);
        vm.recordLogs();
        _swapExactIn(true, 1e15);
        assertTrue(hook.boundaryFired());
        // The stub's own call counter is rolled back with its revert, so count the hook's failure events instead.
        _swapExactIn(false, 1e15);
        _swapExactIn(true, 1e15);
        _assertFailureEvents(1);
        assertEq(stub.calls(), 0, "the reverted call left no trace; later swaps never called again");
    }

    function test_T12_gasBurningVault_swapStillSucceeds_withinTheCap() public {
        // Control: the same first swap past the boundary against a well-behaved vault.
        uint256 snap = vm.snapshotState();
        uint256 g0 = gasleft();
        _swapExactIn(true, 1e15);
        uint256 control = g0 - gasleft();

        vm.revertToState(snap);
        stub.setMode(BoundaryStubVault.Mode.BurnGas);
        vm.recordLogs();
        g0 = gasleft();
        _swapExactIn(true, 1e15);
        uint256 burned = g0 - gasleft();

        assertTrue(hook.boundaryFired());
        _assertFailureEvents(1);
        // The burner cost the swapper at most the forwarded cap on top of the control swap.
        assertLe(burned, control + hook.BOUNDARY_GAS_LIMIT());
        // And it is not retried.
        _swapExactIn(false, 1e15);
        _assertFailureEvents(1);
    }

    function test_T12_wellBehavedVault_isCalledExactlyOncePerPeriod() public {
        _swapExactIn(true, 1e15);
        _swapExactIn(false, 1e15);
        assertEq(stub.calls(), 1);
        // A new period re-arms it.
        stub.setPeriod(1, uint64(block.timestamp + 1000));
        vm.warp(block.timestamp + 1000);
        _swapExactIn(true, 1e15);
        assertEq(stub.calls(), 2);
    }

    function test_T12_swapBeforeBoundary_doesNotCallTheVault() public {
        vm.warp(end - 1);
        _swapExactIn(true, 1e15);
        assertEq(stub.calls(), 0);
    }

    /// @dev Counts `BoundaryCallbackFailed` logs recorded since `vm.recordLogs()` (the log buffer is consumed).
    uint256 internal _failures;

    function _assertFailureEvents(
        uint256 expectedNewTotal
    ) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == IHoldfastHook.BoundaryCallbackFailed.selector)
            {
                ++_failures;
            }
        }
        assertEq(_failures, expectedNewTotal, "BoundaryCallbackFailed emitted once in total");
    }
}
