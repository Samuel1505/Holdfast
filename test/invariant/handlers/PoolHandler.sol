// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolDonateTest} from "v4-core/src/test/PoolDonateTest.sol";
import {MockERC20Decimals} from "../../utils/MockERC20Decimals.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";

/// @notice M2 handler (TESTING.md §2 `TraderHandler`, reduced): random swaps, random foreign liquidity adds,
///         random donations, and time passing, against the seeded curated pool. It keeps ghost counters so the
///         invariant suite can assert that none of the forbidden actions ever succeeded and that no swap ever
///         reverted (CLAUDE.md rules 4 and 5).
contract PoolHandler is CommonBase, StdUtils {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    PoolKey internal key;
    PoolSwapTest internal immutable swapRouter;
    PoolModifyLiquidityTest internal immutable lpRouter;
    PoolDonateTest internal immutable donateRouter;
    int24 internal immutable tickSpacing;
    HoldfastVault internal immutable vault;
    MockPriceOracle internal immutable oracle;
    address internal immutable oracleOwner;

    /// @notice Swaps attempted and swaps that reverted (must stay 0).
    uint256 public swaps;
    uint256 public swapReverts;
    /// @notice Foreign liquidity adds attempted and adds that succeeded (must stay 0).
    uint256 public foreignAddAttempts;
    uint256 public foreignAddSuccesses;
    /// @notice Settlements attempted and settlements that completed.
    uint256 public settleAttempts;
    uint256 public settleSuccesses;
    /// @notice Donations attempted and donations that succeeded (must stay 0).
    uint256 public donateAttempts;
    uint256 public donateSuccesses;

    /// @dev Every tick a foreign add tried to use; I-03 checks each of them.
    int24[] internal _attemptedTicks;
    mapping(int24 => bool) internal _seen;

    constructor(
        PoolKey memory key_,
        PoolSwapTest swapRouter_,
        PoolModifyLiquidityTest lpRouter_,
        PoolDonateTest donateRouter_,
        MockERC20Decimals token0,
        MockERC20Decimals token1,
        HoldfastVault vault_,
        MockPriceOracle oracle_,
        address oracleOwner_
    ) {
        vault = vault_;
        oracle = oracle_;
        oracleOwner = oracleOwner_;
        key = key_;
        swapRouter = swapRouter_;
        lpRouter = lpRouter_;
        donateRouter = donateRouter_;
        tickSpacing = key_.tickSpacing;
        MockERC20Decimals[2] memory tokens = [token0, token1];
        for (uint256 i; i < 2; ++i) {
            tokens[i].mint(address(this), type(uint128).max);
            tokens[i].approve(address(swapRouter_), type(uint256).max);
            tokens[i].approve(address(lpRouter_), type(uint256).max);
            tokens[i].approve(address(donateRouter_), type(uint256).max);
        }
    }

    function attemptedTicks() external view returns (int24[] memory) {
        return _attemptedTicks;
    }

    /// @dev An exact-input swap of 1e6 .. 1e21 wei in either direction with no price impact limit.
    function swap(
        bool zeroForOne,
        uint256 amount
    ) external {
        amount = bound(amount, 1e6, 1e21);
        // v4 itself refuses a swap whose price limit equals the current price (`PriceLimitAlreadyExceeded`), which
        // happens once earlier swaps pushed the price to the extreme. That is not a Holdfast revert, so skip it.
        (uint160 sqrtPriceX96,,,) = swapRouter.manager().getSlot0(key.toId());
        if (zeroForOne ? sqrtPriceX96 <= TickMath.MIN_SQRT_PRICE + 1 : sqrtPriceX96 >= TickMath.MAX_SQRT_PRICE - 1) {
            return;
        }
        ++swaps;
        try swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {}
        catch {
            ++swapReverts;
        }
    }

    /// @dev A foreign account tries to add liquidity over a random aligned range with a random salt.
    function addForeignLiquidity(
        int24 lowerSteps,
        uint16 widthSteps,
        uint64 liquidity,
        bytes32 salt
    ) external {
        int24 minT = TickMath.minUsableTick(tickSpacing) / tickSpacing;
        int24 maxT = TickMath.maxUsableTick(tickSpacing) / tickSpacing;
        lowerSteps = int24(bound(int256(lowerSteps), minT, maxT - 1));
        int24 width = int24(int256(bound(uint256(widthSteps), 1, uint256(int256(maxT - lowerSteps)))));
        int24 lower = lowerSteps * tickSpacing;
        int24 upper = (lowerSteps + width) * tickSpacing;
        _remember(lower);
        _remember(upper);
        ++foreignAddAttempts;
        try lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lower, upper, int256(uint256(bound(liquidity, 1, type(uint64).max))), salt), ""
        ) {
            ++foreignAddSuccesses;
        } catch {}
    }

    function donate(
        uint128 amount0,
        uint128 amount1
    ) external {
        ++donateAttempts;
        try donateRouter.donate(key, amount0, amount1, "") {
            ++donateSuccesses;
        } catch {}
    }

    /// @dev A keeper's attempt: point the (mock) oracle at spot, then settle. It may legitimately revert (period not
    ///      over, spot guard); the invariants must hold either way.
    function pokeOracleAndSettle() external {
        (uint160 sqrtPriceX96,,,) = swapRouter.manager().getSlot0(key.toId());
        vm.prank(oracleOwner);
        oracle.setPrice(sqrtPriceX96);
        ++settleAttempts;
        try vault.settlePeriod() {
            ++settleSuccesses;
        } catch {}
    }

    function warp(
        uint32 seconds_
    ) external {
        vm.warp(block.timestamp + bound(seconds_, 1, 2 days));
    }

    function _remember(
        int24 tick
    ) private {
        if (_seen[tick]) return;
        _seen[tick] = true;
        _attemptedTicks.push(tick);
    }
}
