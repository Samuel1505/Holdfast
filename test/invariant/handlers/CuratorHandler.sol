// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {HoldfastCurator} from "src/HoldfastCurator.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {BondInfo, LedgerBuckets, PeriodRecord} from "src/types/HoldfastTypes.sol";
import {MockERC20Decimals} from "../../utils/MockERC20Decimals.sol";

/// @notice M4 handler (TESTING.md §2 `CuratorHandler`, adversarial): random bond posts, withdrawal requests and executions,
///         retirement, replacement and fee claims by the curator, the owner and strangers, plus settlements it watches. It
///         keeps ghost counters so the invariant suite can assert I-05 and I-06 (SECURITY.md §4) without trusting the
///         vault's own bookkeeping: every settlement is checked against the record it returned.
contract CuratorHandler is CommonBase, StdUtils {
    HoldfastVault internal immutable vault;
    HoldfastCurator internal immutable book;
    HoldfastLens internal immutable lens;
    IPoolManager internal immutable pm;
    MockPriceOracle internal immutable oracle;
    MockERC20Decimals internal immutable token1;
    address internal immutable owner;
    address internal curator;
    address[] internal candidates;

    /// @notice Settlements the handler attempted and that completed.
    uint256 public settleSuccesses;
    /// @notice I-06: a settlement lowered the bond by something other than the skill-loss cover it reported.
    uint256 public bondMovedWithoutCover;
    /// @notice I-06: an execution paid more than was requested, paid before the delay, or changed the bond by another amount.
    uint256 public badExecutions;
    /// @notice I-05: a settlement accrued a fee without a positive grade and a liable curator.
    uint256 public feeWithoutPositiveGrade;
    /// @notice I-05: vested curator balance grew in a settlement that had no escrow to vest.
    uint256 public payableWithoutEscrow;
    /// @notice I-05: the escrow after a settlement is not exactly the fee that settlement accrued.
    uint256 public escrowNotTheFee;

    constructor(
        HoldfastVault vault_,
        HoldfastLens lens_,
        IPoolManager pm_,
        MockPriceOracle oracle_,
        MockERC20Decimals token1_,
        address owner_,
        address curator_
    ) {
        vault = vault_;
        book = HoldfastCurator(address(vault_.curatorBook()));
        lens = lens_;
        pm = pm_;
        oracle = oracle_;
        token1 = token1_;
        owner = owner_;
        curator = curator_;
        candidates.push(curator_);
        candidates.push(address(0xC0FFEE01));
        candidates.push(address(0xC0FFEE02));
        token1_.mint(address(this), type(uint128).max);
        token1_.approve(address(vault_), type(uint256).max);
    }

    function postBond(
        uint256 amount
    ) external {
        amount = bound(amount, 1, 1e21);
        book.postBond(amount);
    }

    function requestWithdrawal(
        uint256 amount
    ) external {
        amount = bound(amount, 1, 6e19);
        vm.prank(book.curator());
        try book.requestBondWithdrawal(amount) {} catch {}
    }

    function executeWithdrawal() external {
        BondInfo memory b = lens.bondInfo();
        if (b.pendingWithdrawal1 == 0) return;
        address who = book.curator();
        uint256 bondBefore = lens.buckets().bond1;
        uint256 balBefore = token1.balanceOf(who);
        uint64 ready = b.withdrawalReadyPeriodIndex;
        uint64 now_ = vault.periodIndex();
        vm.prank(who);
        try book.executeBondWithdrawal() {
            uint256 paid = token1.balanceOf(who) - balBefore;
            if (now_ < ready || paid > b.pendingWithdrawal1 || lens.buckets().bond1 != bondBefore - paid) {
                ++badExecutions;
            }
        } catch {}
    }

    function retire() external {
        vm.prank(book.curator());
        try book.retire() {} catch {}
    }

    function replace(
        uint8 which
    ) external {
        vm.prank(owner);
        try book.replaceCurator(candidates[which % candidates.length]) {} catch {}
    }

    function claimFees() external {
        try book.claimCuratorFees() {} catch {}
    }

    /// @dev A settlement with every effect checked against the record it returned.
    function settle() external {
        (,, uint256 eBefore,,) = lens.ledger();
        LedgerBuckets memory before_ = lens.buckets();
        vm.warp(vault.periodEnd());
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(pm, vault.poolId());
        vm.prank(owner);
        oracle.setPrice(sqrtPriceX96);
        try vault.settlePeriod() {
            PeriodRecord memory r = lens.periodRecord(vault.periodIndex() - 1);
            ++settleSuccesses;
            LedgerBuckets memory after_ = lens.buckets();
            if (after_.bond1 != before_.bond1 - r.coverBondQuote) ++bondMovedWithoutCover;
            if (r.feeQuote > 0 && !(r.gradeQuote > 0 && r.curatorLiable)) ++feeWithoutPositiveGrade;
            if (
                eBefore == 0
                    && (after_.curatorPayable.amount0 > before_.curatorPayable.amount0
                        || after_.curatorPayable.amount1 > before_.curatorPayable.amount1)
            ) ++payableWithoutEscrow;
            (,, uint256 eAfter,,) = lens.ledger();
            if (eAfter != r.feeQuote) ++escrowNotTheFee;
        } catch {}
    }
}
