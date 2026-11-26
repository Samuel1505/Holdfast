// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Vm} from "forge-std/Vm.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {IHoldfastLens} from "src/interfaces/IHoldfastLens.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {EpochMath} from "src/libraries/EpochMath.sol";
import {ITrancheToken} from "src/interfaces/ITrancheToken.sol";
import {CuratorPolicy, LedgerBuckets, PairAmounts, Params, PeriodState, VaultConfig} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";
import {FeeOnTransferToken} from "../utils/FeeOnTransferToken.sol";
import {MockERC20Decimals} from "../utils/MockERC20Decimals.sol";
import {ZeroPriceOracle} from "../utils/ZeroPriceOracle.sol";

/// @dev `HoldfastVault` construction, initialisation, seeding and the unlock dispatcher against a real
///      PoolManager (SPEC.md §3.2, §5.2; ARCHITECTURE.md §3).
contract HoldfastVaultTest is HoldfastFixture {
    using StateLibrary for *;

    address internal attacker = makeAddr("attacker");

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    /// @dev Builds a vault from a (possibly broken) configuration; external so `vm.expectRevert` can see it.
    function newVault(
        VaultConfig memory cfg,
        Params memory p,
        CuratorPolicy memory pol
    ) external returns (address) {
        return address(new HoldfastVault(cfg, p, pol));
    }

    function _expectNewVaultRevert(
        bytes memory err,
        VaultConfig memory cfg
    ) internal {
        vm.expectRevert(err);
        this.newVault(cfg, _defaultParams(18), _defaultPolicy());
    }

    function _zero() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IHoldfastVault.ZeroAddress.selector);
    }

    function _positionLiquidity(
        int24 lower,
        int24 upper,
        bytes32 salt
    ) internal view returns (uint128 liquidity) {
        (liquidity,,) = manager.getPositionInfo(vault.poolId(), address(vault), lower, upper, salt);
    }

    function _seededEvent() internal view returns (uint256 shares, uint128 vaultL, uint128 benchL) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == IHoldfastVault.Seeded.selector) {
                (,, shares, vaultL, benchL) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint128, uint128));
                return (shares, vaultL, benchL);
            }
        }
        revert("Seeded not emitted");
    }

    // ─── constructor ─────────────────────────────────────────────────────────────────────────────

    function test_constructor_storesImmutablesAndDeploysTokens() public {
        _deployProtocol(18, 18, 0);
        assertEq(vault.poolManager(), address(manager));
        assertEq(vault.hook(), address(hook));
        assertEq(vault.token0(), address(token0));
        assertEq(vault.token1(), address(token1));
        assertEq(vault.fee(), FEE);
        assertEq(vault.tickSpacing(), TICK_SPACING);
        assertEq(vault.benchmarkHalfWidthTicks(), BENCHMARK_HALF_WIDTH);
        assertEq(vault.minRequestQuote(), 1e18);
        assertEq(vault.minBenchmarkLiquidity(), 1);
        assertEq(vault.owner(), address(this));
        assertEq(vault.guardian(), guardian);
        assertEq(vault.curator(), curator);
        assertEq(vault.oracle(), address(oracle));
        assertEq(vault.VAULT_SALT(), bytes32(uint256(1)));
        assertEq(vault.BENCHMARK_SALT(), bytes32(uint256(2)));
        assertEq(uint8(vault.state()), uint8(PeriodState.Uninitialized));
        assertFalse(vault.poolInitialized());

        ITrancheToken stable = ITrancheToken(vault.stableToken());
        ITrancheToken active = ITrancheToken(vault.activeToken());
        assertEq(stable.vault(), address(vault));
        assertEq(active.vault(), address(vault));
        assertEq(stable.symbol(), "hfSTABLE");
        assertEq(active.symbol(), "hfACTIVE");
        assertEq(stable.name(), "Holdfast StableLP");
        assertEq(active.name(), "Holdfast ActiveLP");
        assertEq(stable.decimals(), 18);
        assertEq(active.decimals(), 18);

        Params memory p = lens.params();
        assertEq(p.periodLength, 3600);
        assertEq(p.benchmarkBps, 10);
        CuratorPolicy memory pol = lens.policy();
        assertEq(pol.keeperHalfWidthTicks, 600);
    }

    /// @dev ADR-026: the offset follows the quote token's decimals.
    function test_constructor_shareOffset_followsQuoteDecimals() public {
        _deployProtocol(18, 6, 0);
        assertEq(vault.shareDecimalsOffset(), 12);
        assertEq(vault.virtualShares(), 1e12);
        _deployProtocol(18, 18, 0);
        assertEq(vault.shareDecimalsOffset(), 6);
        assertEq(vault.virtualShares(), 1e6);
        _deployProtocol(18, 8, 0);
        assertEq(vault.shareDecimalsOffset(), 10);
    }

    function test_constructor_quoteDecimalsAbove18_reverts() public {
        _deployManagerAndTokens(18, 19);
        hook = _deployHook(address(this));
        oracle = new MockPriceOracle(address(this), 2 ** 96);
        vm.expectRevert(abi.encodeWithSelector(EpochMath.QuoteDecimalsTooLarge.selector, uint8(19)));
        this.newVault(_baseConfig(), _defaultParams(19), _defaultPolicy());
    }

    function test_constructor_zeroAddresses_revert() public {
        _deployProtocol(18, 18, 0);
        VaultConfig memory c = _baseConfig();
        c.owner = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.poolManager = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.hook = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.token0 = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.token1 = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.oracle = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.guardian = address(0);
        _expectNewVaultRevert(_zero(), c);
        c = _baseConfig();
        c.curator = address(0);
        _expectNewVaultRevert(_zero(), c);
    }

    function test_constructor_tokensNotSorted_reverts() public {
        _deployProtocol(18, 18, 0);
        VaultConfig memory c = _baseConfig();
        (c.token0, c.token1) = (c.token1, c.token0);
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.TokensNotSorted.selector, c.token0, c.token1), c);
        c = _baseConfig();
        c.token1 = c.token0;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.TokensNotSorted.selector, c.token0, c.token1), c);
    }

    function test_constructor_invalidFee_reverts() public {
        _deployProtocol(18, 18, 0);
        VaultConfig memory c = _baseConfig();
        c.fee = LPFeeLibrary.DYNAMIC_FEE_FLAG;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.InvalidFee.selector, c.fee), c);
        c.fee = LPFeeLibrary.MAX_LP_FEE + 1;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.InvalidFee.selector, c.fee), c);
    }

    function test_constructor_invalidTickSpacing_reverts() public {
        _deployProtocol(18, 18, 0);
        VaultConfig memory c = _baseConfig();
        c.tickSpacing = 0;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickSpacing.selector, int24(0)), c);
        c.tickSpacing = int24(type(int16).max) + 1;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickSpacing.selector, c.tickSpacing), c);
        c.tickSpacing = -60;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.InvalidTickSpacing.selector, c.tickSpacing), c);
    }

    function test_constructor_invalidBenchmarkHalfWidth_reverts() public {
        _deployProtocol(18, 18, 0);
        VaultConfig memory c = _baseConfig();
        c.benchmarkHalfWidthTicks = 0;
        _expectNewVaultRevert(
            abi.encodeWithSelector(IHoldfastVault.InvalidBenchmarkHalfWidth.selector, uint24(0), TICK_SPACING), c
        );
        c.benchmarkHalfWidthTicks = 61;
        _expectNewVaultRevert(
            abi.encodeWithSelector(IHoldfastVault.InvalidBenchmarkHalfWidth.selector, uint24(61), TICK_SPACING), c
        );
    }

    function test_constructor_zeroMinimums_revert() public {
        _deployProtocol(18, 18, 0);
        VaultConfig memory c = _baseConfig();
        c.minRequestQuote = 0;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.ZeroAmount.selector), c);
        c = _baseConfig();
        c.minBenchmarkLiquidity = 0;
        _expectNewVaultRevert(abi.encodeWithSelector(IHoldfastVault.ZeroAmount.selector), c);
    }

    function test_constructor_paramOutOfBounds_reverts() public {
        _deployProtocol(18, 18, 0);
        Params memory p = _defaultParams(18);
        p.periodLength = 599;
        vm.expectRevert(
            abi.encodeWithSelector(
                IHoldfastVault.ParamOutOfBounds.selector, uint8(0), uint256(599), uint256(600), uint256(30 days)
            )
        );
        this.newVault(_baseConfig(), p, _defaultPolicy());
    }

    function test_constructor_policyOutOfBounds_reverts() public {
        _deployProtocol(18, 18, 0);
        CuratorPolicy memory pol = _defaultPolicy();
        pol.keeperHalfWidthTicks = 0;
        vm.expectRevert(
            abi.encodeWithSelector(IHoldfastVault.PolicyOutOfBounds.selector, pol.minWidthTicks, pol.maxWidthTicks)
        );
        this.newVault(_baseConfig(), _defaultParams(18), pol);
    }

    // ─── initialize (SPEC §5.2) ──────────────────────────────────────────────────────────────────

    function test_initialize_createsPool_emits_andLeavesUninitialized() public {
        _deployProtocol(18, 18, 0);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.PoolInitialized(vault.poolId(), TickMath.getSqrtPriceAtTick(0));
        _initializePool(0);

        (uint160 sqrtP, int24 tick,,) = manager.getSlot0(vault.poolId());
        assertEq(sqrtP, TickMath.getSqrtPriceAtTick(0));
        assertEq(tick, 0);
        assertTrue(vault.poolInitialized());
        assertEq(uint8(vault.state()), uint8(PeriodState.Uninitialized));
        assertEq(PoolId.unwrap(hook.poolId()), PoolId.unwrap(vault.poolId()));
    }

    function test_initialize_nonOwner_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vm.prank(attacker);
        vault.initialize(2 ** 96);
    }

    function test_initialize_twice_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vm.expectRevert(IHoldfastVault.AlreadyInitialized.selector);
        vault.initialize(2 ** 96);
    }

    function test_initialize_hookNotBoundToThisVault_reverts() public {
        // A vault whose hook was bound to someone else cannot initialize its pool.
        _deployManagerAndTokens(18, 18);
        hook = _deployHook(address(this));
        oracle = new MockPriceOracle(address(this), 2 ** 96);
        vault = new HoldfastVault(_baseConfig(), _defaultParams(18), _defaultPolicy());
        hook.bindVault(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(IHoldfastHook.InitializeSenderNotVault.selector, address(vault)),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        vault.initialize(2 ** 96);
    }

    // ─── seed: revert paths (SPEC §5.2) ──────────────────────────────────────────────────────────

    function test_seed_beforeInitialize_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.expectRevert(IHoldfastVault.NotInitialized.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_nonOwner_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vm.prank(attacker);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_twice_reverts() public {
        _setUpSeededParity();
        vm.expectRevert(IHoldfastVault.AlreadySeeded.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_zeroAmounts_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
        vault.seed(0, 0);
    }

    function test_seed_oracleDown_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        oracle.setUnavailable(true);
        vm.expectRevert(IHoldfastVault.OracleUnavailable.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_oracleStale_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        oracle.setPriceAt(2 ** 96, uint64(block.timestamp - 3601)); // maxOracleAge is 3600
        vm.expectRevert(IHoldfastVault.OracleUnavailable.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_oracleAtExactMaxAge_isAccepted() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        oracle.setPriceAt(2 ** 96, uint64(block.timestamp - 3600));
        _seed(1000e18, 1000e18);
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
    }

    function test_seed_oracleTimestampInFuture_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        oracle.setPriceAt(2 ** 96, uint64(block.timestamp + 1));
        vm.expectRevert(IHoldfastVault.OracleUnavailable.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_oracleZeroPrice_reverts() public {
        _deployManagerAndTokens(18, 18);
        hook = _deployHook(address(this));
        VaultConfig memory c = _baseConfig();
        c.oracle = address(new ZeroPriceOracle());
        vault = new HoldfastVault(c, _defaultParams(18), _defaultPolicy());
        hook.bindVault(address(vault));
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        vault.initialize(2 ** 96);
        vm.expectRevert(IHoldfastVault.OracleUnavailable.selector);
        vault.seed(1000e18, 1000e18);
    }

    /// @dev T-07: seeding while spot is away from the oracle is refused.
    function test_seed_spotFarFromOracle_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        oracle.setPrice(TickMath.getSqrtPriceAtTick(120)); // ~1.2% above spot; maxOracleDeviationBps is 50
        vm.expectPartialRevert(IHoldfastVault.SpotDeviationTooHigh.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_valueBelowHundredTimesMinRequest_reverts() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        // minRequestQuote is 1e18, so the floor is 100e18; 40 + 40 is 80e18 at price 1.
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.SeedTooSmall.selector, 80e18, 100e18));
        vault.seed(40e18, 40e18);
    }

    function test_seed_valueExactlyAtFloor_isAccepted() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        _seed(50e18, 50e18);
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
    }

    function test_seed_benchmarkLiquidityBelowMinimum_reverts() public {
        _deployManagerAndTokens(18, 18);
        _wire(0, _defaultParams(18), _defaultPolicy(), type(uint128).max);
        _initializePool(0);
        vm.expectPartialRevert(IHoldfastVault.SeedTooSmall.selector);
        vault.seed(1000e18, 1000e18);
    }

    function test_seed_singleSidedAmount_hasNoBenchmarkLiquidity_reverts() public {
        // Strategy and benchmark ranges straddle the price, so a one-token contribution buys no liquidity.
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.SeedTooSmall.selector, uint256(0), uint256(1)));
        vault.seed(1000e18, 0);
    }

    function test_seed_feeOnTransferToken_reverts() public {
        _deployManagerAndTokens(18, 18);
        // Replace token1 by a fee-on-transfer token sorted above token0.
        FeeOnTransferToken fot = new FeeOnTransferToken("FoT", "FOT", 18);
        while (address(fot) <= address(token0)) {
            fot = new FeeOnTransferToken("FoT", "FOT", 18);
        }
        token1 = fot;
        _wire(0, _defaultParams(18), _defaultPolicy(), 1);
        _initializePool(0);
        // The vault asks for 1000e18 of token0, then 1000e18 of token1; the PoolManager receives 990e18.
        vm.expectRevert(
            abi.encodeWithSelector(
                IHoldfastVault.UnexpectedAmountSettled.selector, curatedKey.currency1, 1000e18, 990e18
            )
        );
        vault.seed(1000e18, 1000e18);
    }

    // ─── seed: happy path ────────────────────────────────────────────────────────────────────────

    function test_seed_parity_createsBothPositionsAndOpensPeriodZero() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vm.recordLogs();
        uint256 shares = _seed(1000e18, 1000e18);
        (uint256 eventShares, uint128 vaultL, uint128 benchL) = _seededEvent();

        // Positions exist under the right owner, salts and ranges; nothing sits in an unsalted position.
        assertEq(vault.vaultLower(), -600);
        assertEq(vault.vaultUpper(), 600);
        assertEq(vault.benchLower(), -120);
        assertEq(vault.benchUpper(), 120);
        assertEq(_positionLiquidity(-600, 600, vault.VAULT_SALT()), vaultL);
        assertEq(_positionLiquidity(-120, 120, vault.BENCHMARK_SALT()), benchL);
        assertEq(_positionLiquidity(-600, 600, bytes32(0)), 0);
        assertGt(vaultL, 0);
        assertGt(benchL, 0);
        assertEq(eventShares, shares);

        // State machine and hook mirror.
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
        (uint64 index, uint64 start, uint64 end) = vault.currentPeriod();
        assertEq(index, 0);
        assertEq(start, START_TIME);
        assertEq(end, START_TIME + 3600);
        assertEq(hook.periodIndex(), 0);
        assertEq(hook.periodEnd(), end);
        assertFalse(hook.boundaryFired());
        (int24 lo, int24 hi) = hook.activeRange();
        assertEq(lo, -600);
        assertEq(hi, 600);
        (bool inRange,,) = hook.rangeStats();
        assertTrue(inRange);

        // Ledger: J == A == V0 + B0, S == E == 0 (I-02 at seed), benchmark is ~benchmarkBps of A.
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(s, 0);
        assertEq(e, 0);
        assertEq(j, v0 + b0, "J == A");
        assertApproxEqAbs(v0 + b0, 2000e18, 4, "A is the contribution up to rounding");
        assertApproxEqRel(b0 * 1e6 / (v0 + b0), 1000, 0.01e18, "benchmark is ~10 bps (1000 ppm)");

        // Shares: owner holds exactly sharesFor(A) of ActiveLP at the empty-tranche price (ADR-022/026).
        assertEq(shares, EpochMath.sharesFor(j, 0, 0, vault.virtualShares()));
        assertEq(ITrancheToken(vault.activeToken()).balanceOf(address(this)), shares);
        assertEq(ITrancheToken(vault.activeToken()).totalSupply(), shares);
        assertEq(ITrancheToken(vault.stableToken()).totalSupply(), 0);
    }

    function test_seed_custody_vaultHoldsNoErc20_poolManagerHoldsAll_andLedgerReconciles() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        uint256 b0Before = token0.balanceOf(address(this));
        uint256 b1Before = token1.balanceOf(address(this));
        // Lopsided on purpose: the pool takes the two tokens in price proportion, so the surplus token1 is idle.
        _seed(1000e18, 1500e18);

        // The owner paid exactly the contribution; the vault holds no ERC-20 (ARCHITECTURE §1.2).
        assertEq(b0Before - token0.balanceOf(address(this)), 1000e18);
        assertEq(b1Before - token1.balanceOf(address(this)), 1500e18);
        assertEq(token0.balanceOf(address(vault)), 0);
        assertEq(token1.balanceOf(address(vault)), 0);
        assertEq(token0.balanceOf(address(manager)), 1000e18);
        assertEq(token1.balanceOf(address(manager)), 1500e18);

        // What the positions did not take is idle, as 6909 claims, and the buckets reconcile (I-01).
        LedgerBuckets memory b = lens.buckets();
        assertGt(uint256(b.strategyIdle.amount1), 400e18, "surplus token1 is idle on the strategy side");
        assertLt(uint256(b.strategyIdle.amount0), 1e6, "token0 is used up to rounding");
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
        assertEq(b.bond1, 0);
        assertEq(b.pendingDeposit[0].amount0 + b.pendingDeposit[1].amount0 + b.withdrawalPayout.amount0, 0);
    }

    function test_seed_allocatesBenchmarkBpsToBenchmarkSide() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        _seed(1000e18, 1000e18);
        LedgerBuckets memory b = lens.buckets();
        // Position amounts + idle on each side equal the allotment (1000e18 * 10 bps = 1e18 each token).
        uint128 benchL = _positionLiquidity(-120, 120, vault.BENCHMARK_SALT());
        assertGt(benchL, 0);
        assertLe(uint256(b.benchmarkIdle.amount0), 1e18);
        assertLe(uint256(b.benchmarkIdle.amount1), 1e18);
        assertLe(uint256(b.strategyIdle.amount0), 999e18);
        assertLe(uint256(b.strategyIdle.amount1), 999e18);
    }

    function test_seed_sixDecimalQuote_oneWholeTokenIsOneShare() public {
        // 18-decimal base token against a 6-decimal quote at ~2000 quote per base (tick -200_340 is 60-aligned).
        _deployProtocol(18, 6, -200_340);
        _initializePool(-200_340);
        uint256 shares = _seed(10e18, 20_000e6);
        (,,, uint256 v0, uint256 b0) = vault.ledger();
        uint256 a = v0 + b0;
        uint256 contributed = PriceMath.valueInQuote(10e18, 20_000e6, TickMath.getSqrtPriceAtTick(-200_340));
        assertApproxEqRel(contributed, 40_000e6, 0.01e18, "the contribution is ~40,000 quote tokens");
        assertApproxEqRel(a, contributed, 1e9, "A is the contribution, up to rounding");
        // ADR-026: with 6 decimals one whole quote token (1e6 raw) mints one whole share (1e18 wei).
        assertEq(shares, a * 1e12);
        assertApproxEqRel(shares, 40_000e18, 0.01e18);
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
    }

    function test_seed_eighteenDecimalQuote_mintsOffsetMultiple() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        uint256 shares = _seed(1000e18, 1000e18);
        (,,, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(shares, (v0 + b0) * 1e6);
    }

    function test_seed_oracleDeviationWithinBound_isAccepted() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        oracle.setPrice(TickMath.getSqrtPriceAtTick(40)); // ~0.4% above spot, inside the 0.5% bound
        _seed(1000e18, 1000e18);
        assertEq(uint8(vault.state()), uint8(PeriodState.Open));
        // J is measured at the oracle price, so A differs from the contribution only by the deviation.
        (,,, uint256 v0, uint256 b0) = vault.ledger();
        assertApproxEqRel(v0 + b0, 2000e18, 0.005e18);
    }

    function test_seed_roundsBenchmarkAllotmentDown() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        // 10 bps of 100e18 + 7 wei: the benchmark must never receive more than benchmarkBps of a contribution.
        _seed(100e18 + 7, 100e18 + 7);
        LedgerBuckets memory b = lens.buckets();
        assertLe(uint256(b.benchmarkIdle.amount0), uint256(100e18 + 7) * 10 / 10_000);
    }

    // ─── unlock dispatcher (V4_INTEGRATION §6) ───────────────────────────────────────────────────

    function test_unlockCallback_notPoolManager_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.expectRevert(IHoldfastVault.NotPoolManager.selector);
        vault.unlockCallback(abi.encode(uint8(1), bytes("")));
    }

    function test_unlockCallback_unknownAction_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastVault.UnknownAction.selector);
        vault.unlockCallback(abi.encode(uint8(99), bytes("")));
        vm.prank(address(manager));
        vm.expectRevert(IHoldfastVault.UnknownAction.selector);
        vault.unlockCallback(abi.encode(uint8(0), bytes("")));
    }

    /// @dev An attacker who calls `manager.unlock` reaches only their own callback, never the vault's.
    function test_unlock_byAttacker_doesNotReachVaultCallback() public {
        _setUpSeededParity();
        UnlockProbe probe = new UnlockProbe(manager);
        probe.run();
        assertEq(probe.calls(), 1);
        _assertLedgerReconciles();
    }

    /// @dev Every action the dispatcher knows ends with no unsettled delta. Extend the list as actions are added.
    function test_everyUnlockPath_leavesZeroUnsettledDeltas() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        _assertNoUnsettledDeltas(); // pool initialisation touches no deltas
        _seed(1000e18, 1000e18); // ACTION_SEED
        _assertNoUnsettledDeltas();
        _assertLedgerReconciles();
    }

    // ─── interface conformance: calls through IHoldfastVault (ABI pinning) ───────────────────────

    function test_abi_viewsMatchIHoldfastVault() public {
        _setUpSeededParity();
        IHoldfastVault v = IHoldfastVault(address(vault));
        assertEq(v.poolManager(), address(manager));
        assertEq(v.hook(), address(hook));
        assertEq(v.stableToken(), vault.stableToken());
        assertEq(v.activeToken(), vault.activeToken());
        assertEq(v.benchmarkHalfWidthTicks(), BENCHMARK_HALF_WIDTH);
        assertEq(v.minRequestQuote(), 1e18);
        assertEq(v.oracle(), address(oracle));
        assertEq(v.guardian(), guardian);
        assertEq(uint8(v.state()), uint8(PeriodState.Open));
        (uint64 index, uint64 start, uint64 end) = v.currentPeriod();
        assertEq(index, 0);
        assertEq(start, START_TIME);
        assertEq(end, START_TIME + 3600);
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = v.ledger();
        assertEq(s + e, 0);
        assertEq(j, v0 + b0);
        assertEq(IHoldfastLens(address(lens)).params().periodLength, 3600);
        assertEq(IHoldfastLens(address(lens)).policy().keeperHalfWidthTicks, 600);
        assertEq(v.settlement(), address(settlement));
        PoolKey memory k = v.poolKey();
        assertEq(Currency.unwrap(k.currency0), address(token0));
        assertEq(Currency.unwrap(k.currency1), address(token1));
        assertEq(k.fee, FEE);
        assertEq(k.tickSpacing, TICK_SPACING);
        assertEq(address(k.hooks), address(hook));
        assertEq(lens.accountedBalance(k.currency0), manager.balanceOf(address(vault), currency0Id()));
    }

    function test_abi_initializeAndSeedSelectorsMatchInterface() public {
        _deployProtocol(18, 18, 0);
        IHoldfastVault v = IHoldfastVault(address(vault));
        v.initialize(TickMath.getSqrtPriceAtTick(0));
        uint256 shares = v.seed(1000e18, 1000e18);
        assertGt(shares, 0);
    }

    function test_accountedBalance_unknownCurrency_isZero() public {
        _setUpSeededParity();
        assertEq(lens.accountedBalance(Currency.wrap(attacker)), 0);
    }

    // ─── ownership (Ownable2Step) ────────────────────────────────────────────────────────────────

    function test_ownership_twoStepTransfer() public {
        _deployProtocol(18, 18, 0);
        vault.transferOwnership(attacker);
        assertEq(vault.owner(), address(this));
        assertEq(vault.pendingOwner(), attacker);
        vm.prank(attacker);
        vault.acceptOwnership();
        assertEq(vault.owner(), attacker);
    }
}

