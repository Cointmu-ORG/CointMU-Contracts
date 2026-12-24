// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 5.5: no ticket finalizes while a loss is unresolved, and that state always ends.
///      The pool has 100 CMU, 40 of them buffered, so the buffer covers the ticket throughout.
contract LossFinalizationTest is PoolFixture {
    uint64 internal constant CL_GWEI = 60e9;
    uint256 internal constant MAX_UNRESOLVED = 42 days;

    uint256 internal ticket;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 99 ether);
        pool.exposed_moveBufferToCl(60 ether);
        _submit(_reportAfter(1 days));
        uint256 shares = pool.convertToShares(10 ether);
        vm.prank(alice);
        ticket = pool.requestWithdraw(shares);
    }

    /// @dev A report that asks to finalize the ticket.
    function _finalizing(uint256 secondsLater, uint256 lossGwei) internal returns (IStakingPool.OracleReport memory r) {
        r = _reportAfter(secondsLater);
        r.clBalanceGwei = CL_GWEI - uint64(lossGwei);
        r.finalizeUpToRequestId = ticket;
    }

    function _reject() internal {
        vm.prank(guardian);
        pool.rejectHeldReport();
    }

    function _isFinalized() internal view returns (bool) {
        return pool.lastFinalizedRequestId() == ticket;
    }

    function _continuation() internal {
        IStakingPool.OracleReport memory r = _finalizing(1 hours, 0);
        _submit(r);
        assertEq(pool.poolSummary().lastReportRefSlot, r.refSlot, "the continuation applies");
    }

    // ---------------------------------------------------------------------------------------
    // Blocked while unresolved
    // ---------------------------------------------------------------------------------------

    function test_continuationAfterARejection_finalizesNothing() public {
        _submit(_finalizing(1 days, 20e9));
        _reject();
        _continuation();
        assertFalse(_isFinalized(), "paid at a price that may be too high");
    }

    function test_continuationWithoutALoss_stillFinalizes() public {
        _submit(_reportAfter(1 days));
        _continuation();
        assertTrue(_isFinalized());
    }

    // ---------------------------------------------------------------------------------------
    // Every way out finalizes in the same report
    // ---------------------------------------------------------------------------------------

    function test_wayOut_nextReportShowsNoLoss() public {
        _submit(_finalizing(1 days, 20e9));
        _reject();
        _submit(_finalizing(1 days, 0));
        assertTrue(_isFinalized());
        assertApproxEqAbs(pool.getWithdrawalRequest(ticket).assets, 10 ether, 2);
    }

    function test_wayOut_guardianConfirms() public {
        IStakingPool.OracleReport memory r = _finalizing(1 days, 20e9);
        _submit(r);
        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertTrue(_isFinalized());
        assertApproxEqAbs(pool.getWithdrawalRequest(ticket).assets, 8 ether, 2);
    }

    function test_wayOut_oracleConfirms() public {
        _submit(_finalizing(1 days, 20e9));
        _submit(_finalizing(1 days, 20e9));
        assertTrue(_isFinalized());
    }

    function test_wayOut_seriesOfTenDays() public {
        for (uint256 i; i < 10; ++i) {
            _submit(_finalizing(1 days, 20e9));
            _reject();
        }
        _submit(_finalizing(1 days, 20e9));
        assertTrue(_isFinalized());
        assertApproxEqAbs(pool.getWithdrawalRequest(ticket).assets, 8 ether, 2);
    }

    /// @dev Reports too far apart for a series: each loss starts a new one.
    function test_wayOut_sparseReports() public {
        for (uint256 elapsed; elapsed < MAX_UNRESOLVED; elapsed += 3.5 days) {
            _submit(_finalizing(3.5 days, 20e9));
            assertTrue(pool.poolSummary().isReportHeld);
            _reject();
        }
        _submit(_finalizing(3.5 days, 20e9));
        assertTrue(_isFinalized());
    }

    /// @dev With a zero loss bound every growth restarts the window and the series. Without a
    ///      rejection, the hold itself must end too.
    function test_wayOut_lossThatGrowsWithEveryReport() public {
        PoolDefaults memory d = _defaults();
        d.maxLossBps = 0;
        pool.exposed_setParams(d);
        for (uint256 day; day < 42; ++day) {
            _submit(_finalizing(1 days, 1e9 + day));
            assertTrue(pool.poolSummary().isReportHeld);
            if (day % 2 == 0) _reject();
        }
        _submit(_finalizing(1 days, 2e9));
        assertTrue(_isFinalized());
    }

    function test_deadline_isExact() public {
        for (uint256 i; i < 12; ++i) {
            _submit(_finalizing(3.5 days, 20e9));
            _reject();
        }
        uint256 snapshot = vm.snapshotState();
        _submit(_finalizing(3.5 days - SECONDS_PER_SLOT, 20e9));
        assertTrue(pool.poolSummary().isReportHeld, "one slot short of 42 days");
        vm.revertToState(snapshot);
        _submit(_finalizing(3.5 days, 20e9));
        assertFalse(pool.poolSummary().isReportHeld);
    }

    /// @dev An earlier, resolved loss gives the next one no head start.
    function test_deadline_countsFromTheCurrentLossOnly() public {
        _submit(_finalizing(1 days, 20e9));
        _reject();
        _submit(_reportAfter(1 days));
        _submit(_finalizing(50 days, 20e9));
        assertTrue(pool.poolSummary().isReportHeld);
        _reject();
        _submit(_finalizing(4 days, 20e9));
        assertTrue(pool.poolSummary().isReportHeld);
    }

    /// @dev Whatever the oracle reports and the guardian does, the first loss report 42 days
    ///      after the first one applies and pays the ticket.
    function testFuzz_unresolvedLossAlwaysEnds(uint256 seed) public {
        uint256 start;
        while (true) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 wait = bound(seed, 12 hours, 6 days);
            uint256 lossGwei = bound(seed >> 64, 6e9, 55e9);
            if (seed % 5 == 0) {
                vm.prank(guardian);
                try pool.pauseReports() {} catch {}
            }
            vm.warp(block.timestamp + wait);
            if (pool.reportsPaused()) continue;
            _submit(_finalizing(0, lossGwei));
            if (!pool.poolSummary().isReportHeld) break;
            if (start == 0) start = block.timestamp;
            assertLt(block.timestamp - start, MAX_UNRESOLVED, "still held after the deadline");
            if (seed % 3 != 0) {
                _reject();
                if (seed % 2 == 0) _continuation();
            }
            assertFalse(_isFinalized());
        }
        assertTrue(_isFinalized());
        assertFalse(pool.poolSummary().isLossUnresolved);
    }
}
