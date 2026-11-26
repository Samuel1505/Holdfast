// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceOracle} from "src/interfaces/IPriceOracle.sol";

/// @notice Oracle that answers successfully with a zero price, a malformed reply the vault must treat as unavailable.
contract ZeroPriceOracle is IPriceOracle {
    function latestSqrtPrice() external view returns (uint160, uint64) {
        return (0, uint64(block.timestamp));
    }
}