/// @dev A stranger's unlock: the PoolManager calls back the stranger, never the vault.
contract UnlockProbe is IUnlockCallback {
    IPoolManager internal immutable manager;
    uint256 public calls;

    constructor(
        IPoolManager manager_
    ) {
        manager = manager_;
    }

    function run() external {
        manager.unlock("");
    }

    function unlockCallback(
        bytes calldata
    ) external returns (bytes memory) {
        ++calls;
        return "";
    }
}

/// @dev Fuzzing runs from the `setUp` snapshot, so the pool is deployed and initialised once.
contract HoldfastVaultSeedFuzzTest is HoldfastFixture {
    using StateLibrary for *;

    function setUp() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
    }

    /// @dev For any valid contribution: the ledger reconciles (I-01), no delta is left open, J == V0 + B0, the owner
    ///      pays exactly the contribution, the vault holds no ERC-20, and the pool's active liquidity is exactly the
    ///      two positions (I-03).
    function testFuzz_seed_invariantsHold(
        uint256 amount0,
        uint256 amount1
    ) public {
        // Price is 1.0, so each side at least 50e18 clears the 100 x minRequestQuote floor.
        amount0 = bound(amount0, 50e18, 1e27);
        amount1 = bound(amount1, 50e18, 1e27);
        uint256 before0 = token0.balanceOf(address(this));
        uint256 before1 = token1.balanceOf(address(this));

        uint256 shares = _seed(amount0, amount1);

        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = vault.ledger();
        assertEq(s + e, 0);
        assertEq(j, v0 + b0);
        assertEq(shares, EpochMath.sharesFor(j, 0, 0, vault.virtualShares()));
        assertEq(before0 - token0.balanceOf(address(this)), amount0);
        assertEq(before1 - token1.balanceOf(address(this)), amount1);
        assertEq(token0.balanceOf(address(vault)) + token1.balanceOf(address(vault)), 0);

        (uint128 vl,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.vaultLower(), vault.vaultUpper(), vault.VAULT_SALT()
        );
        (uint128 bl,,) = manager.getPositionInfo(
            vault.poolId(), address(vault), vault.benchLower(), vault.benchUpper(), vault.BENCHMARK_SALT()
        );
        // Both ranges contain the current tick, so the pool's active liquidity is the sum.
        assertEq(manager.getLiquidity(vault.poolId()), uint256(vl) + bl);
    }
}
