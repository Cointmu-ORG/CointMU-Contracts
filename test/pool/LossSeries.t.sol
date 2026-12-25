// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 5.5: a rejected loss keeps deposits closed, and one reported for 10 days applies.
///      The pool has 100 CMU, so the loss bound is 5 CMU.
contract LossSeriesTest is PoolFixture {
    uint64 internal constant LOSS_GWEI = 20e9;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 99 ether);
        pool.exposed_moveBufferToCl(96 ether);
        _submit(_reportAfter(1 days));
    }

    function _loss(uint256 secondsLater, uint64 lossGwei) internal returns (IStakingPool.OracleReport memory r) {
        r = _reportAfter(secondsLater);
        r.clBalanceGwei = 96e9 - lossGwei;
        _submit(r);
    }

    function _reject() internal {
        vm.prank(guardian);
        pool.rejectHeldReport();
    }

    function _lossAndReject(uint256 secondsLater, uint64 lossGwei) internal {
        _loss(secondsLater, lossGwei);
        _reject();
    }

    function _isHeld() internal view returns (bool) {
        return pool.poolSummary().isReportHeld;
    }

    function _expectDepositsClosed(uint64 firstRefSlot) internal {
        assertTrue(pool.poolSummary().isLossUnresolved);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.LossUnresolved.selector, firstRefSlot));
        pool.deposit{value: 1 ether}();
    }

    // ---------------------------------------------------------------------------------------
    // Deposits after a rejection
    // ---------------------------------------------------------------------------------------

    function test_deposits_reopenWithTheNextAppliedValueReport() public {
        uint64 first = _loss(1 days, LOSS_GWEI).refSlot;
        _reject();
        _expectDepositsClosed(first);

        // A continuation applies too, but says nothing about the value.
        _submit(_reportAfter(1 hours));
        _expectDepositsClosed(first);

        _submit(_reportAfter(1 days));
        assertFalse(pool.poolSummary().isLossUnresolved);
        _deposit(bob, 1 ether);
    }

    function test_deposits_reopenWhenTheLossIsConfirmed() public {
        IStakingPool.OracleReport memory r = _loss(1 days, LOSS_GWEI);
        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertFalse(pool.poolSummary().isLossUnresolved);
        _deposit(bob, 1 ether);
    }

    function test_deposits_reopenWhenTheOracleConfirmsTheLoss() public {
        _loss(1 days, LOSS_GWEI);
        _loss(1 days, LOSS_GWEI);
        assertEq(pool.totalAssets(), 80 ether);
        _deposit(bob, 1 ether);
    }

    /// @dev Withdrawals do not depend on the deposit side.
    function test_requestsStayOpenWhileDepositsAreClosed() public {
        _lossAndReject(1 days, LOSS_GWEI);
        uint256 shares = pool.sharesOf(alice) / 2;
        vm.prank(alice);
        pool.requestWithdraw(shares);
    }

    // ---------------------------------------------------------------------------------------
    // The 10-day series
    // ---------------------------------------------------------------------------------------

    function test_series_appliesAfterTenDaysDespiteRejections() public {
        for (uint256 i; i < 10; ++i) {
            _lossAndReject(1 days, LOSS_GWEI);
        }
        assertEq(pool.totalAssets(), 100 ether);
        _loss(1 days - SECONDS_PER_SLOT, LOSS_GWEI);
        assertTrue(_isHeld(), "one slot short of 10 days");
        _reject();
        IStakingPool.OracleReport memory r = _reportAfter(12 hours);
        r.clBalanceGwei = 96e9 - LOSS_GWEI;
        vm.expectEmit(true, true, false, false, address(pool));
        emit IStakingPool.HeldReportConfirmed(r.refSlot, oracle);
        _submit(r);
        assertFalse(_isHeld());
        assertEq(pool.totalAssets(), 80 ether);
        _deposit(bob, 1 ether);
    }

    function test_series_exactlyTenDaysIsEnough() public {
        _lossAndReject(1 days, LOSS_GWEI);
        for (uint256 i; i < 9; ++i) {
            _lossAndReject(1 days, LOSS_GWEI);
        }
        _loss(1 days, LOSS_GWEI);
        assertEq(pool.totalAssets(), 80 ether);
    }

    function test_series_endsWithAnAppliedValueReport() public {
        for (uint256 i; i < 9; ++i) {
            _lossAndReject(1 days, LOSS_GWEI);
        }
        _submit(_reportAfter(1 days)); // no loss after all
        _loss(1 days, LOSS_GWEI);
        assertTrue(_isHeld(), "a new series");
        _reject();
        _loss(1 days, LOSS_GWEI);
        assertTrue(_isHeld());
    }

    function test_series_gapOfThreeDaysAllowedNotMore() public {
        _lossAndReject(1 days, LOSS_GWEI);
        _lossAndReject(3 days, LOSS_GWEI);
        _lossAndReject(3 days, LOSS_GWEI);
        _lossAndReject(3 days, LOSS_GWEI);
        uint256 snapshot = vm.snapshotState();
        _loss(3 days, LOSS_GWEI);
        assertEq(pool.totalAssets(), 80 ether);

        vm.revertToState(snapshot);
        _loss(3 days + SECONDS_PER_SLOT, LOSS_GWEI);
        assertTrue(_isHeld(), "silence ended the series");
        assertEq(pool.totalAssets(), 100 ether);
    }

    /// @dev Same size rule as for a held loss: at most one bound larger than the first.
    function test_series_muchLargerLossStartsItsOwn() public {
        for (uint256 i; i < 10; ++i) {
            _lossAndReject(1 days, LOSS_GWEI);
        }
        uint256 snapshot = vm.snapshotState();
        _loss(1 days, LOSS_GWEI + 5e9);
        assertEq(pool.totalAssets(), 75 ether);

        vm.revertToState(snapshot);
        uint64 larger = _loss(1 days, LOSS_GWEI + 5e9 + 1).refSlot;
        assertTrue(_isHeld());
        _reject();
        _expectDepositsClosed(larger);
        _loss(1 days, LOSS_GWEI + 5e9 + 1);
        assertTrue(_isHeld());
    }

    /// @dev The guardian also pauses reports as often as it may: the loss still lands, in the
    ///      cooldown between two pauses.
    function test_series_guardianPausesCannotPostponeItForEver() public {
        uint256 start = block.timestamp;
        for (uint256 i; i < 9; ++i) {
            _lossAndReject(1 days, LOSS_GWEI);
        }
        vm.prank(guardian);
        pool.pauseReports();
        vm.warp(block.timestamp + 14 days);
        for (uint256 i; i < 10; ++i) {
            _lossAndReject(1 days, LOSS_GWEI);
        }
        vm.prank(guardian);
        vm.expectPartialRevert(IStakingPool.GuardianPauseCooldown.selector);
        pool.pauseReports();
        _loss(1 days, LOSS_GWEI);
        assertEq(pool.totalAssets(), 80 ether);
        assertEq(block.timestamp - start, 34 days);
    }
}
