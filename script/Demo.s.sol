// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {PeriodRecord, Tranche} from "src/types/HoldfastTypes.sol";
import {DeployBase, DeployConfig, Deployed} from "./DeployBase.sol";

/// @notice The three DEMO.md scenarios, end to end and in process, with time warps (`make anvil-demo`). It deploys the whole
///         protocol exactly as `Deploy.s.sol` does (shared `DeployBase`), then runs: A, the curator beats the benchmark; B, the
///         curator chases the price and loses; C, a market drop, with a StableLP withdrawal in the same epoch. After every
///         settlement it prints the period record and asserts the exactness identity `S + J + E == A`.
/// @dev Roles are pranked (`vm.prank`) because nothing is broadcast. The live (Sepolia) run uses the same steps one transaction at
///      a time, separated by real periods (DEMO.md §5). Testnet mocks only.
contract Demo is DeployBase {
    using StateLibrary for *;
    using PoolIdLibrary for PoolKey;

    address internal owner;
    address internal curator = vm.addr(uint256(keccak256("holdfast.curator")));
    address internal alice = vm.addr(uint256(keccak256("holdfast.alice")));
    address internal bob = vm.addr(uint256(keccak256("holdfast.bob")));
    address internal trader = vm.addr(uint256(keccak256("holdfast.trader")));

    Deployed internal d;
    uint256 internal t; // the script's clock; `vm.warp` is applied from it (the optimiser may cache `block.timestamp`)

    function run() external {
        owner = vm.addr(uint256(keccak256("holdfast.owner")));
        vm.startPrank(owner);
        t = 1_700_000_000;
        vm.warp(t);
        DeployConfig memory cfg = DeployConfig({
            poolManager: address(0),
            hookDeployer: owner,
            owner: owner,
            curator: curator,
            guardian: owner,
            params: defaultParams(3600),
            policy: defaultPolicy(),
            seedAmount0: 1000e18,
            seedAmount1: 1000e18,
            bond1: 100e18,
            referenceLiquidity: 1e24
        });
        d = deployAll(cfg);
        vm.stopPrank();
        _fund(alice);
        _fund(bob);
        _fund(trader);
        console2.log("== Holdfast demo (in-process, mock pair, 1:1) ==");
        console2.log("vault", address(d.vault));

        // Shared setup: alice StableLP 200, bob ActiveLP 400, one settlement so deposits are live.
        vm.prank(alice);
        uint64 epoch = d.flows.requestDeposit(Tranche.Stable, 100e18, 100e18);
        vm.prank(bob);
        d.flows.requestDeposit(Tranche.Active, 200e18, 200e18);
        _chop(1, 5e18);
        _close("setup");
        vm.prank(alice);
        d.flows.claim(epoch, Tranche.Stable);
        vm.prank(bob);
        d.flows.claim(epoch, Tranche.Active);

        _scenarioA();
        _scenarioB();
        _scenarioC();
        console2.log("== all three scenarios passed their assertions ==");
    }

    // ─── scenarios ───────────────────────────────────────────────────────────────────────────────

    /// @dev A: the curator tightens to +-0.6% (the benchmark is +-1.2%) and the market chops inside it.
    function _scenarioA() internal {
        vm.prank(curator);
        d.vault.rebalance(-60, 60);
        _chop(4, 3e18);
        PeriodRecord memory r = _close("A: curator beats the benchmark");
        require(r.gradeQuote > 0 && r.feeQuote > 0, "A: grade and fee must be positive");
    }

    /// @dev B: the market is pushed across the vault's edges and the curator chases it, re-centring after every exit.
    function _scenarioB() internal {
        (,, uint256 escrow,,) = d.lens.ledger();
        uint256 bondBefore = d.lens.bondInfo().bond1;
        for (uint256 i; i < 3; ++i) {
            int24 tick = i % 2 == 0 ? int24(95) : int24(-95);
            _moveTo(tick);
            t += 900;
            vm.warp(t);
            _setOracle(_spot());
            int24 centre = (tick / 60) * 60;
            vm.prank(curator);
            d.vault.rebalance(centre - 60, centre + 60);
            _chop(2, 3e18);
        }
        PeriodRecord memory r = _close("B: curator chases the price and loses");
        require(r.gradeQuote < 0, "B: grade must be negative");
        require(r.coverEscrowQuote > 0, "B: the escrow earned in A is clawed back");
        require(r.coverEscrowQuote + r.coverBondQuote == uint256(-r.gradeQuote), "B: the shortfall is repaid");
        require(r.coverEscrowQuote <= escrow, "B: no more than the escrow");
        require(d.lens.bondInfo().bond1 == bondBefore - r.coverBondQuote, "B: the bond pays the rest");
    }

    /// @dev C: -8% in steps. alice asks to withdraw in the same epoch and is paid in kind at the post-waterfall price.
    function _scenarioC() internal {
        // The curator keeps a sensible range: re-centred on the price before the drop, wide.
        vm.prank(curator);
        d.vault.rebalance(-300, 300);
        uint256 aliceShares = IERC20(d.vault.stableToken()).balanceOf(alice);
        (uint256 s0, uint256 j0,,,) = d.lens.ledger();
        vm.prank(alice);
        uint64 e = d.flows.requestWithdraw(Tranche.Stable, aliceShares);
        for (int24 tick = -200; tick >= -834; tick -= 211) {
            _moveTo(tick);
            t += 300;
            vm.warp(t);
        }
        _moveTo(-834);
        uint160 price = _spot();
        _close("C: market drop (-8%)");
        (uint256 s1, uint256 j1,,,) = d.lens.ledger();
        require(j1 < j0, "C: ActiveLP absorbs the loss");
        require(s1 < 1e6, "C: alice was the only StableLP and she left (dust only)");

        uint256 b0 = d.token0.balanceOf(alice);
        uint256 b1 = d.token1.balanceOf(alice);
        vm.prank(alice);
        d.flows.claim(e, Tranche.Stable);
        uint256 paid = PriceMath.valueInQuote(d.token0.balanceOf(alice) - b0, d.token1.balanceOf(alice) - b1, price);
        console2.log("StableLP claim before (quote)", s0);
        console2.log("StableLP paid in kind, valued at the new price (quote)", paid);
        require(paid + 1e13 >= s0 && paid <= s0 + 1e15, "C: StableLP value intact");
    }

    // ─── mechanics ───────────────────────────────────────────────────────────────────────────────

    function _fund(
        address who
    ) internal {
        d.token0.mint(who, 100_000e18);
        d.token1.mint(who, 100_000e18);
        vm.startPrank(who);
        d.token0.approve(address(d.vault), type(uint256).max);
        d.token1.approve(address(d.vault), type(uint256).max);
        d.token0.approve(address(d.swapRouter), type(uint256).max);
        d.token1.approve(address(d.swapRouter), type(uint256).max);
        IERC20(d.vault.stableToken()).approve(address(d.flows), type(uint256).max);
        IERC20(d.vault.activeToken()).approve(address(d.flows), type(uint256).max);
        vm.stopPrank();
    }

    function _curatorPostsBond(
        Deployed memory deployed,
        DeployConfig memory cfg
    ) internal override {
        vm.stopPrank();
        vm.startPrank(cfg.curator);
        deployed.token1.approve(address(deployed.vault), type(uint256).max);
        deployed.vault.curatorBook().postBond(cfg.bond1);
        vm.stopPrank();
        vm.startPrank(cfg.owner);
    }

    function _setOracle(
        uint160 price
    ) internal {
        vm.prank(owner);
        d.oracle.setPrice(price);
    }

    function _spot() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = StateLibrary.getSlot0(d.manager, d.curatedKey.toId());
    }

    function _swap(
        PoolKey memory key,
        bool zeroForOne,
        uint256 amount,
        uint160 limit
    ) internal {
        vm.prank(trader);
        d.swapRouter
            .swap(
                key,
                SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amount), sqrtPriceLimitX96: limit}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ""
            );
    }

    /// @dev Round trips that earn fees without moving the price much.
    function _chop(
        uint256 rounds,
        uint256 amount
    ) internal {
        for (uint256 i; i < rounds; ++i) {
            _swap(d.curatedKey, true, amount, TickMath.MIN_SQRT_PRICE + 1);
            _swap(d.curatedKey, false, amount, TickMath.MAX_SQRT_PRICE - 1);
        }
    }

    /// @dev Pushes the curated pool to `tick`, then the oracle and the reference pool follow.
    function _moveTo(
        int24 tick
    ) internal {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        uint160 current = _spot();
        if (current != target) _swap(d.curatedKey, target < current, 1e30, target);
        _setOracle(target);
        (uint160 refCurrent,,,) = StateLibrary.getSlot0(d.manager, d.referenceKey.toId());
        if (refCurrent != target) _swap(d.referenceKey, target < refCurrent, 1e30, target);
    }

    /// @dev Syncs the oracle, moves to the period end, settles, prints the record and asserts `S + J + E == A`.
    function _close(
        string memory label
    ) internal returns (PeriodRecord memory r) {
        _setOracle(_spot());
        t = d.vault.periodEnd();
        vm.warp(t);
        d.vault.settlePeriod();
        r = d.lens.periodRecord(d.vault.periodIndex() - 1);
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = d.lens.ledger();
        require(s + j + e == v0 + b0, "S + J + E == A");
        console2.log(label);
        console2.log("  period", r.periodIndex);
        console2.log("  P (sqrtPriceX96)", r.sqrtPriceX96);
        console2.log("  V0, V1", r.v0Quote, r.v1Quote);
        console2.log("  B0, B1", r.b0Quote, r.b1Quote);
        console2.log("  grade", r.gradeQuote);
        console2.log("  fee", r.feeQuote);
        console2.log("  coverEscrow, coverBond", r.coverEscrowQuote, r.coverBondQuote);
        console2.log("  S, J, E", s, j, e);
        console2.log("  bond", d.lens.bondInfo().bond1);
    }
}
