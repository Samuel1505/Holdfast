// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice T-02 (SECURITY.md): a donation would credit in-range positions, including the benchmark, and let a
///         curator tilt the grade. Mitigation: `beforeDonate` always reverts (SPEC.md §4.4).
contract T02_DonationTest is HoldfastFixture {
    using StateLibrary for *;

    function setUp() public {
        _setUpSeededParity();
    }

    function _refusal() internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.beforeDonate.selector,
            abi.encodeWithSelector(IHoldfastHook.DonationsDisabled.selector),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function test_T02_donate_reverts() public {
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, 1e18, 1e18, "");
    }

    function test_T02_donate_singleSidedAndZero_revert() public {
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, 1, 0, "");
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, 0, 1, "");
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, 0, 0, "");
    }

    function test_T02_curatorCannotDonate() public {
        token0.mint(curator, 10e18);
        token1.mint(curator, 10e18);
        vm.startPrank(curator);
        token0.approve(address(donateRouter), type(uint256).max);
        token1.approve(address(donateRouter), type(uint256).max);
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, 1e18, 1e18, "");
        vm.stopPrank();
    }

    function test_T02_donate_leavesFeeGrowthUntouched() public {
        (uint256 g0, uint256 g1) = manager.getFeeGrowthGlobals(vault.poolId());
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, 5e18, 5e18, "");
        (uint256 h0, uint256 h1) = manager.getFeeGrowthGlobals(vault.poolId());
        assertEq(g0, h0);
        assertEq(g1, h1);
    }

    function testFuzz_T02_noDonationEverSucceeds(
        uint128 amount0,
        uint128 amount1
    ) public {
        vm.expectRevert(_refusal());
        donateRouter.donate(curatedKey, amount0, amount1, "");
    }
}
