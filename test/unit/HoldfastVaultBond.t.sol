// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {BondInfo, CuratorInfo, ReferencePool, VaultConfig} from "src/types/HoldfastTypes.sol";
import {HoldfastFixture} from "../utils/HoldfastFixture.sol";

/// @notice Bond, curator and reference-pool surface of `HoldfastVault` (SPEC.md §7.5-§7.7, PARAMETERS.md §3, §5; ADR-033):
///         the happy path and every revert path of each function. Grading effects on the bond are in
///         `test/integration/Bond.t.sol`.
contract HoldfastVaultBondTest is HoldfastFixture {
    address internal stranger = makeAddr("stranger");
    uint256 internal constant BOND = 50e18; // minBondBps 200 of A = 2000e18 is 40e18

    function _setUpWithBond() internal {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vault.postBond(BOND);
        _seed(1000e18, 1000e18);
        token1.mint(curator, 1000e18);
    }

    function _asCurator() internal {
        vm.startPrank(curator);
    }

    // ─── postBond ────────────────────────────────────────────────────────────────────────────────

    function test_postBond_beforeSeed_isAllowed_andParksAClaim() public {
        _deployProtocol(18, 18, 0);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.BondPosted(address(this), 7e18, 7e18);
        vault.postBond(7e18);
        assertEq(lens.bondInfo().bond1, 7e18);
        assertEq(manager.balanceOf(address(vault), currency1Id()), 7e18);
        _assertLedgerReconciles();
        assertEq(token1.balanceOf(address(vault)), 0, "the vault holds no ERC-20");
    }

    function test_postBond_anyoneMayPost_andTopsUp() public {
        _setUpWithBond();
        token1.mint(stranger, 3e18);
        vm.startPrank(stranger);
        token1.approve(address(vault), 3e18);
        vault.postBond(3e18);
        vm.stopPrank();
        assertEq(lens.bondInfo().bond1, BOND + 3e18);
        _assertLedgerReconciles();
    }

    function test_postBond_zero_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
        vault.postBond(0);
    }

    function test_postBond_withoutApproval_reverts() public {
        _deployProtocol(18, 18, 0);
        vm.prank(stranger);
        vm.expectRevert();
        vault.postBond(1e18);
    }

    // ─── curatorActive at seed ───────────────────────────────────────────────────────────────────

    function test_seed_withSufficientBond_curatorIsActiveAndLiable() public {
        _setUpWithBond();
        CuratorInfo memory c = lens.curatorInfo();
        assertEq(c.curator, curator);
        assertTrue(c.active);
        assertTrue(c.liableThisPeriod);
        assertFalse(c.retired);
        assertApproxEqAbs(lens.bondInfo().requiredBond1, 40e18, 1e6, "ceil(2% of A), A is about 2000e18");
    }

    function test_seed_withoutBond_curatorIsInactive() public {
        _setUpSeededParity();
        CuratorInfo memory c = lens.curatorInfo();
        assertFalse(c.active);
        assertFalse(c.liableThisPeriod);
    }

    function test_seed_bondJustBelowMinimum_isInactive() public {
        _deployProtocol(18, 18, 0);
        _initializePool(0);
        vault.postBond(39e18);
        _seed(1000e18, 1000e18);
        assertFalse(lens.curatorInfo().active);
    }

    // ─── requestBondWithdrawal ───────────────────────────────────────────────────────────────────

    function test_request_onlyCurator() public {
        _setUpWithBond();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.OnlyCurator.selector, address(this)));
        vault.requestBondWithdrawal(1e18);
    }

    function test_request_zero_reverts() public {
        _setUpWithBond();
        _asCurator();
        vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
        vault.requestBondWithdrawal(0);
    }

    function test_request_moreThanBond_reverts() public {
        _setUpWithBond();
        _asCurator();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InsufficientBond.selector, BOND + 1, BOND));
        vault.requestBondWithdrawal(BOND + 1);
    }

    function test_request_leavingLessThanRequired_reverts() public {
        _setUpWithBond();
        _asCurator();
        // 50 - 11 = 39 < about 40
        vm.expectRevert(
            abi.encodeWithSelector(IHoldfastVault.BondBelowMinimum.selector, 39e18, lens.bondInfo().requiredBond1)
        );
        vault.requestBondWithdrawal(11e18);
    }

    function test_request_recordsReadyIndex_andBlocksASecond() public {
        _setUpWithBond();
        _asCurator();
        vm.expectEmit(false, false, false, true, address(vault));
        emit IHoldfastVault.BondWithdrawalRequested(5e18, 2);
        vault.requestBondWithdrawal(5e18);
        BondInfo memory b = lens.bondInfo();
        assertEq(b.pendingWithdrawal1, 5e18);
        assertEq(b.withdrawalReadyPeriodIndex, 2, "periodIndex 0 + bondUnlockPeriods 2");
        vm.expectRevert(IHoldfastVault.BondWithdrawalPending.selector);
        vault.requestBondWithdrawal(1e18);
    }

    // ─── executeBondWithdrawal ───────────────────────────────────────────────────────────────────

    function test_execute_nothingPending_reverts() public {
        _setUpWithBond();
        _asCurator();
        vm.expectRevert(IHoldfastVault.NoPendingBondWithdrawal.selector);
        vault.executeBondWithdrawal();
    }

    function test_execute_beforeTheDelay_reverts() public {
        _setUpWithBond();
        _asCurator();
        vault.requestBondWithdrawal(5e18);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.BondWithdrawalNotReady.selector, uint64(2)));
        vault.executeBondWithdrawal();
        vm.stopPrank();
        _closePeriod(); // one settlement: still not enough with bondUnlockPeriods = 2
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.BondWithdrawalNotReady.selector, uint64(2)));
        vault.executeBondWithdrawal();
    }

    function test_execute_onlyTheRequester() public {
        _setUpWithBond();
        vm.prank(curator);
        vault.requestBondWithdrawal(5e18);
        _closePeriod();
        _closePeriod();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.OnlyCurator.selector, address(this)));
        vault.executeBondWithdrawal();
    }

    function test_execute_afterTheDelay_paysTheCurator_andClearsTheRequest() public {
        _setUpWithBond();
        vm.prank(curator);
        vault.requestBondWithdrawal(5e18);
        _closePeriod();
        _closePeriod();
        uint256 before_ = token1.balanceOf(curator);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.BondWithdrawn(curator, 5e18);
        vm.prank(curator);
        vault.executeBondWithdrawal();
        assertEq(token1.balanceOf(curator) - before_, 5e18);
        assertEq(lens.bondInfo().bond1, BOND - 5e18);
        assertEq(lens.bondInfo().pendingWithdrawal1, 0);
        _assertLedgerReconciles();
        _assertNoUnsettledDeltas();
        vm.prank(curator);
        vm.expectRevert(IHoldfastVault.NoPendingBondWithdrawal.selector);
        vault.executeBondWithdrawal();
    }

    // ─── retire ──────────────────────────────────────────────────────────────────────────────────

    function test_retire_onlyCurator_andOnce() public {
        _setUpWithBond();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.OnlyCurator.selector, address(this)));
        vault.retire();
        vm.startPrank(curator);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IHoldfastVault.CuratorRetired(curator);
        vault.retire();
        vm.expectRevert(IHoldfastVault.AlreadyRetired.selector);
        vault.retire();
    }

    function test_retire_makesInactiveAtOnce_butKeepsTheRunningPeriodsLiability() public {
        _setUpWithBond();
        vm.prank(curator);
        vault.retire();
        CuratorInfo memory c = lens.curatorInfo();
        assertFalse(c.active);
        assertTrue(c.retired);
        assertTrue(c.liableThisPeriod, "ADR-010: liability is fixed at period open");
        _closePeriod();
        c = lens.curatorInfo();
        assertFalse(c.liableThisPeriod, "the next period opens with no liable curator");
    }

    function test_retired_mayRequestBelowTheMinimum() public {
        _setUpWithBond();
        vm.startPrank(curator);
        vault.retire();
        vault.requestBondWithdrawal(BOND); // all of it
        assertEq(lens.bondInfo().pendingWithdrawal1, BOND);
    }

    // ─── replaceCurator ──────────────────────────────────────────────────────────────────────────

    function test_replace_onlyOwner() public {
        _setUpWithBond();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vault.replaceCurator(stranger);
    }

    function test_replace_whileActive_reverts() public {
        _setUpWithBond();
        vm.expectRevert(IHoldfastVault.CuratorStillActive.selector);
        vault.replaceCurator(stranger);
    }

    function test_replace_zeroAddress_reverts() public {
        _setUpSeededParity();
        vm.expectRevert(IHoldfastVault.ZeroAddress.selector);
        vault.replaceCurator(address(0));
    }

    function test_replace_afterRetire_installsTheNewCurator_inactiveUntilTheNextSettlement() public {
        _setUpWithBond();
        vm.prank(curator);
        vault.retire();
        vm.expectEmit(true, true, false, false, address(vault));
        emit IHoldfastVault.CuratorReplaced(curator, stranger);
        vault.replaceCurator(stranger);
        CuratorInfo memory c = lens.curatorInfo();
        assertEq(c.curator, stranger);
        assertFalse(c.retired, "a fresh seat");
        assertFalse(c.active);
        _closePeriod();
        assertTrue(lens.curatorInfo().active, "the bond that stayed is enough for the successor");
        assertTrue(lens.curatorInfo().liableThisPeriod);
    }

    function test_replace_keepsThePendingWithdrawalOfTheOldCurator() public {
        _setUpWithBond();
        vm.startPrank(curator);
        vault.retire();
        vault.requestBondWithdrawal(10e18);
        vm.stopPrank();
        vault.replaceCurator(stranger);
        _closePeriod();
        _closePeriod();
        uint256 before_ = token1.balanceOf(curator);
        vm.prank(curator);
        vault.executeBondWithdrawal();
        assertEq(token1.balanceOf(curator) - before_, 10e18, "ADR-033: the request keeps its recipient");
        vm.prank(stranger);
        vm.expectRevert(IHoldfastVault.NoPendingBondWithdrawal.selector);
        vault.executeBondWithdrawal();
    }

    // ─── claimCuratorFees ────────────────────────────────────────────────────────────────────────

    function test_claim_withNothingVested_reverts_forAnyCaller() public {
        _setUpWithBond();
        vm.prank(stranger);
        vm.expectRevert(IHoldfastVault.ZeroAmount.selector);
        vault.claimCuratorFees();
    }

    // ─── reference pool: configured at construction (ADR-033) ────────────────────────────────────

    function _newVault(
        ReferencePool memory ref
    ) internal {
        _deployManagerAndTokens(18, 18);
        referenceConfig = ref;
        _wire(0, _defaultParams(18), _defaultPolicy(), 1);
    }

    function test_referencePool_default_isNone() public {
        _setUpSeededParity();
        assertEq(lens.referencePoolKey().tickSpacing, 0, "none unless configured");
    }

    function test_referencePool_configuredAtConstruction_isReadBack() public {
        _newVault(ReferencePool({hooks: address(0), fee: 500, tickSpacing: 10}));
        PoolKey memory got = lens.referencePoolKey();
        assertEq(Currency.unwrap(got.currency0), address(token0));
        assertEq(Currency.unwrap(got.currency1), address(token1));
        assertEq(got.fee, 500);
        assertEq(got.tickSpacing, 10);
        assertEq(address(got.hooks), address(0));
    }

    function test_referencePool_holdfastHook_isRejectedAtConstruction() public {
        _deployManagerAndTokens(18, 18);
        referenceConfig = ReferencePool({hooks: address(0), fee: 500, tickSpacing: 10});
        hook = _deployHook(address(this));
        oracle = new MockPriceOracle(address(this), 2 ** 96);
        referenceConfig.hooks = address(hook);
        VaultConfig memory c = _baseConfig();
        vm.expectRevert(IHoldfastVault.ReferencePoolIsHoldfast.selector);
        new HoldfastVault(c, _defaultParams(18), _defaultPolicy());
    }

    function test_referencePool_dynamicOrFullFee_isRejectedAtConstruction() public {
        _deployManagerAndTokens(18, 18);
        hook = _deployHook(address(this));
        oracle = new MockPriceOracle(address(this), 2 ** 96);
        referenceConfig = ReferencePool({hooks: address(0), fee: LPFeeLibrary.DYNAMIC_FEE_FLAG, tickSpacing: 10});
        VaultConfig memory c = _baseConfig();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidFee.selector, LPFeeLibrary.DYNAMIC_FEE_FLAG));
        new HoldfastVault(c, _defaultParams(18), _defaultPolicy());
        referenceConfig = ReferencePool({hooks: address(0), fee: 1_000_000, tickSpacing: 10});
        c = _baseConfig();
        vm.expectRevert(abi.encodeWithSelector(IHoldfastVault.InvalidFee.selector, uint24(1_000_000)));
        new HoldfastVault(c, _defaultParams(18), _defaultPolicy());
    }
}
