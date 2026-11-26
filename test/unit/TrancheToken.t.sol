// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ITrancheToken} from "src/interfaces/ITrancheToken.sol";
import {TrancheToken} from "src/tokens/TrancheToken.sol";

contract TrancheTokenTest is Test {
    TrancheToken internal token;
    address internal vault = makeAddr("vault");
    address internal alice = makeAddr("alice");

    function setUp() public {
        token = new TrancheToken("Holdfast StableLP", "hfSTABLE", vault);
    }

    function test_metadata() public view {
        assertEq(token.name(), "Holdfast StableLP");
        assertEq(token.symbol(), "hfSTABLE");
        assertEq(token.decimals(), 18);
        assertEq(token.vault(), vault);
        assertEq(token.totalSupply(), 0);
    }

    function test_constructor_zeroVault_reverts() public {
        vm.expectRevert(ITrancheToken.ZeroAddress.selector);
        new TrancheToken("x", "x", address(0));
    }

    function test_mint_vault_credits() public {
        vm.prank(vault);
        token.mint(alice, 5e18);
        assertEq(token.balanceOf(alice), 5e18);
        assertEq(token.totalSupply(), 5e18);
    }

    function test_mint_nonVault_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(ITrancheToken.OnlyVault.selector, alice));
        vm.prank(alice);
        token.mint(alice, 1);
    }

    function test_burn_burnsOnlyCallersOwnBalance() public {
        vm.startPrank(vault);
        token.mint(vault, 3e18);
        token.mint(alice, 7e18);
        token.burn(2e18);
        vm.stopPrank();
        assertEq(token.balanceOf(vault), 1e18);
        assertEq(token.balanceOf(alice), 7e18); // a user's balance is untouchable
        assertEq(token.totalSupply(), 8e18);
    }

    function test_burn_moreThanVaultBalance_reverts() public {
        vm.startPrank(vault);
        token.mint(alice, 7e18);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, vault, 0, 1));
        token.burn(1);
        vm.stopPrank();
    }

    function test_burn_nonVault_reverts() public {
        vm.prank(vault);
        token.mint(alice, 1e18);
        vm.expectRevert(abi.encodeWithSelector(ITrancheToken.OnlyVault.selector, alice));
        vm.prank(alice);
        token.burn(1e18);
    }

    function test_transfer_isStandard() public {
        vm.prank(vault);
        token.mint(alice, 4e18);
        vm.prank(alice);
        token.transfer(vault, 1e18);
        assertEq(token.balanceOf(alice), 3e18);
        assertEq(token.balanceOf(vault), 1e18);
    }

    function testFuzz_mintBurn_supplyTracksBalances(
        uint128 minted,
        uint128 burned
    ) public {
        burned = uint128(bound(burned, 0, minted));
        vm.startPrank(vault);
        token.mint(vault, minted);
        token.burn(burned);
        vm.stopPrank();
        assertEq(token.totalSupply(), uint256(minted) - burned);
        assertEq(token.balanceOf(vault), uint256(minted) - burned);
    }
}
