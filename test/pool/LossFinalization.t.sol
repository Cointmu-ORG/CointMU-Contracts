// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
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

    // ---------------------------------------------------------------------------------------
    // The deadline counts reported time only, and every clock starts again with a new oracle
    // ---------------------------------------------------------------------------------------

    function _assertHeldAndBlocked() internal {
        assertTrue(pool.poolSummary().isReportHeld, "applied without a hold");
        _reject();
        assertTrue(pool.poolSummary().isLossUnresolved);
        assertFalse(_isFinalized());
    }

    function _replaceOracle() internal {
        oracle = makeAddr("next oracle");
        vm.prank(owner);
        pool.setRole(keccak256("ORACLE"), oracle);
    }

    /// @dev One rejected loss, then silence: the guardian must be able to reject the next one.
    function test_deadline_doesNotRunDuringSilence() public {
        _submit(_finalizing(1 days, 20e9));
        _reject();
        _submit(_finalizing(MAX_UNRESOLVED + 1 days, 55e9));
        _assertHeldAndBlocked();
    }

    function test_deadline_doesNotRunDuringAnOwnerPause() public {
        _submit(_finalizing(1 days, 20e9));
        _reject();
        pool.exposed_setReportsPaused(true);
        vm.warp(block.timestamp + MAX_UNRESOLVED + 1 days);
        pool.exposed_setReportsPaused(false);
        _submit(_finalizing(1 hours, 55e9));
        _assertHeldAndBlocked();
    }

    /// @dev 38.5 days of rejected losses from one oracle give the next one no head start.
    function test_deadline_restartsWithANewOracle() public {
        for (uint256 i; i < 12; ++i) {
            _submit(_finalizing(3.5 days, 20e9));
            _reject();
        }
        _replaceOracle();
        assertTrue(pool.poolSummary().isLossUnresolved, "deposits stay closed");
        _continuation();
        assertFalse(_isFinalized(), "finalization stays blocked");
        _submit(_finalizing(3.5 days, 55e9));
        _assertHeldAndBlocked();
    }

    /// @dev The same for the 10-day series.
    function test_series_restartsWithANewOracle() public {
        for (uint256 i; i < 10; ++i) {
            _submit(_finalizing(1 days, 20e9));
            _reject();
        }
        _replaceOracle();
        _submit(_finalizing(1 days, 20e9));
        _assertHeldAndBlocked();
        for (uint256 i; i < 9; ++i) {
            _submit(_finalizing(1 days, 20e9));
            _assertHeldAndBlocked();
        }
        _submit(_finalizing(1 days, 20e9));
        assertTrue(_isFinalized(), "10 days of its own reports");
    }

    /// @dev The old oracle's held loss is not half of a confirmation by the new one.
    function test_lossWindow_restartsWithANewOracle() public {
        _submit(_finalizing(1 days, 20e9));
        _replaceOracle();
        assertTrue(pool.poolSummary().isReportHeld, "the hold itself stays");
        IStakingPool.OracleReport memory r = _finalizing(1 days, 20e9);
        _submit(r);
        (,, uint64 firstHeldRefSlot,) = pool.heldReport();
        assertTrue(pool.poolSummary().isReportHeld, "applied without a hold of its own");
        assertEq(firstHeldRefSlot, r.refSlot);
        _submit(_finalizing(1 days, 20e9));
        assertTrue(_isFinalized(), "the new oracle confirms its own report");
    }

    /// @dev A gap counts 7 days at most, so the seventh report is the first with 42 counted days.
    function test_wayOut_reportsMoreThanAWeekApart() public {
        for (uint256 i; i < 6; ++i) {
            _submit(_finalizing(8 days, 20e9));
            _assertHeldAndBlocked();
        }
        _submit(_finalizing(8 days, 20e9));
        assertTrue(_isFinalized());
    }

    /// @dev The owner parameter MAX_REPORT_GAP bounds rises only; it cannot stop this clock.
    function test_deadline_ignoresTheReportGapParameter() public {
        PoolDefaults memory d = _defaults();
        d.maxReportGap = 1 hours;
        pool.exposed_setParams(d);
        for (uint256 i; i < 12; ++i) {
            _submit(_finalizing(3.5 days, 20e9));
            _assertHeldAndBlocked();
        }
        _submit(_finalizing(3.5 days, 20e9));
        assertTrue(_isFinalized());
    }

    /// @dev A loss that grows while the guardian rejects and pauses all it can.
    function test_wayOut_growingLossWithEveryGuardianPause() public {
        PoolDefaults memory d = _defaults();
        d.maxLossBps = 0;
        pool.exposed_setParams(d);
        for (uint256 day; day < 200 && !_isFinalized(); ++day) {
            vm.prank(guardian);
            try pool.pauseReports() {} catch {}
            vm.warp(block.timestamp + 1 days);
            if (pool.reportsPaused()) continue;
            _submit(_finalizing(0, 1e9 + day));
            if (pool.poolSummary().isReportHeld) _reject();
        }
        assertTrue(_isFinalized(), "blocked for 200 days");
    }

    /// @dev Whatever the oracle reports and the guardian does, the first loss report with 42
    ///      counted days behind it applies and pays the ticket. A new oracle starts from zero.
    function testFuzz_unresolvedLossAlwaysEnds(uint256 seed) public {
        uint256 lastLossAt;
        uint256 counted;
        uint256 oracleChanges;
        while (true) {
            seed = uint256(keccak256(abi.encode(seed)));
            if (seed % 5 == 0) {
                vm.prank(guardian);
                try pool.pauseReports() {} catch {}
            }
            vm.warp(block.timestamp + bound(seed, 12 hours, 12 days));
            if (oracleChanges < 3 && seed % 11 == 0) {
                ++oracleChanges;
                _replaceOracle();
                lastLossAt = 0;
            }
            if (pool.reportsPaused()) continue;
            _submit(_finalizing(0, bound(seed >> 64, 6e9, 55e9)));
            if (!pool.poolSummary().isReportHeld) break;
            counted = lastLossAt == 0 ? 0 : counted + Math.min(block.timestamp - lastLossAt, 7 days);
            lastLossAt = block.timestamp;
            assertLt(counted, MAX_UNRESOLVED, "still held after the deadline");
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
