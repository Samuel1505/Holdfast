// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHoldfastFlows, FlowBucket} from "src/interfaces/IHoldfastFlows.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {Waterfall} from "src/libraries/Waterfall.sol";
import {LedgerBuckets, PeriodRecord, Tranche} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice M5 + M6 through real settlements: tranche waterfall, deposits, withdrawals, claims, refunds (SPEC.md §6, §8.4-§8.6;
///         ACCOUNTING.md §6, §8). These are also the building blocks of DEMO.md scenarios A and C. The exactness identity
///         `S + J + E == A` and the bucket reconciliation (I-01) are asserted after every settlement.
contract FlowsIntegrationTest is HoldfastFixture {
    address internal alice = makeAddr("alice"); // StableLP
    address internal bob = makeAddr("bob"); // ActiveLP

    function setUp() public {
        _setUpSeededWithBondAndReference(50e18);
        _fund(alice, 20_000e18);
        _fund(bob, 20_000e18);
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    function _fund(
        address who,
        uint256 amount
    ) internal {
        token0.mint(who, amount);
        token1.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(vault), type(uint256).max);
        token1.approve(address(vault), type(uint256).max);
        IERC20(vault.stableToken()).approve(address(flows), type(uint256).max);
        IERC20(vault.activeToken()).approve(address(flows), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(
        address who,
        Tranche t,
        uint256 a0,
        uint256 a1
    ) internal returns (uint64 epoch) {
        vm.prank(who);
        epoch = flows.requestDeposit(t, a0, a1);
    }

    function _claim(
        address who,
        uint64 epoch,
        Tranche t
    ) internal {
        vm.prank(who);
        flows.claim(epoch, t);
    }

    /// @dev The exactness invariant (ACCOUNTING.md §9.2): `S + J + E` equals the live assets `V0 + B0` the ledger re-based to.
    function _assertExact() internal view {
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = lens.ledger();
        assertEq(s + j + e, v0 + b0, "S + J + E == A");
        _assertLedgerReconciles();
    }

    function _valueAt(
        uint256 a0,
        uint256 a1
    ) internal view returns (uint256) {
        return PriceMath.valueInQuote(a0, a1, _spot());
    }

    /// @dev Alice deposits 200 StableLP, bob 400 ActiveLP, one settlement, both claim.
    function _liveDeposits() internal {
        uint64 e = _deposit(alice, Tranche.Stable, 100e18, 100e18);
        _deposit(bob, Tranche.Active, 200e18, 200e18);
        _chop(1, 5e18);
        _closePeriod();
        _claim(alice, e, Tranche.Stable);
        _claim(bob, e, Tranche.Active);
        _assertExact();
    }

    // ─── deposits ────────────────────────────────────────────────────────────────────────────────

    function test_deposit_parksTokensAsPending_untilTheSettlement() public {
        uint256 before0 = token0.balanceOf(alice);
        _deposit(alice, Tranche.Stable, 100e18, 100e18);
        assertEq(before0 - token0.balanceOf(alice), 100e18);
        LedgerBuckets memory b = lens.buckets();
        assertEq(b.pendingDeposit[0].amount0, 100e18);
        assertEq(b.pendingDeposit[0].amount1, 100e18);
        _assertLedgerReconciles();
    }

    function test_deposit_settle_claim_mintsSharesAtTheEpochPrice_andKeepsTheIdentity() public {
        _liveDeposits();
        (uint256 s, uint256 j,,,) = lens.ledger();
        assertApproxEqAbs(s, 200e18, 1e15, "S is the StableLP deposit (plus at most a coupon)");
        assertGt(j, 2000e18 + 399e18, "J is the seed plus bob's deposit, plus fees");
        assertGt(IERC20(vault.stableToken()).balanceOf(alice), 0);
        assertGt(IERC20(vault.activeToken()).balanceOf(bob), 0);
        assertEq(lens.buckets().pendingDeposit[0].amount0, 0, "pending drained into the positions");
    }

    function test_cancelDeposit_returnsTheTokens() public {
        uint256 before1 = token1.balanceOf(alice);
        uint64 e = _deposit(alice, Tranche.Stable, 0, 50e18);
        vm.prank(alice);
        flows.cancelDeposit(e, Tranche.Stable);
        assertEq(token1.balanceOf(alice), before1);
        assertEq(lens.buckets().pendingDeposit[0].amount1, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastFlows.NothingToClaim.selector, e, Tranche.Stable));
        flows.cancelDeposit(e, Tranche.Stable);
    }

    function test_request_zeroAmount_reverts() public {
        vm.prank(alice);
        vm.expectRevert(IHoldfastFlows.ZeroAmount.selector);
        flows.requestDeposit(Tranche.Stable, 0, 0);
        vm.prank(alice);
        vm.expectRevert(IHoldfastFlows.ZeroAmount.selector);
        flows.requestWithdraw(Tranche.Stable, 0);
    }

    function test_request_whileClosing_reverts() public {
        _warpToPeriodEnd();
        _syncOracleToSpot();
        _swapExactIn(true, 1e18); // the first swap past the boundary freezes the period
        vm.prank(alice);
        vm.expectRevert(IHoldfastFlows.RequestsClosed.selector);
        flows.requestDeposit(Tranche.Stable, 1e18, 1e18);
    }

    function test_claim_beforeSettlement_andTwice_revert() public {
        uint64 e = _deposit(alice, Tranche.Stable, 100e18, 100e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastFlows.EpochNotSettled.selector, e));
        flows.claim(e, Tranche.Stable);
        _closePeriod();
        _claim(alice, e, Tranche.Stable);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastFlows.NothingToClaim.selector, e, Tranche.Stable));
        flows.claim(e, Tranche.Stable);
    }

    function test_bookPrimitives_areBookOnly() public {
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.NotBook.selector, address(this)));
        vault.payFromBucket(FlowBucket.Withdrawal, address(this), 1, 1);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastFlows.OnlyVault.selector, address(this)));
        flows.settleEpoch(0, 0, 0, 0);
    }

    // ─── scenario A: a gain pays StableLP its coupon first ──────────────────────────────────────

    function test_scenarioA_gain_paysTheSeniorCoupon_andJuniorTakesTheRest() public {
        _liveDeposits();
        (uint256 s0, uint256 j0,,,) = lens.ledger();
        _chop(3, 20e18);
        PeriodRecord memory r = _closePeriod();
        (uint256 s1, uint256 j1,,,) = lens.ledger();
        uint256 coupon = Waterfall.coupon(s0, 500, r.settledAt - r.periodStart);
        assertGt(coupon, 0);
        assertApproxEqAbs(s1 - s0, coupon, 1e3, "StableLP receives exactly its target coupon from the gain");
        assertGt(j1, j0, "ActiveLP keeps the gain above the coupon");
        _assertExact();
    }

    // ─── scenario C: a market drop falls on ActiveLP, StableLP is untouched, withdrawal paid in kind ─

    function test_scenarioC_marketDrop_hitsActiveLP_leavesStableLP_andPaysTheWithdrawalInKind() public {
        _liveDeposits();
        uint256 aliceShares = IERC20(vault.stableToken()).balanceOf(alice);
        (uint256 s0, uint256 j0,,,) = lens.ledger();

        vm.prank(alice);
        uint64 e = flows.requestWithdraw(Tranche.Stable, aliceShares);
        _moveMarketTo(TickMath.getSqrtPriceAtTick(-834)); // about -8%
        uint160 priceAfter = _spot();
        _closePeriod();

        (uint256 s1, uint256 j1,,,) = lens.ledger();
        assertLt(j1, j0, "ActiveLP absorbed the market loss");
        assertEq(IERC20(vault.stableToken()).totalSupply(), 0, "the escrowed shares were burned");
        assertEq(s1, 0, "alice was the only StableLP and she left");
        _assertExact();

        uint256 b0 = token0.balanceOf(alice);
        uint256 b1 = token1.balanceOf(alice);
        _claim(alice, e, Tranche.Stable);
        uint256 paid = PriceMath.valueInQuote(token0.balanceOf(alice) - b0, token1.balanceOf(alice) - b1, priceAfter);
        assertApproxEqAbs(paid, s0, 1e13, "StableLP value intact: paid in kind at the post-waterfall price");
        _assertLedgerReconciles();
    }

    // ─── refund: StableLP deposits above the junior cap are partly refused ───────────────────────

    function test_stableDepositAboveTheJuniorCap_isPartlyFilled_andTheRestRefunded() public {
        // J is about 2000; minJuniorBps = 20% caps S at about 8000, so 10000 is about 80% filled.
        uint64 e = _deposit(alice, Tranche.Stable, 0, 10_000e18);
        _closePeriod();
        uint256 before1 = token1.balanceOf(alice);
        _claim(alice, e, Tranche.Stable);
        uint256 refund = token1.balanceOf(alice) - before1;
        assertApproxEqAbs(refund, 2000e18, 5e18, "the unfilled fifth comes back in kind");
        (uint256 s, uint256 j,,,) = lens.ledger();
        assertLe(s * 10_000 / (s + j) , 8000, "S / (S + J) respects the cap");
        assertApproxEqAbs(s, 8000e18, 5e18);
        _assertExact();
    }

    // ─── bob can leave too, and a cancelled withdrawal returns the shares ───────────────────────

    function test_cancelWithdraw_returnsTheShares() public {
        _liveDeposits();
        uint256 shares = IERC20(vault.activeToken()).balanceOf(bob);
        vm.prank(bob);
        uint64 e = flows.requestWithdraw(Tranche.Active, shares);
        assertEq(IERC20(vault.activeToken()).balanceOf(bob), 0);
        vm.prank(bob);
        flows.cancelWithdraw(e, Tranche.Active);
        assertEq(IERC20(vault.activeToken()).balanceOf(bob), shares);
    }

    function test_activeWithdrawal_isPaidAtTheJuniorPrice() public {
        _liveDeposits();
        uint256 shares = IERC20(vault.activeToken()).balanceOf(bob);
        (, uint256 j0,,,) = lens.ledger();
        uint256 supply = IERC20(vault.activeToken()).totalSupply();
        vm.prank(bob);
        uint64 e = flows.requestWithdraw(Tranche.Active, shares);
        _chop(1, 5e18);
        _closePeriod();
        uint256 b0 = token0.balanceOf(bob);
        uint256 b1 = token1.balanceOf(bob);
        _claim(bob, e, Tranche.Active);
        uint256 paid = _valueAt(token0.balanceOf(bob) - b0, token1.balanceOf(bob) - b1);
        uint256 expected = j0 * shares / supply;
        assertApproxEqRel(paid, expected, 1e15, "bob gets his pro-rata share of J");
        _assertExact();
    }
}
