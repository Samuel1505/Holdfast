// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {BaseHook} from "uniswap-hooks/src/base/BaseHook.sol";
import {HoldfastHook} from "src/HoldfastHook.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {RangeTracking} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @dev Hook behaviour against a real PoolManager (SPEC.md §3.1, §4). The test contract is the initializer.
contract HoldfastHookTest is HoldfastFixture {
    using StateLibrary for *;

    address internal attacker = makeAddr("attacker");

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    /// @dev Revert data v4 produces when a hook callback reverts with `inner`.
    function _wrapped(
        bytes4 hookSelector,
        bytes memory inner
    ) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            hookSelector,
            inner,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _key(
        address hooks_,
        uint24 fee_,
        address c0,
        address c1
    ) internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: fee_,
            tickSpacing: 60,
            hooks: IHooks(hooks_)
        });
    }

    function _swapParams(
        bool zeroForOne,
        int256 amount
    ) internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: amount,
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
    }

    // ─── permissions and address (SPEC §3.1, V4_INTEGRATION §2) ──────────────────────────────────

    function test_permissions_areExactlyTheSpecifiedFive() public {
        _deployProtocol(18, 18, 0);
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeInitialize);
        assertFalse(p.afterInitialize);
        assertTrue(p.beforeAddLiquidity);
        assertFalse(p.afterAddLiquidity);
        assertFalse(p.beforeRemoveLiquidity);
        assertFalse(p.afterRemoveLiquidity);
        assertTrue(p.beforeSwap);
        assertTrue(p.afterSwap);
        assertTrue(p.beforeDonate);
        assertFalse(p.afterDonate);
        assertFalse(p.beforeSwapReturnDelta);
        assertFalse(p.afterSwapReturnDelta);
        assertFalse(p.afterAddLiquidityReturnDelta);
        assertFalse(p.afterRemoveLiquidityReturnDelta);
    }

    function test_minedAddress_carriesExactlyThePermissionFlags() public {
        _deployProtocol(18, 18, 0);
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, HOOK_FLAGS);
    }

    function test_deployAtUnminedAddress_reverts() public {
        _deployProtocol(18, 18, 0);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, predicted));
        new HoldfastHook(manager, address(this));
    }

    function test_constants() public {
        _deployProtocol(18, 18, 0);
        assertEq(hook.BOUNDARY_GAS_LIMIT(), 450_000);
        assertEq(hook.BOUNDARY_GAS_RESERVE(), 100_000);
        assertEq(hook.initializer(), address(this));
        assertEq(address(hook.poolManager()), address(manager));
    }

    function test_constructor_zeroInitializer_reverts() public {
        _deployProtocol(18, 18, 0);
        // The zero-initializer check runs after the address check, so mine for the zero-initializer args.
        // `_deployHook` would fail its own assertion because the constructor reverts first.
        vm.expectRevert(IHoldfastHook.ZeroAddress.selector);
        this.deployHookExternal(address(0));
    }

    function deployHookExternal(
        address initializer_
    ) external returns (address) {
        return address(_deployHook(initializer_));
    }

    // ─── bindVault (SPEC §4.1) ───────────────────────────────────────────────────────────────────

    function test_bindVault_setsVaultAndEmits() public {
        _deployProtocol(18, 18, 0);
        HoldfastHook fresh = _deployHook(address(this));
        assertEq(fresh.vault(), address(0));
        vm.expectEmit(true, false, false, false, address(fresh));
        emit IHoldfastHook.VaultBound(address(vault));
        fresh.bindVault(address(vault));
        assertEq(fresh.vault(), address(vault));
    }

    function test_bindVault_nonInitializer_reverts() public {
        _deployProtocol(18, 18, 0);
        HoldfastHook fresh = _deployHook(address(this));
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.OnlyInitializer.selector, attacker));
        vm.prank(attacker);
        fresh.bindVault(attacker);
    }

    function test_bindVault_twice_reverts() public {
        _deployProtocol(18, 18, 0); // already bound once in the fixture
        vm.expectRevert(IHoldfastHook.VaultAlreadyBound.selector);
        hook.bindVault(attacker);
    }

    function test_bindVault_zeroAddress_reverts() public {
        _deployProtocol(18, 18, 0);
        HoldfastHook fresh = _deployHook(address(this));
        vm.expectRevert(IHoldfastHook.ZeroAddress.selector);
        fresh.bindVault(address(0));
    }

    // ─── beforeInitialize (SPEC §4.2) ────────────────────────────────────────────────────────────

    function test_beforeInitialize_viaVault_registersPool() public {
        _deployProtocol(18, 18, 0);
        vm.expectEmit(true, false, false, false, address(hook));
        emit IHoldfastHook.PoolRegistered(vault.poolId());
        _initializePool(0);
        assertEq(PoolId.unwrap(hook.poolId()), PoolId.unwrap(vault.poolId()));
    }

    function test_beforeInitialize_notPoolManager_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeInitialize(address(vault), curatedKey, 2 ** 96);
    }

    function test_beforeInitialize_unboundHook_reverts() public {
        _deployProtocol(18, 18, 0);
        HoldfastHook fresh = _deployHook(address(this));
        PoolKey memory k = _key(address(fresh), 3000, address(token0), address(token1));
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.VaultNotBound.selector);
        fresh.beforeInitialize(address(vault), k, 2 ** 96);
    }

    function test_beforeInitialize_senderNotVault_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InitializeSenderNotVault.selector, attacker));
        hook.beforeInitialize(attacker, curatedKey, 2 ** 96);
    }

    function test_beforeInitialize_attackerCannotInitializeThroughPoolManager() public {
        // The real path: anyone may call `manager.initialize`, but the hook refuses every sender but the vault.
        _deployProtocol(18, 18, 0);
        vm.expectRevert(
            _wrapped(
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(IHoldfastHook.InitializeSenderNotVault.selector, attacker)
            )
        );
        vm.prank(attacker);
        manager.initialize(curatedKey, 2 ** 96);
    }

    function test_beforeInitialize_wrongHook_reverts() public {
        _deployProtocol(18, 18, 0);
        PoolKey memory k = _key(attacker, 3000, address(token0), address(token1));
        vm.prank(address(manager));
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.WrongHook.selector, attacker));
        hook.beforeInitialize(address(vault), k, 2 ** 96);
    }

    function test_beforeInitialize_secondPool_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        PoolKey memory k = _key(address(hook), 500, address(token0), address(token1));
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.PoolAlreadyInitialized.selector);
        hook.beforeInitialize(address(vault), k, 2 ** 96);
    }

    function test_beforeInitialize_nativeCurrency_reverts() public {
        _deployProtocol(18, 18, 0);
        PoolKey memory k0 = _key(address(hook), 3000, address(0), address(token1));
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.NativeCurrencyNotSupported.selector);
        hook.beforeInitialize(address(vault), k0, 2 ** 96);
        // currency1 can only be native in a malformed key, but the check covers both sides.
        PoolKey memory k1 = _key(address(hook), 3000, address(token0), address(0));
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.NativeCurrencyNotSupported.selector);
        hook.beforeInitialize(address(vault), k1, 2 ** 96);
    }

    function test_beforeInitialize_dynamicFee_reverts() public {
        _deployProtocol(18, 18, 0);
        PoolKey memory k = _key(address(hook), LPFeeLibrary.DYNAMIC_FEE_FLAG, address(token0), address(token1));
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.DynamicFeeNotSupported.selector);
        hook.beforeInitialize(address(vault), k, 2 ** 96);
    }

    // ─── Gating callbacks (SPEC §4.3, §4.4) ──────────────────────────────────────────────────────

    function test_beforeAddLiquidity_vaultPasses_viaSeed() public {
        _setUpSeededParity(); // the seed adds liquidity with sender == vault
        assertGt(manager.getLiquidity(vault.poolId()), 0);
    }

    function test_beforeAddLiquidity_notPoolManager_reverts() public {
        _setUpSeededParity();
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1, salt: 0});
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeAddLiquidity(address(vault), curatedKey, p, "");
    }

    function test_beforeAddLiquidity_nonVaultSender_reverts() public {
        _setUpSeededParity();
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1, salt: 0});
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.OnlyVaultLiquidity.selector);
        hook.beforeAddLiquidity(attacker, curatedKey, p, "");
    }

    function test_beforeAddLiquidity_beforeBind_rejectsEveryone() public {
        // An unbound hook has `vault == 0`; no real sender is the zero address, so nobody can add.
        _deployProtocol(18, 18, 0);
        HoldfastHook fresh = _deployHook(address(this));
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1, salt: 0});
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.OnlyVaultLiquidity.selector);
        fresh.beforeAddLiquidity(address(this), curatedKey, p, "");
    }

    function test_beforeDonate_alwaysReverts_directAndViaPoolManager() public {
        _setUpSeededParity();
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastHook.DonationsDisabled.selector);
        hook.beforeDonate(address(vault), curatedKey, 1, 1, "");

        vm.expectRevert(
            _wrapped(IHooks.beforeDonate.selector, abi.encodeWithSelector(IHoldfastHook.DonationsDisabled.selector))
        );
        donateRouter.donate(curatedKey, 1, 1, "");
    }

    function test_beforeDonate_notPoolManager_reverts() public {
        _setUpSeededParity();
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeDonate(address(vault), curatedKey, 1, 1, "");
    }

    // ─── Swap path (SPEC §4.5, §4.6): never reverts, tracks range ────────────────────────────────

    function test_swap_doesNotRevert_andReturnsZeroDelta() public {
        _setUpSeededParity();
        BalanceDelta d = swapRouter.swap(curatedKey, _swapParams(true, -1e18), _testSettings(), "");
        assertLt(d.amount0(), 0);
        assertGt(d.amount1(), 0);
    }

    function test_swap_beforeSeed_isNoOpForTracking() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        // No liquidity, no mirrored range: the swap succeeds and tracking stays untouched.
        swapRouter.swap(curatedKey, _swapParams(true, -1e18), _testSettings(), "");
        RangeTracking memory t = hook.rangeTracking();
        assertEq(t.lastUpdate, 0);
        assertFalse(t.inRange);
    }

    function test_afterSwap_tracksTimeInRange() public {
        _setUpSeededParity();
        (bool inRange0,, uint64 secs0) = hook.rangeStats();
        assertTrue(inRange0);
        vm.warp(block.timestamp + 100);
        (,, uint64 secs1) = hook.rangeStats();
        assertEq(secs1 - secs0, 100);
        swapRouter.swap(curatedKey, _swapParams(true, -1e15), _testSettings(), "");
        RangeTracking memory t = hook.rangeTracking();
        assertTrue(t.inRange);
        assertEq(t.lastUpdate, block.timestamp);
        assertEq(t.cumulativeInRangeSeconds, secs1);
    }

    function test_afterSwap_leavingRange_startsOutOfRangeClock() public {
        _setUpSeededParity();
        vm.warp(block.timestamp + 50);
        // Push the price well below the strategy range's lower tick with a big exact-input swap.
        swapRouter.swap(curatedKey, _swapParams(true, -5000e18), _testSettings(), "");
        (int24 lower,) = hook.activeRange();
        (, int24 tick,,) = manager.getSlot0(curatedKey.toId());
        assertLt(tick, lower);
        (bool inRange, uint64 since, uint64 secs) = hook.rangeStats();
        assertFalse(inRange);
        assertEq(since, block.timestamp);
        assertEq(secs, 50);
        // Time out of range does not accrue.
        vm.warp(block.timestamp + 70);
        (, uint64 since2, uint64 secs2) = hook.rangeStats();
        assertEq(since2, since);
        assertEq(secs2, 50);
    }

    function test_beforeSwap_afterSwap_notPoolManager_revert() public {
        _setUpSeededParity();
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), curatedKey, _swapParams(true, -1), "");
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterSwap(address(this), curatedKey, _swapParams(true, -1), BalanceDelta.wrap(0), "");
    }

    // ─── Vault-only setters (SPEC §4.7) ──────────────────────────────────────────────────────────

    function test_setActiveRange_nonVault_reverts() public {
        _setUpSeededParity();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.OnlyVault.selector, attacker));
        vm.prank(attacker);
        hook.setActiveRange(-60, 60);
    }

    function test_setActiveRange_invalidRange_reverts() public {
        _setUpSeededParity();
        vm.startPrank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InvalidActiveRange.selector, int24(60), int24(60)));
        hook.setActiveRange(60, 60);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InvalidActiveRange.selector, int24(120), int24(60)));
        hook.setActiveRange(120, 60);
        vm.stopPrank();
    }

    function test_setActiveRange_updatesMirrorEmitsAndReevaluatesInRange() public {
        _setUpSeededParity();
        (int24 oldLower, int24 oldUpper) = hook.activeRange();
        assertEq(oldLower, -600);
        assertEq(oldUpper, 600);

        vm.warp(block.timestamp + 40);
        // Move the mirrored range entirely above the current tick (0): out of range at once.
        vm.expectEmit(false, false, false, true, address(hook));
        emit IHoldfastHook.ActiveRangeSet(60, 600);
        vm.prank(address(vault));
        hook.setActiveRange(60, 600);

        (int24 lower, int24 upper) = hook.activeRange();
        assertEq(lower, 60);
        assertEq(upper, 600);
        (bool inRange, uint64 since, uint64 secs) = hook.rangeStats();
        assertFalse(inRange);
        assertEq(since, block.timestamp);
        assertEq(secs, 40); // the 40 s under the old range were accrued first

        // And back in range.
        vm.prank(address(vault));
        hook.setActiveRange(-600, 600);
        (bool inRange2,,) = hook.rangeStats();
        assertTrue(inRange2);
    }

    function test_setPeriod_nonVault_reverts() public {
        _setUpSeededParity();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.OnlyVault.selector, attacker));
        vm.prank(attacker);
        hook.setPeriod(1, uint64(block.timestamp + 1 days));
    }

    function test_setPeriod_storesIndexAndEnd_andEmits() public {
        _setUpSeededParity();
        uint64 newEnd = uint64(block.timestamp + 2 days);
        vm.expectEmit(true, false, false, true, address(hook));
        emit IHoldfastHook.PeriodSet(1, newEnd);
        vm.prank(address(vault));
        hook.setPeriod(1, newEnd);
        assertEq(hook.periodIndex(), 1);
        assertEq(hook.periodEnd(), newEnd);
    }

    /// @dev ADR-017: every `setPeriod` re-arms the boundary trigger.
    function test_setPeriod_clearsBoundaryFired() public {
        _setUpSeededParity();
        // Nothing in M2 fires the boundary (that is M3), so set the packed flag directly: slot 2, byte offset 16
        // (`forge inspect HoldfastHook storage-layout`). The assertion below fails loudly if the layout moves.
        bytes32 packed = vm.load(address(hook), bytes32(uint256(2)));
        vm.store(address(hook), bytes32(uint256(2)), bytes32(uint256(packed) | (uint256(1) << 128)));
        assertTrue(hook.boundaryFired());
        vm.prank(address(vault));
        hook.setPeriod(1, uint64(block.timestamp + 1 days));
        assertFalse(hook.boundaryFired());
    }

    function test_setPeriod_firstCall_acceptsAnyIndex() public {
        _deployProtocol(18, 18, 0);
        vm.prank(address(vault));
        hook.setPeriod(7, uint64(block.timestamp + 1));
        assertEq(hook.periodIndex(), 7);
    }

    function test_setPeriod_endNotInFuture_reverts() public {
        _setUpSeededParity();
        uint64 nowTs = uint64(block.timestamp);
        vm.startPrank(address(vault));
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InvalidPeriod.selector, uint64(1), nowTs));
        hook.setPeriod(1, nowTs);
        vm.stopPrank();
    }

    function test_setPeriod_notAdvancing_reverts() public {
        _setUpSeededParity();
        uint64 end = hook.periodEnd();
        vm.startPrank(address(vault));
        // same index
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InvalidPeriod.selector, uint64(0), end + 1));
        hook.setPeriod(0, end + 1);
        // same end
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InvalidPeriod.selector, uint64(1), end));
        hook.setPeriod(1, end);
        // earlier end
        vm.expectRevert(abi.encodeWithSelector(IHoldfastHook.InvalidPeriod.selector, uint64(1), end - 1));
        hook.setPeriod(1, end - 1);
        vm.stopPrank();
    }

    // ─── Views ───────────────────────────────────────────────────────────────────────────────────

    function test_views_afterSeed() public {
        _setUpSeededParity();
        assertEq(hook.vault(), address(vault));
        assertEq(hook.periodIndex(), 0);
        assertEq(hook.periodEnd(), uint64(START_TIME + 3600));
        assertFalse(hook.boundaryFired());
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    function _testSettings() internal pure returns (PoolSwapTest.TestSettings memory) {
        return PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
    }
}

/// @dev Fuzzing runs from the `setUp` snapshot, so the expensive hook-address mining happens once.
contract HoldfastHookSwapFuzzTest is HoldfastFixture {
    function setUp() public {
        _setUpSeededParity();
    }

    /// @dev CLAUDE.md rule 4: no swap, at any size, direction or time, reverts because of Holdfast.
    function testFuzz_swap_neverReverts(
        bool zeroForOne,
        uint64 amount,
        uint32 dt
    ) public {
        amount = uint64(bound(amount, 1e6, 100e18));
        vm.warp(block.timestamp + bound(dt, 0, 30 days));
        swapRouter.swap(
            curatedKey,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(uint256(amount)),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
