// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title MockPriceOracle
/// @notice Owner-settable price source for tests, the local demo and testnets. NEVER referenced by a production
///         config (ARCHITECTURE.md §2).
/// @dev Stores `(sqrtPriceX96, updatedAt)`. `setPrice` stamps the current time; `setPriceAt` lets tests create a
///      stale price. `setUnavailable` makes `latestSqrtPrice` revert, to model an outage.
contract MockPriceOracle is IPriceOracle, Ownable {
    /// @notice A zero price was supplied.
    error ZeroPrice();

    /// @notice The mock is configured to simulate an outage.
    error OracleDown();

    uint160 private _sqrtPriceX96;
    uint64 private _updatedAt;
    bool private _down;

    /// @param owner_ The account allowed to move the price.
    /// @param sqrtPriceX96_ Initial price, Q64.96, non-zero.
    constructor(
        address owner_,
        uint160 sqrtPriceX96_
    ) Ownable(owner_) {
        if (sqrtPriceX96_ == 0) revert ZeroPrice();
        _sqrtPriceX96 = sqrtPriceX96_;
        _updatedAt = SafeCast.toUint64(block.timestamp);
    }

    /// @notice Sets the price, stamped with the current time.
    /// @custom:access Owner only
    /// @param sqrtPriceX96_ New price, Q64.96, non-zero.
    function setPrice(
        uint160 sqrtPriceX96_
    ) external onlyOwner {
        setPriceAt(sqrtPriceX96_, SafeCast.toUint64(block.timestamp));
    }

    /// @notice Sets the price with an explicit update timestamp.
    /// @custom:access Owner only
    /// @param sqrtPriceX96_ New price, Q64.96, non-zero.
    /// @param updatedAt_ Unix timestamp (seconds) reported as the update time.
    function setPriceAt(
        uint160 sqrtPriceX96_,
        uint64 updatedAt_
    ) public onlyOwner {
        if (sqrtPriceX96_ == 0) revert ZeroPrice();
        _sqrtPriceX96 = sqrtPriceX96_;
        _updatedAt = updatedAt_;
    }

    /// @notice Simulates an oracle outage (`latestSqrtPrice` reverts) or ends it.
    /// @custom:access Owner only
    /// @param down True to revert on reads.
    function setUnavailable(
        bool down
    ) external onlyOwner {
        _down = down;
    }

    /// @inheritdoc IPriceOracle
    function latestSqrtPrice() external view returns (uint160 sqrtPriceX96, uint64 updatedAt) {
        if (_down) revert OracleDown();
        return (_sqrtPriceX96, _updatedAt);
    }
}
