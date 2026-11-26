// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";

contract MockPriceOracleTest is Test {
    MockPriceOracle internal oracle;
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        vm.warp(1_000_000);
        oracle = new MockPriceOracle(address(this), 2 ** 96);
    }

    function test_constructor_storesPriceAndTime() public view {
        (uint160 p, uint64 t) = oracle.latestSqrtPrice();
        assertEq(p, 2 ** 96);
        assertEq(t, 1_000_000);
    }

    function test_constructor_zeroPrice_reverts() public {
        vm.expectRevert(MockPriceOracle.ZeroPrice.selector);
        new MockPriceOracle(address(this), 0);
    }

    function test_setPrice_stampsNow() public {
        vm.warp(1_000_500);
        oracle.setPrice(3 * 2 ** 95);
        (uint160 p, uint64 t) = oracle.latestSqrtPrice();
        assertEq(p, 3 * 2 ** 95);
        assertEq(t, 1_000_500);
    }

    function test_setPriceAt_allowsStaleAndFutureStamps() public {
        oracle.setPriceAt(5, 1);
        (uint160 p, uint64 t) = oracle.latestSqrtPrice();
        assertEq(p, 5);
        assertEq(t, 1);
    }

    function test_setPrice_zero_reverts() public {
        vm.expectRevert(MockPriceOracle.ZeroPrice.selector);
        oracle.setPrice(0);
    }

    function test_setters_nonOwner_revert() public {
        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        oracle.setPrice(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        oracle.setPriceAt(1, 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        oracle.setUnavailable(true);
        vm.stopPrank();
    }

    function test_setUnavailable_makesReadsRevert_andRecovers() public {
        oracle.setUnavailable(true);
        vm.expectRevert(MockPriceOracle.OracleDown.selector);
        oracle.latestSqrtPrice();
        oracle.setUnavailable(false);
        (uint160 p,) = oracle.latestSqrtPrice();
        assertEq(p, 2 ** 96);
    }
}
