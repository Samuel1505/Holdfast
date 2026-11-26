// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20Decimals} from "./MockERC20Decimals.sol";

/// @notice Token that skims 1% of every transfer to a dead address. Used to prove the vault refuses tokens whose
///         transfers deliver less than requested (T-19).
contract FeeOnTransferToken is MockERC20Decimals {
    address internal constant SINK = address(0xdead);

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_
    ) MockERC20Decimals(name_, symbol_, decimals_) {}

    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value);
            return;
        }
        uint256 skim = value / 100;
        super._update(from, to, value - skim);
        super._update(from, SINK, skim);
    }
}
