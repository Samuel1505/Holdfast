// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @title ITrancheToken
/// @notice ERC-20 share token of one Holdfast tranche: "Holdfast StableLP" (`hfSTABLE`) or
///         "Holdfast ActiveLP" (`hfACTIVE`), 18 decimals (SPEC.md §3.3).
/// @dev Standard transfers are allowed so shares are composable. Minting and burning are restricted to the
///      flows book. `burn` takes no `from`: the flows book can only burn shares it holds itself (the
///      escrow created by `requestWithdraw`), never a user's balance (ADR-016). Mint and burn emit the standard ERC-20
///      `Transfer` events, which are the state-change events for this token.
interface ITrancheToken is IERC20Metadata {
    /// @notice Caller is not the flows-book minter.
    /// @param caller The offending caller.
    error OnlyMinter(address caller);

    /// @notice A required address argument was zero.
    error ZeroAddress();

    /// @notice The flows book allowed to mint and burn.
    function minter() external view returns (address);

    /// @notice Mints `amount` shares to `to`.
    /// @custom:access Flows book only
    /// @param to Recipient.
    /// @param amount Shares to mint (18 decimals).
    function mint(
        address to,
        uint256 amount
    ) external;

    /// @notice Burns `amount` shares from the caller's own balance (the vault's withdrawal escrow).
    /// @custom:access Flows book only
    /// @param amount Shares to burn (18 decimals).
    function burn(
        uint256 amount
    ) external;
}
