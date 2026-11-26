// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ITrancheToken} from "../interfaces/ITrancheToken.sol";

/// @title TrancheToken
/// @notice ERC-20 share token of one Holdfast tranche (SPEC.md §3.3). 18 decimals, freely transferable.
/// @dev One instance per tranche, deployed by `HoldfastVault`'s constructor with the vault as the immutable
///      minter, so no set-once minter exists (ADR-016, ADR-024). `burn` burns only the vault's own balance
///      (the withdrawal escrow), never a user's.
contract TrancheToken is ERC20, ITrancheToken {
    /// @inheritdoc ITrancheToken
    address public immutable vault;

    /// @notice Restricts a function to the vault.
    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault(msg.sender);
        _;
    }

    /// @param name_ Token name.
    /// @param symbol_ Token symbol.
    /// @param vault_ The vault, the only account allowed to mint and burn. Reverts `ZeroAddress` if zero.
    constructor(
        string memory name_,
        string memory symbol_,
        address vault_
    ) ERC20(name_, symbol_) {
        if (vault_ == address(0)) revert ZeroAddress();
        vault = vault_;
    }

    /// @inheritdoc ITrancheToken
    function mint(
        address to,
        uint256 amount
    ) external onlyVault {
        _mint(to, amount);
    }

    /// @inheritdoc ITrancheToken
    function burn(
        uint256 amount
    ) external onlyVault {
        _burn(msg.sender, amount);
    }
}
