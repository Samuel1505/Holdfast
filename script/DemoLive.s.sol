// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {HoldfastFlows} from "src/HoldfastFlows.sol";
import {HoldfastLens} from "src/HoldfastLens.sol";
import {HoldfastVault} from "src/HoldfastVault.sol";
import {MockPriceOracle} from "src/oracle/MockPriceOracle.sol";
import {PriceMath} from "src/libraries/PriceMath.sol";
import {PeriodRecord, Tranche} from "src/types/HoldfastTypes.sol";
import {MockERC20Decimals} from "test/utils/MockERC20Decimals.sol";

/// @notice The three DEMO.md scenarios against the live Unichain Sepolia deployment, one phase per invocation, because each
///         settlement needs a real period boundary between phases (`script/demo-live.sh` drives them). It reads
///         `deployments/<HOLDFAST_CHAIN>.json` and signs with `PRIVATE_KEY` (owner: oracle, depositor and trader roles) and
///         `CURATOR_PRIVATE_KEY` (curator). The steps mirror `Demo.s.sol`, with the same assertions on every record.
/// @dev Environment: `PHASE` is `setup`, `act` or `settle`; `SCENARIO` is `A`, `B` or `C` for `act` and `settle`; `EPOCH` is the
///      StableLP withdrawal epoch from scenario C's `act`, for its `settle`. Testnet mocks only.
contract DemoLive is Script {
    using StateLibrary for *;
    using PoolIdLibrary for PoolKey;

    IPoolManager internal manager;
    MockERC20Decimals internal token0;
    MockERC20Decimals internal token1;
    MockPriceOracle internal oracle;
    HoldfastFlows internal flows;
    HoldfastVault internal vault;
    HoldfastLens internal lens;
    PoolSwapTest internal swapRouter;
    PoolKey internal curatedKey;
    PoolKey internal referenceKey;

    uint256 internal ownerKey;
    uint256 internal curatorKey;
    address internal owner;

    function run() external {
        string memory json = vm.readFile(string.concat("deployments/", vm.envString("HOLDFAST_CHAIN"), ".json"));
        manager = IPoolManager(vm.parseJsonAddress(json, ".poolManager"));
        token0 = MockERC20Decimals(vm.parseJsonAddress(json, ".token0"));
        token1 = MockERC20Decimals(vm.parseJsonAddress(json, ".token1"));
        oracle = MockPriceOracle(vm.parseJsonAddress(json, ".oracle"));
        flows = HoldfastFlows(vm.parseJsonAddress(json, ".flows"));
        vault = HoldfastVault(vm.parseJsonAddress(json, ".vault"));
        lens = HoldfastLens(vm.parseJsonAddress(json, ".lens"));
        swapRouter = PoolSwapTest(vm.parseJsonAddress(json, ".swapRouter"));
        curatedKey = vault.poolKey();
        referenceKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 500,
            tickSpacing: 10,
            hooks: IHooks(address(0))
        });
        ownerKey = vm.envUint("PRIVATE_KEY");
        curatorKey = vm.envUint("CURATOR_PRIVATE_KEY");
        owner = vm.addr(ownerKey);

        bytes32 phase = keccak256(bytes(vm.envString("PHASE")));
        if (phase == keccak256("setup")) _setup();
        else if (phase == keccak256("act")) _act(vm.envString("SCENARIO"));
        else if (phase == keccak256("settle")) _settle(vm.envString("SCENARIO"));
        else revert("PHASE must be setup, act or settle");
    }

    // ─── phases ──────────────────────────────────────────────────────────────────────────────────

    /// @dev Funds and approves the owner, queues alice's StableLP (200) and bob's ActiveLP (400) deposits, settles the period
    ///      that is already over, and claims the shares, so deposits are live for scenario A.
    function _setup() internal {
        vm.startBroadcast(ownerKey);
        token0.mint(owner, 2e24);
        token1.mint(owner, 2e24);
        token0.approve(address(vault), type(uint256).max);
        token1.approve(address(vault), type(uint256).max);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        IERC20(vault.stableToken()).approve(address(flows), type(uint256).max);
        IERC20(vault.activeToken()).approve(address(flows), type(uint256).max);
        uint64 stableEpoch = flows.requestDeposit(Tranche.Stable, 100e18, 100e18);
        uint64 activeEpoch = flows.requestDeposit(Tranche.Active, 200e18, 200e18);
        vm.stopBroadcast();
        require(stableEpoch == activeEpoch, "both deposits land in one epoch");

        _closeAndLog("setup");
        vm.startBroadcast(ownerKey);
        flows.claim(stableEpoch, Tranche.Stable);
        flows.claim(activeEpoch, Tranche.Active);
        vm.stopBroadcast();
        console2.log("setup done; period now", vault.periodIndex());
    }

    function _act(
        string memory scenario
    ) internal {
        bytes32 s = keccak256(bytes(scenario));
        if (s == keccak256("A")) {
            _curatorRebalance(-60, 60);
            _chop(4, 3e18);
        } else if (s == keccak256("B")) {
            for (uint256 i; i < 3; ++i) {
                int24 tick = i % 2 == 0 ? int24(95) : int24(-95);
                _moveTo(tick);
                int24 centre = (tick / 60) * 60;
                _curatorRebalance(centre - 60, centre + 60);
                _chop(2, 3e18);
            }
        } else if (s == keccak256("C")) {
            _curatorRebalance(-300, 300);
            uint256 shares = IERC20(vault.stableToken()).balanceOf(owner);
            vm.broadcast(ownerKey);
            uint64 e = flows.requestWithdraw(Tranche.Stable, shares);
            for (int24 tick = -200; tick >= -834; tick -= 211) {
                _moveTo(tick);
            }
            _moveTo(-834);
            console2.log("EPOCH=", uint256(e));
        } else {
            revert("SCENARIO must be A, B or C");
        }
        console2.log("act done; period closes at", vault.periodEnd());
    }

    /// @dev Run once `block.timestamp >= periodEnd`: syncs the oracle, settles, asserts the scenario's outcome.
    function _settle(
        string memory scenario
    ) internal {
        bytes32 s = keccak256(bytes(scenario));
        (uint256 s0, uint256 j0, uint256 escrow,,) = lens.ledger();
        uint256 bondBefore = lens.bondInfo().bond1;
        uint160 price = _spot();
        PeriodRecord memory r = _closeAndLog(scenario);

        if (s == keccak256("A")) {
            require(r.gradeQuote > 0 && r.feeQuote > 0, "A: grade and fee must be positive");
        } else if (s == keccak256("B")) {
            require(r.gradeQuote < 0, "B: grade must be negative");
            require(r.coverEscrowQuote > 0, "B: the escrow earned in A is clawed back");
            require(r.coverEscrowQuote + r.coverBondQuote == uint256(-r.gradeQuote), "B: the shortfall is repaid");
            require(r.coverEscrowQuote <= escrow, "B: no more than the escrow");
            require(lens.bondInfo().bond1 == bondBefore - r.coverBondQuote, "B: the bond pays the rest");
        } else {
            (uint256 s1, uint256 j1,,,) = lens.ledger();
            require(j1 < j0, "C: ActiveLP absorbs the loss");
            require(s1 < 1e6, "C: the only StableLP left (dust only)");
            uint64 e = uint64(vm.envUint("EPOCH"));
            uint256 b0 = token0.balanceOf(owner);
            uint256 b1 = token1.balanceOf(owner);
            vm.broadcast(ownerKey);
            flows.claim(e, Tranche.Stable);
            uint256 paid = PriceMath.valueInQuote(token0.balanceOf(owner) - b0, token1.balanceOf(owner) - b1, price);
            console2.log("StableLP claim before (quote)", s0);
            console2.log("StableLP paid in kind, valued at the new price (quote)", paid);
            require(paid + 1e13 >= s0 && paid <= s0 + 1e15, "C: StableLP value intact");
        }
        console2.log("scenario passed its assertions:", scenario);
    }

    // ─── mechanics ───────────────────────────────────────────────────────────────────────────────

    function _curatorRebalance(
        int24 lower,
        int24 upper
    ) internal {
        vm.broadcast(curatorKey);
        vault.rebalance(lower, upper);
    }

    function _setOracle(
        uint160 price
    ) internal {
        vm.broadcast(ownerKey);
        oracle.setPrice(price);
    }

    function _spot() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = StateLibrary.getSlot0(manager, curatedKey.toId());
    }

    function _swap(
        PoolKey memory key,
        bool zeroForOne,
        uint256 amount,
        uint160 limit
    ) internal {
        vm.broadcast(ownerKey);
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amount), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _chop(
        uint256 rounds,
        uint256 amount
    ) internal {
        for (uint256 i; i < rounds; ++i) {
            _swap(curatedKey, true, amount, TickMath.MIN_SQRT_PRICE + 1);
            _swap(curatedKey, false, amount, TickMath.MAX_SQRT_PRICE - 1);
        }
    }

    /// @dev Pushes the curated pool to `tick`, then the oracle and the reference pool follow.
    function _moveTo(
        int24 tick
    ) internal {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        uint160 current = _spot();
        if (current != target) _swap(curatedKey, target < current, 1e30, target);
        _setOracle(target);
        (uint160 refCurrent,,,) = StateLibrary.getSlot0(manager, referenceKey.toId());
        if (refCurrent != target) _swap(referenceKey, target < refCurrent, 1e30, target);
    }

    /// @dev Syncs the oracle, settles, prints the record and asserts `S + J + E == A`.
    function _closeAndLog(
        string memory label
    ) internal returns (PeriodRecord memory r) {
        _setOracle(_spot());
        vm.broadcast(ownerKey);
        vault.settlePeriod();
        r = lens.periodRecord(vault.periodIndex() - 1);
        (uint256 s, uint256 j, uint256 e, uint256 v0, uint256 b0) = lens.ledger();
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
        console2.log("  bond", lens.bondInfo().bond1);
    }
}
