// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ITrancheToken} from "../interfaces/ITrancheToken.sol";

/// @title TrancheToken
/// @notice ERC-20 share token of one Holdfast tranche (SPEC.md §3.3). 18 decimals, freely transferable.
/// @dev One instance per tranche, deployed by `HoldfastFlows` with the flows book as the immutable minter
///      (ADR-035). `burn` burns only the flows book's own balance (the withdrawal escrow), never a user's.
contract TrancheToken is ERC20, ITrancheToken {
    /// @inheritdoc ITrancheToken
    address public immutable minter;

    /// @notice Restricts a function to the flows-book minter.
    modifier onlyMinter() {
        if (msg.sender != minter) revert OnlyMinter(msg.sender);
        _;
    }

    /// @param name_ Token name.
    /// @param symbol_ Token symbol.
    /// @param minter_ The flows book, the only account allowed to mint and burn. Reverts `ZeroAddress` if zero.
    constructor(
        string memory name_,
        string memory symbol_,
        address minter_
    ) ERC20(name_, symbol_) {
        if (minter_ == address(0)) revert ZeroAddress();
        minter = minter_;
    }

    /// @inheritdoc ITrancheToken
    function mint(
        address to,
        uint256 amount
    ) external onlyMinter {
        _mint(to, amount);
    }

    /// @inheritdoc ITrancheToken
    function burn(
        uint256 amount
    ) external onlyMinter {
        _burn(msg.sender, amount);
    }
}
