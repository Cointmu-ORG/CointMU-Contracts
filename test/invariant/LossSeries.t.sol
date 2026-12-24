// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {HandlerBase} from "./PoolHandler.sol";

/// @dev An oracle that reports any loss at any time, and a guardian that rejects or pauses at
///      random. Records, in real time, how long losses above the bound took to apply.
contract LossSeriesHandler is HandlerBase {
    address internal immutable guardian;
    address internal immutable depositor;

    uint256 public firstLossAt;
    uint256 public shortestAfterRejection = type(uint256).max;
    uint256 public shortestWithoutRejection = type(uint256).max;
    bool public ghostDepositDuringLoss;
    bool public ghostDepositRefused;
    uint256 public appliedAfterRejection;

    constructor(PoolHarness pool_, address oracle_, address guardian_, address depositor_) HandlerBase(pool_, oracle_) {
        (guardian, depositor) = (guardian_, depositor_);
    }

    /// @dev Losses cluster at 20 % so that series form; sometimes 0 to 40 %.
    function report(uint256 waitSeconds, uint256 lossSeed) public {
        vm.warp(block.timestamp + bound(waitSeconds, 12 hours, lossSeed % 7 == 0 ? 5 days : 1 days));
        uint256 bps = lossSeed % 5 == 0 ? bound(lossSeed, 0, 4000) : 2000;
        uint256 pre = pool.totalAssets();
        uint64 cl = pool.exposed_clBalanceGwei();
        uint256 lossGwei = pre * bps / BPS / 1e9;
        if (lossGwei >= cl) return;
        bool isHeldBefore = pool.poolSummary().isReportHeld;
        bool isApplied = _submit(cl - uint64(lossGwei), 0);
        if (pool.reportsPaused()) return;
        if (!isApplied) {
            if (firstLossAt == 0) firstLossAt = block.timestamp;
            return;
        }
        if (lossGwei * 1e9 > pre * 500 / BPS) {
            uint256 elapsed = block.timestamp - firstLossAt;
            if (isHeldBefore) {
                if (elapsed < shortestWithoutRejection) shortestWithoutRejection = elapsed;
            } else {
                ++appliedAfterRejection;
                if (elapsed < shortestAfterRejection) shortestAfterRejection = elapsed;
            }
        }
        firstLossAt = 0;
    }

    /// @dev Several rejected reports in a row, or random fuzzing would rarely reach day 10.
    function persist(uint256 count) external {
        for (uint256 i = bound(count, 1, 12); i > 0; --i) {
            report(1 days, 1);
            reject();
        }
    }

    function reject() public {
        vm.prank(guardian);
        try pool.rejectHeldReport() {} catch {}
    }

    function pause() external {
        vm.prank(guardian);
        try pool.pauseReports() {} catch {}
    }

    function deposit() external {
        vm.deal(depositor, 1 ether);
        vm.prank(depositor);
        try pool.deposit{value: 1 ether}() {
            if (firstLossAt != 0) ghostDepositDuringLoss = true;
        } catch {
            if (firstLossAt == 0) ghostDepositRefused = true;
        }
    }
}

contract LossSeriesInvariants is PoolFixture {
    LossSeriesHandler internal handler;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 1_000_000 ether);
        pool.exposed_moveBufferToCl(990_000 ether);
        handler = new LossSeriesHandler(pool, oracle, guardian, makeAddr("depositor"));
        targetContract(address(handler));
    }

    /// @dev Blocks may fall anywhere in a slot, so real time can be up to one slot shorter.
    function invariant_guardianHasItsTimeToObject() public view {
        assertGt(handler.shortestWithoutRejection(), 1 days - SECONDS_PER_SLOT, "held loss: two frames");
        assertGt(handler.shortestAfterRejection(), 10 days - SECONDS_PER_SLOT, "rejected loss: the whole series");
    }

    function invariant_depositsClosedExactlyWhileALossIsUnresolved() public view {
        assertFalse(handler.ghostDepositDuringLoss());
        assertFalse(handler.ghostDepositRefused());
        IStakingPool.PoolSummary memory s = pool.poolSummary();
        assertEq(s.isLossUnresolved, handler.firstLossAt() != 0);
        if (s.isReportHeld) assertTrue(s.isLossUnresolved);
    }

    function test_handlerReachesAnAppliedSeries() public {
        handler.persist(12);
        assertEq(handler.appliedAfterRejection(), 1);
        assertEq(handler.shortestAfterRejection(), 10 days);
    }
}
