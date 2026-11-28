// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {IHoldfastCurator} from "src/interfaces/IHoldfastCurator.sol";
import {IHoldfastHook} from "src/interfaces/IHoldfastHook.sol";
import {IHoldfastLens} from "src/interfaces/IHoldfastLens.sol";
import {IHoldfastVault} from "src/interfaces/IHoldfastVault.sol";
import {IPriceOracle} from "src/interfaces/IPriceOracle.sol";
import {ITrancheToken} from "src/interfaces/ITrancheToken.sol";
import {ParamId, PeriodState, Tranche} from "src/types/HoldfastTypes.sol";

/// @title InterfaceSurfaceTest
/// @notice Pins the ABI that SPEC.md §3–§10 and PARAMETERS.md define, so a drive-by rename of a function,
///         event, error, or enum member fails here before it can drift from the spec (CLAUDE.md rule 1).
/// @dev M0 has no implementation; these tests compile against the interfaces only. They are the ABI
///      contract that M2+ implementations must keep satisfying.
contract InterfaceSurfaceTest is Test {
    // ─── Enums (ordinals are part of the ABI: they are encoded as uint8) ─────────────────────────

    function test_tranche_ordinals_matchSpec() public pure {
        assertEq(uint8(Tranche.Stable), 0);
        assertEq(uint8(Tranche.Active), 1);
    }

    function test_periodState_ordinals_matchArchitecture() public pure {
        assertEq(uint8(PeriodState.Uninitialized), 0);
        assertEq(uint8(PeriodState.Open), 1);
        assertEq(uint8(PeriodState.Closing), 2);
    }

    function test_paramId_orderMatchesParametersDoc() public pure {
        assertEq(uint8(ParamId.PeriodLength), 0);
        assertEq(uint8(ParamId.PerformanceFeeBps), 1);
        assertEq(uint8(ParamId.SeniorTargetBps), 2);
        assertEq(uint8(ParamId.MinJuniorBps), 3);
        assertEq(uint8(ParamId.BenchmarkBps), 4);
        assertEq(uint8(ParamId.MinBondBps), 5);
        assertEq(uint8(ParamId.BondUnlockPeriods), 6);
        assertEq(uint8(ParamId.BondCoverCapBps), 7);
        assertEq(uint8(ParamId.MaxOracleAge), 8);
        assertEq(uint8(ParamId.MaxOracleOutage), 9);
        assertEq(uint8(ParamId.MaxOracleDeviationBps), 10);
        assertEq(uint8(ParamId.MaxSwapBps), 11);
        assertEq(uint8(ParamId.MaxSwapSlippageBps), 12);
        assertEq(uint8(ParamId.RebalanceCooldown), 13);
        assertEq(uint8(ParamId.MinRangeWidthTicks), 14);
        assertEq(uint8(ParamId.MaxRangeWidthTicks), 15);
        assertEq(uint8(ParamId.MaxTvlQuote), 16);
        assertEq(uint8(ParamId.ParamDelay), 17);
    }

    // ─── Function selectors named by SPEC.md ─────────────────────────────────────────────────────

    function test_vault_flowSelectors_matchSpec() public pure {
        assertEq(IHoldfastVault.requestDeposit.selector, bytes4(keccak256("requestDeposit(uint8,uint256,uint256)")));
        assertEq(IHoldfastVault.cancelDeposit.selector, bytes4(keccak256("cancelDeposit(uint64,uint8)")));
        assertEq(IHoldfastVault.requestWithdraw.selector, bytes4(keccak256("requestWithdraw(uint8,uint256)")));
        assertEq(IHoldfastVault.cancelWithdraw.selector, bytes4(keccak256("cancelWithdraw(uint64,uint8)")));
        assertEq(IHoldfastVault.claim.selector, bytes4(keccak256("claim(uint64,uint8)")));
    }

    function test_vault_curatorSelectors_matchSpec() public pure {
        assertEq(
            IHoldfastVault.rebalance.selector,
            bytes4(keccak256("rebalance((int24,int24,bool,uint256,uint256,uint256))"))
        );
        assertEq(IHoldfastVault.keeperRebalance.selector, bytes4(keccak256("keeperRebalance()")));
        assertEq(IHoldfastVault.setPolicy.selector, bytes4(keccak256("setPolicy((uint24,uint24,uint24,uint32,bool))")));
        assertEq(IHoldfastCurator.postBond.selector, bytes4(keccak256("postBond(uint256)")));
        assertEq(IHoldfastCurator.requestBondWithdrawal.selector, bytes4(keccak256("requestBondWithdrawal(uint256)")));
        assertEq(IHoldfastCurator.executeBondWithdrawal.selector, bytes4(keccak256("executeBondWithdrawal()")));
        assertEq(IHoldfastCurator.retire.selector, bytes4(keccak256("retire()")));
        assertEq(IHoldfastCurator.claimCuratorFees.selector, bytes4(keccak256("claimCuratorFees()")));
    }

    function test_vault_settlementAndHookFacingSelectors_matchSpec() public pure {
        assertEq(IHoldfastVault.settlePeriod.selector, bytes4(keccak256("settlePeriod()")));
        assertEq(IHoldfastVault.onBoundary.selector, bytes4(keccak256("onBoundary()")));
    }

    function test_vault_ownerSelectors_matchParameters() public pure {
        assertEq(IHoldfastVault.initialize.selector, bytes4(keccak256("initialize(uint160)")));
        assertEq(IHoldfastVault.seed.selector, bytes4(keccak256("seed(uint256,uint256)")));
        assertEq(IHoldfastVault.queueParam.selector, bytes4(keccak256("queueParam(uint8,uint256)")));
        assertEq(IHoldfastVault.queueOracle.selector, bytes4(keccak256("queueOracle(address)")));
        assertEq(IHoldfastVault.applyOracle.selector, bytes4(keccak256("applyOracle()")));
        assertEq(IHoldfastVault.applyReferencePool.selector, bytes4(keccak256("applyReferencePool()")));
        assertEq(IHoldfastVault.setGuardian.selector, bytes4(keccak256("setGuardian(address)")));
        assertEq(IHoldfastVault.sweepUnaccounted.selector, bytes4(keccak256("sweepUnaccounted(address)")));
        assertEq(IHoldfastCurator.replaceCurator.selector, bytes4(keccak256("replaceCurator(address)")));
        assertEq(IHoldfastVault.pause.selector, bytes4(keccak256("pause()")));
        assertEq(IHoldfastVault.unpause.selector, bytes4(keccak256("unpause()")));
    }

    function test_hook_selectors_matchSpec() public pure {
        assertEq(IHoldfastHook.bindVault.selector, bytes4(keccak256("bindVault(address)")));
        assertEq(IHoldfastHook.setActiveRange.selector, bytes4(keccak256("setActiveRange(int24,int24)")));
        assertEq(IHoldfastHook.setPeriod.selector, bytes4(keccak256("setPeriod(uint64,uint64)")));
        assertEq(IHoldfastHook.BOUNDARY_GAS_LIMIT.selector, bytes4(keccak256("BOUNDARY_GAS_LIMIT()")));
        assertEq(IHoldfastHook.BOUNDARY_GAS_RESERVE.selector, bytes4(keccak256("BOUNDARY_GAS_RESERVE()")));
    }

    function test_oracleAndToken_selectors_matchSpec() public pure {
        assertEq(IPriceOracle.latestSqrtPrice.selector, bytes4(keccak256("latestSqrtPrice()")));
        assertEq(ITrancheToken.mint.selector, bytes4(keccak256("mint(address,uint256)")));
        assertEq(ITrancheToken.burn.selector, bytes4(keccak256("burn(uint256)")));
    }

    // ─── Events: every name SPEC.md §10 requires, with its canonical signature ───────────────────

    function test_vault_specEvents_signatures() public pure {
        assertEq(
            IHoldfastVault.DepositRequested.selector,
            keccak256("DepositRequested(uint64,uint8,address,uint256,uint256)")
        );
        assertEq(
            IHoldfastVault.DepositCancelled.selector,
            keccak256("DepositCancelled(uint64,uint8,address,uint256,uint256)")
        );
        assertEq(
            IHoldfastVault.WithdrawRequested.selector, keccak256("WithdrawRequested(uint64,uint8,address,uint256)")
        );
        assertEq(
            IHoldfastVault.WithdrawCancelled.selector, keccak256("WithdrawCancelled(uint64,uint8,address,uint256)")
        );
        assertEq(
            IHoldfastVault.Claimed.selector,
            keccak256("Claimed(uint64,uint8,address,uint256,uint256,uint256,uint256,uint256)")
        );
        assertEq(IHoldfastVault.PeriodFrozen.selector, keccak256("PeriodFrozen(uint64,uint64,uint160)"));
        assertEq(
            IHoldfastVault.PeriodSettled.selector,
            keccak256(
                "PeriodSettled(uint64,uint160,uint256,uint256,uint256,uint256,int256,uint256,uint256,uint256,uint256,uint256,uint256)"
            )
        );
        assertEq(IHoldfastVault.DegradedSettlement.selector, keccak256("DegradedSettlement(uint64)"));
        assertEq(
            IHoldfastVault.Rebalanced.selector,
            keccak256("Rebalanced(uint64,int24,int24,int24,int24,uint256,uint256,uint128)")
        );
        assertEq(IHoldfastVault.KeeperRebalanced.selector, keccak256("KeeperRebalanced(uint64,address,uint256)"));
        assertEq(IHoldfastVault.PoolInitialized.selector, keccak256("PoolInitialized(bytes32,uint160)"));
    }

    function test_vault_specEvents_bondEscrowCurator() public pure {
        assertEq(IHoldfastVault.PolicyQueued.selector, keccak256("PolicyQueued((uint24,uint24,uint24,uint32,bool))"));
        assertEq(
            IHoldfastVault.PolicyApplied.selector, keccak256("PolicyApplied(uint64,(uint24,uint24,uint24,uint32,bool))")
        );
        assertEq(IHoldfastVault.BondPosted.selector, keccak256("BondPosted(address,uint256,uint256)"));
        assertEq(IHoldfastVault.BondWithdrawalRequested.selector, keccak256("BondWithdrawalRequested(uint256,uint64)"));
        assertEq(IHoldfastVault.BondWithdrawn.selector, keccak256("BondWithdrawn(address,uint256)"));
        assertEq(IHoldfastVault.BondSlashed.selector, keccak256("BondSlashed(uint64,uint256)"));
        assertEq(IHoldfastVault.CuratorFeeAccrued.selector, keccak256("CuratorFeeAccrued(uint64,uint256)"));
        assertEq(IHoldfastVault.CuratorFeeClawedBack.selector, keccak256("CuratorFeeClawedBack(uint64,uint256)"));
        assertEq(
            IHoldfastVault.CuratorFeeVested.selector, keccak256("CuratorFeeVested(uint64,uint256,uint256,uint256)")
        );
        assertEq(IHoldfastVault.CuratorFeesClaimed.selector, keccak256("CuratorFeesClaimed(address,uint256,uint256)"));
        assertEq(IHoldfastVault.CuratorStatusChanged.selector, keccak256("CuratorStatusChanged(address,bool)"));
        assertEq(IHoldfastVault.CuratorReplaced.selector, keccak256("CuratorReplaced(address,address)"));
    }

    function test_vault_specEvents_ownerGuardian() public pure {
        assertEq(IHoldfastVault.ParamChangeQueued.selector, keccak256("ParamChangeQueued(uint8,uint256,uint64)"));
        assertEq(IHoldfastVault.ParamChangeApplied.selector, keccak256("ParamChangeApplied(uint8,uint256,uint256)"));
        assertEq(IHoldfastVault.Paused.selector, keccak256("Paused(address)"));
        assertEq(IHoldfastVault.Unpaused.selector, keccak256("Unpaused(address)"));
    }

    function test_hook_specEvents_signatures() public pure {
        assertEq(IHoldfastHook.VaultBound.selector, keccak256("VaultBound(address)"));
        assertEq(IHoldfastHook.BoundaryCallbackFailed.selector, keccak256("BoundaryCallbackFailed(uint64,bytes)"));
    }

    // ─── Errors the spec names verbatim ──────────────────────────────────────────────────────────

    function test_hook_specErrors_selectors() public pure {
        assertEq(IHoldfastHook.OnlyVaultLiquidity.selector, bytes4(keccak256("OnlyVaultLiquidity()")));
        assertEq(IHoldfastHook.DonationsDisabled.selector, bytes4(keccak256("DonationsDisabled()")));
        assertEq(IHoldfastHook.InsufficientGasForBoundary.selector, bytes4(keccak256("InsufficientGasForBoundary()")));
    }

    function test_vault_specErrors_selectors() public pure {
        assertEq(IHoldfastVault.OracleUnavailable.selector, bytes4(keccak256("OracleUnavailable()")));
        assertEq(IHoldfastVault.RebalanceCooldownActive.selector, bytes4(keccak256("RebalanceCooldownActive(uint256)")));
        assertEq(IHoldfastVault.OracleDeviationTooHigh.selector, bytes4(keccak256("OracleDeviationTooHigh(uint256)")));
        assertEq(IHoldfastVault.SpotDeviationTooHigh.selector, bytes4(keccak256("SpotDeviationTooHigh(uint256)")));
        assertEq(IHoldfastVault.NotPoolManager.selector, bytes4(keccak256("NotPoolManager()")));
        assertEq(IHoldfastVault.UnknownAction.selector, bytes4(keccak256("UnknownAction()")));
    }

    // ─── Added in M2 ─────────────────────────────────────────────────────────────────────────────

    function test_vault_m2Additions_matchSpec() public pure {
        assertEq(IHoldfastLens.accountedBalance.selector, bytes4(keccak256("accountedBalance(address)")));
        assertEq(IHoldfastVault.TokensNotSorted.selector, bytes4(keccak256("TokensNotSorted(address,address)")));
        assertEq(IHoldfastVault.InvalidFee.selector, bytes4(keccak256("InvalidFee(uint24)")));
        assertEq(IHoldfastVault.InvalidTickSpacing.selector, bytes4(keccak256("InvalidTickSpacing(int24)")));
        assertEq(
            IHoldfastVault.InvalidBenchmarkHalfWidth.selector,
            bytes4(keccak256("InvalidBenchmarkHalfWidth(uint24,int24)"))
        );
    }

    // ─── Added in M3 ─────────────────────────────────────────────────────────────────────────────

    function test_vault_m3Additions_matchSpec() public pure {
        assertEq(IHoldfastLens.periodRecord.selector, bytes4(keccak256("periodRecord(uint64)")));
        assertEq(IHoldfastLens.frozenQuantities.selector, bytes4(keccak256("frozenQuantities()")));
    }
}

