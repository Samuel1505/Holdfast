// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {IPriceOracle} from "src/interfaces/IPriceOracle.sol";

/// @notice Stands in for the vault behind a `HoldfastHook` so tests can make the boundary callback revert, burn all
///         its gas, or behave, and count how often the hook calls it (T-12, T-20). It can initialise the pool and set
///         the period because those are the only vault powers the hook recognises.
contract BoundaryStubVault {
    enum Mode {
        Ok,
        Revert,
        BurnGas
    }

    IPoolManager public immutable poolManager;
    IHoldfastHook public immutable hook;
    Mode public mode;
    uint256 public calls;

    constructor(
        IPoolManager poolManager_,
        IHoldfastHook hook_
    ) {
        poolManager = poolManager_;
        hook = hook_;
    }

    function setMode(
        Mode mode_
    ) external {
        mode = mode_;
    }

    function initializePool(
        PoolKey memory key,
        uint160 sqrtPriceX96
    ) external {
        poolManager.initialize(key, sqrtPriceX96);
    }

    function setPeriod(
        uint64 index,
        uint64 end
    ) external {
        hook.setPeriod(index, end);
    }

    function onBoundary() external {
        ++calls;
        if (mode == Mode.Revert) revert("boom");
        if (mode == Mode.BurnGas) {
            while (true) {}
        }
    }
}

/// @notice Oracle that never returns: it burns every unit of gas it is given.
contract GasHogOracle is IPriceOracle {
    function latestSqrtPrice() external pure returns (uint160, uint64) {
        while (true) {}
        return (0, 0);
    }
}

/// @notice Oracles that reply, but not with a well-formed `(uint160, uint64)`. The vault must treat each as
///         unavailable without reverting (ADR-027): a Solidity `try` would not catch a decode failure.
contract MalformedOracle {
    enum Kind {
        OneWord,
        ThreeWords,
        PriceTooWide,
        TimeTooWide
    }

    Kind public immutable kind;

    constructor(
        Kind kind_
    ) {
        kind = kind_;
    }

    fallback() external {
        Kind k = kind;
        assembly {
            switch k
            case 0 {
                mstore(0, 1)
                return(0, 32)
            }
            case 1 {
                mstore(0, 1)
                mstore(32, 2)
                mstore(64, 3)
                return(0, 96)
            }
            case 2 {
                mstore(0, shl(200, 1))
                mstore(32, timestamp())
                return(0, 64)
            }
            default {
                mstore(0, 1)
                mstore(32, shl(100, 1))
                return(0, 64)
            }
        }
    }
}
