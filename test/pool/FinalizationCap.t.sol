// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 5.3: one report finalizes at most MAX_FINALIZATIONS_PER_REPORT (30) requests, in id
///      order; a further `finalizeUpToRequestId` stops at the cap and does not revert.
contract FinalizationCapTest is PoolFixture {
    uint256 internal constant CAP = 30;
    uint256 internal constant TICKETS = 45;
    uint256 internal constant SPAM_REQUESTS = 1000;

    address internal spammer = makeAddr("spammer");

    function _requests(address account, uint256 count, uint256 sharesEach) internal {
        vm.startPrank(account);
        for (uint256 i; i < count; ++i) {
            pool.requestWithdraw(sharesEach);
        }
        vm.stopPrank();
    }

    function _status(uint256 id) internal view returns (IStakingPool.WithdrawalStatus) {
        return pool.getWithdrawalRequest(id).status;
    }

    /// @dev A report one slot after the last: a continuation after the first value report.
    function _finalizingReport(uint256 upToId) internal {
        IStakingPool.OracleReport memory r = _reportAfter(SECONDS_PER_SLOT);
        r.finalizeUpToRequestId = upToId;
        _submit(r);
    }

    function test_cap_pastTheCapFinalizesExactlyTheCapThenContinuesInIdOrder() public {
        uint256 shares = _deposit(alice, TICKETS * 1 ether);
        _requests(alice, TICKETS, shares / TICKETS);

        IStakingPool.OracleReport memory value = _reportAfter(1 days);
        value.finalizeUpToRequestId = TICKETS;
        _submit(value);
        uint256 firstReportAt = block.timestamp;
        assertEq(pool.lastFinalizedRequestId(), CAP, "exactly the cap, no revert");
        assertEq(uint8(_status(CAP)), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertEq(uint8(_status(CAP + 1)), uint8(IStakingPool.WithdrawalStatus.Pending));

        _finalizingReport(TICKETS); // a continuation: finalization is allowed there
        assertEq(pool.lastFinalizedRequestId(), TICKETS);
        for (uint256 id = 1; id <= TICKETS; ++id) {
            IStakingPool.WithdrawalRequest memory t = pool.getWithdrawalRequest(id);
            assertEq(uint8(t.status), uint8(IStakingPool.WithdrawalStatus.Finalized));
            assertEq(t.finalizedAt, id <= CAP ? firstReportAt : block.timestamp, "id order");
        }
    }

    function test_cap_belowTheCapFinalizesUpToTheGivenId() public {
        uint256 shares = _deposit(alice, 10 ether);
        _requests(alice, 10, shares / 10);
        IStakingPool.OracleReport memory value = _reportAfter(1 days);
        value.finalizeUpToRequestId = 7;
        _submit(value);
        assertEq(pool.lastFinalizedRequestId(), 7);
    }

    /// @dev Spec 12.5: 1 000 minimum-size requests ahead of alice cost each report at most the cap, so
    ///      every report lands; alice is finalized after ceil(1 001 / 30) reports.
    function test_spam_tinyRequestsCannotStopReports() public {
        vm.deal(spammer, 101 ether);
        uint256 spamShares = _deposit(spammer, 101 ether);
        _requests(spammer, SPAM_REQUESTS, spamShares / SPAM_REQUESTS);
        uint256 aliceShares = _deposit(alice, 1 ether);
        vm.prank(alice);
        uint256 aliceTicket = pool.requestWithdraw(aliceShares);

        uint256 reports;
        while (pool.lastFinalizedRequestId() < aliceTicket) {
            uint256 before = pool.lastFinalizedRequestId();
            _finalizingReport(aliceTicket);
            uint256 finalized = pool.lastFinalizedRequestId() - before;
            assertEq(finalized, aliceTicket - before < CAP ? aliceTicket - before : CAP, "bounded work");
            ++reports;
        }
        assertEq(reports, (aliceTicket + CAP - 1) / CAP);
        assertEq(uint8(_status(aliceTicket)), uint8(IStakingPool.WithdrawalStatus.Finalized));
    }
}
