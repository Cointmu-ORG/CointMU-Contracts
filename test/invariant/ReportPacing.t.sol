// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {HandlerBase} from "./PoolHandler.sol";

/// @dev An oracle that picks any refSlot and any loss, with no guardian. Records, in real time,
///      when a loss window opened and when the value last moved.
contract PacingHandler is HandlerBase {
    uint256 internal constant LOSS_BPS = 500;

    uint256 public lastMoveAt;
    uint256 public windowOpenedAt;
    uint256 public windowLoss;
    uint64 internal windowSlot;

    uint256 public shortestMoveGap = type(uint256).max;
    uint256 public shortestWindow = type(uint256).max;
    bool public ghostLossOutgrewWindow;
    uint256 public confirmedLosses;

    constructor(PoolHarness pool_, address oracle_) HandlerBase(pool_, oracle_) {}

    function wait_(uint256 slots) external {
        vm.warp(block.timestamp + bound(slots, 1, 16_000) * SECONDS_PER_SLOT);
    }

    /// @dev Ages cluster around the limit; losses run from 0 to 30 % of the pool.
    function report(uint256 age, uint256 lossBps) public {
        uint256 pre = pool.totalAssets();
        uint256 lossWei = pre * bound(lossBps, 0, 3000) / BPS;
        uint64 cl = pool.exposed_clBalanceGwei();
        uint64 lossGwei = uint64(lossWei / 1e9);
        if (lossGwei >= cl) return;
        IStakingPool.OracleReport memory r;
        r.refSlot = _currentSlot() - uint64(bound(age, 0, 1000));
        r.clBalanceGwei = cl - lossGwei;
        r.clProcessedDepositsGwei = pool.exposed_processedDepositsGwei();
        vm.prank(oracle);
        try pool.submitReport(r) {}
        catch {
            return;
        }
        _record(pre, uint256(lossGwei) * 1e9);
    }

    /// @dev Several reports in one block, oldest first, spread over up to three frames.
    function burst(uint256 step, uint256 lossBps) external {
        step = bound(step, 0, 7300);
        for (uint256 i = 3; i > 0; --i) {
            report((i - 1) * step, lossBps);
        }
    }

    function _record(uint256 pre, uint256 loss) internal {
        (bytes32 heldHash,, uint64 firstHeld,) = pool.heldReport();
        if (heldHash != bytes32(0)) {
            if (firstHeld != windowSlot) (windowSlot, windowOpenedAt, windowLoss) = (firstHeld, block.timestamp, loss);
            return;
        }
        if (pool.totalAssets() == pre) return;
        uint256 limit = pre * LOSS_BPS / BPS;
        if (loss > limit) {
            ++confirmedLosses;
            uint256 window = block.timestamp - windowOpenedAt;
            if (window < shortestWindow) shortestWindow = window;
            if (loss > windowLoss + limit + 1e9) ghostLossOutgrewWindow = true;
        }
        if (lastMoveAt != 0 && block.timestamp - lastMoveAt < shortestMoveGap) {
            shortestMoveGap = block.timestamp - lastMoveAt;
        }
        (lastMoveAt, windowSlot) = (block.timestamp, 0);
    }
}

/// @notice Report rules hold in real time, whatever slots the oracle picks (spec 5.3, 5.5).
contract ReportPacingInvariants is PoolFixture {
    uint256 internal constant MAX_AGE_SECONDS = 900 * 6;

    PacingHandler internal handler;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 100_000 ether);
        pool.exposed_moveBufferToCl(99_000 ether);
        handler = new PacingHandler(pool, oracle);
        targetContract(address(handler));
    }

    function invariant_valueMovesAtMostOncePerFrame() public view {
        assertGe(handler.shortestMoveGap(), 7200 * 6 - MAX_AGE_SECONDS);
    }

    function invariant_heldLossWaitsForItsWindow() public view {
        assertGe(handler.shortestWindow(), 14_400 * 6 - MAX_AGE_SECONDS);
        assertFalse(handler.ghostLossOutgrewWindow());
    }

    /// @dev Reachability: the handler can confirm a held loss.
    function test_handlerConfirmsAHeldLoss() public {
        vm.warp(block.timestamp + 1 days);
        handler.report(0, 1000);
        vm.warp(block.timestamp + 1 days);
        handler.report(0, 1000);
        assertEq(handler.confirmedLosses(), 1);
        assertEq(handler.shortestWindow(), 1 days);
    }
}
