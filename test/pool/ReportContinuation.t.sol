// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 5.3: a report less than one frame (7 200 slots) after the last value report must
///      be a continuation: the stored CL figures, no elReceivedWei, only id lists. Continuations
///      wait while a report is held.
contract ReportContinuationTest is PoolFixture {
    bytes32 internal constant SPLIT = keccak256("SPLIT_CONTINUATION");
    uint64 internal constant FRAME = 7200;
    uint256 internal constant LOSS_CONFIRM_SLOTS = 14_400;
    /// @dev A CL rise of 0.001 CMU: far below the rise bound over one frame (~0.02 CMU).
    uint64 internal constant SMALL_RISE_GWEI = 1e6;

    /// @dev Slot of the value report made in setUp.
    uint64 internal opened;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 100 ether);
        pool.exposed_moveBufferToCl(96 ether);
        _addValidatorsWithStatus(); // ids 0..7, before the opening report so drops are old enough
        _submit(_reportAfter(1 days));
        opened = pool.exposed_lastRefSlot();
    }

    // ---------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------

    /// @dev ids 0-1 and 2-3 Predeposited (confirm, invalid), 4-5 Staked (exit), 6-7 ExitRequested.
    function _addValidatorsWithStatus() internal {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(8, 0);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        for (uint256 id; id < 4; ++id) {
            pool.exposed_setValidatorStatus(id, IStakingPool.ValidatorStatus.Predeposited);
        }
        pool.exposed_setValidatorStatus(4, IStakingPool.ValidatorStatus.Staked);
        pool.exposed_setValidatorStatus(5, IStakingPool.ValidatorStatus.Staked);
        pool.exposed_setValidatorStatus(6, IStakingPool.ValidatorStatus.ExitRequested);
        pool.exposed_setValidatorStatus(7, IStakingPool.ValidatorStatus.ExitRequested);
    }

    /// @dev A continuation-shaped report (stored CL figures, no EL) at `slot`.
    function _at(uint64 slot) internal returns (IStakingPool.OracleReport memory r) {
        vm.warp(GENESIS_TIME + uint256(slot) * SECONDS_PER_SLOT);
        r = _baseReport();
        assertEq(r.refSlot, slot);
    }

    function _withLoss(IStakingPool.OracleReport memory r, uint256 bps)
        internal
        pure
        returns (IStakingPool.OracleReport memory)
    {
        r.clBalanceGwei -= uint64((uint256(r.clBalanceGwei) * bps) / 10_000);
        return r;
    }

    function _splitError(uint64 refSlot, uint64 anchor) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, SPLIT, refSlot, anchor + FRAME);
    }

    function _expectRefused(IStakingPool.OracleReport memory r, bytes memory reason) internal {
        vm.prank(oracle);
        vm.expectRevert(reason);
        pool.submitReport(r);
    }

    function _heldHash() internal view returns (bytes32 reportHash) {
        (reportHash,,,) = pool.heldReport();
    }

    function _status(uint256 id) internal view returns (IStakingPool.ValidatorStatus) {
        return pool.getValidator(id).status;
    }

    // ---------------------------------------------------------------------------------------
    // Frame boundary (7 199, 7 200, 7 201)
    // ---------------------------------------------------------------------------------------

    function test_boundary_7199_valueChangeRefused() public {
        IStakingPool.OracleReport memory r = _at(opened + FRAME - 1);
        r.clBalanceGwei += SMALL_RISE_GWEI;
        _expectRefused(r, _splitError(r.refSlot, opened));
    }

    function test_boundary_7199_continuationApplies() public {
        uint256 assets = pool.totalAssets();
        _submit(_at(opened + FRAME - 1));
        assertEq(pool.exposed_lastRefSlot(), opened + FRAME - 1);
        assertEq(pool.totalAssets(), assets);
    }

    function test_boundary_7200_isFreshValueReport() public {
        uint256 assets = pool.totalAssets();
        IStakingPool.OracleReport memory r = _at(opened + FRAME);
        r.clBalanceGwei += SMALL_RISE_GWEI;
        _submit(r);
        assertEq(pool.totalAssets(), assets + uint256(SMALL_RISE_GWEI) * 1e9);
        assertEq(_heldHash(), bytes32(0));
    }

    function test_boundary_7201_isFreshValueReport() public {
        uint256 assets = pool.totalAssets();
        IStakingPool.OracleReport memory r = _at(opened + FRAME + 1);
        r.clBalanceGwei += SMALL_RISE_GWEI;
        _submit(r);
        assertEq(pool.totalAssets(), assets + uint256(SMALL_RISE_GWEI) * 1e9);
    }

    function test_continuation_doesNotMoveTheFrameAnchor() public {
        _submit(_at(opened + 100));
        _submit(_at(opened + 200));
        IStakingPool.OracleReport memory r = _at(opened + FRAME);
        r.clBalanceGwei += SMALL_RISE_GWEI;
        _submit(r); // still one frame after the value report, not after the continuations
        assertEq(pool.exposed_clBalanceGwei(), r.clBalanceGwei);
    }

    function test_continuation_refusesElReceived() public {
        vm.deal(address(pool), address(pool).balance + 1 ether); // unaccounted CMU
        IStakingPool.OracleReport memory r = _at(opened + 1);
        r.elReceivedWei = 1;
        _expectRefused(r, _splitError(r.refSlot, opened));
    }

    function test_continuation_refusesProcessedDepositsChange() public {
        pool.exposed_setDepositedGwei(64e9, 32e9);
        IStakingPool.OracleReport memory r = _at(opened + 1);
        r.clProcessedDepositsGwei = 33e9;
        r.clBalanceGwei += 1e9; // the deposit moved from in flight to the CL: value unchanged
        _expectRefused(r, _splitError(r.refSlot, opened));
    }

    // ---------------------------------------------------------------------------------------
    // Each list alone in a continuation changes totalAssets by exactly 0
    // ---------------------------------------------------------------------------------------

    function _assertContinuationKeepsValue(IStakingPool.OracleReport memory r) internal {
        uint256 assets = pool.totalAssets();
        uint256 shares = pool.totalShares();
        uint256 mark = pool.highWaterMark();
        uint256 recipientShares = pool.sharesOf(recipient);
        _submit(r);
        assertEq(pool.totalAssets(), assets, "totalAssets");
        assertEq(pool.totalShares(), shares, "totalShares");
        assertEq(pool.highWaterMark(), mark, "high-water mark");
        assertEq(pool.sharesOf(recipient), recipientShares, "no commission");
        assertEq(splitter.calls(), 0, "no splitter hook");
    }

    function test_continuation_confirmationsOnly() public {
        IStakingPool.OracleReport memory r = _at(opened + 1);
        r.confirmedValidatorIds = _ids(0, 2);
        _assertContinuationKeepsValue(r);
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.Confirmed));
    }

    function test_continuation_invalidsOnly() public {
        IStakingPool.OracleReport memory r = _at(opened + 1);
        r.invalidValidatorIds = _ids(2, 2);
        _assertContinuationKeepsValue(r);
        assertEq(uint8(_status(3)), uint8(IStakingPool.ValidatorStatus.Invalid));
    }

    function test_continuation_exitsOnly() public {
        IStakingPool.OracleReport memory r = _at(opened + 1);
        r.exitedValidatorIds = _ids(4, 2);
        _assertContinuationKeepsValue(r);
        assertEq(uint8(_status(5)), uint8(IStakingPool.ValidatorStatus.Exited));
    }

    function test_continuation_droppedExitsOnly() public {
        IStakingPool.OracleReport memory r = _at(opened + 1);
        r.droppedExitValidatorIds = _ids(6, 2);
        _assertContinuationKeepsValue(r);
        assertEq(uint8(_status(7)), uint8(IStakingPool.ValidatorStatus.Staked));
    }

    // ---------------------------------------------------------------------------------------
    // Split sequences: a real small rise is not held
    // ---------------------------------------------------------------------------------------

    function test_rapidSplit_realSmallRiseNotHeld() public {
        IStakingPool.OracleReport memory opener = _at(opened + FRAME);
        opener.clBalanceGwei += SMALL_RISE_GWEI;
        opener.confirmedValidatorIds = _one(0);
        _submit(opener);
        uint256 assets = pool.totalAssets();
        for (uint256 i = 1; i < 5; ++i) {
            IStakingPool.OracleReport memory next = _at(opener.refSlot + uint64(i));
            if (i == 1) next.confirmedValidatorIds = _one(1);
            if (i == 2) next.invalidValidatorIds = _ids(2, 2);
            if (i == 3) next.exitedValidatorIds = _ids(4, 2);
            if (i == 4) next.droppedExitValidatorIds = _ids(6, 2);
            _submit(next);
            assertEq(_heldHash(), bytes32(0), "not held");
        }
        assertEq(pool.totalAssets(), assets);
        assertEq(uint8(_status(7)), uint8(IStakingPool.ValidatorStatus.Staked));
    }

    // ---------------------------------------------------------------------------------------
    // Held reports: continuations wait until the hold is resolved
    // ---------------------------------------------------------------------------------------

    function _holdSixPercentLoss() internal returns (IStakingPool.OracleReport memory held) {
        held = _withLoss(_at(opened + FRAME), 600);
        held.confirmedValidatorIds = _one(0);
        _submit(held);
        assertEq(_heldHash(), keccak256(abi.encode(held)));
    }

    function test_held_continuationWaitsForGuardian() public {
        IStakingPool.OracleReport memory held = _holdSixPercentLoss();
        IStakingPool.OracleReport memory next = _at(held.refSlot + 1);
        next.confirmedValidatorIds = _one(1);
        _expectRefused(next, abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, held.refSlot));

        vm.prank(guardian);
        pool.confirmHeldReport(held);
        uint256 assets = pool.totalAssets();

        next = _at(held.refSlot + 2); // carries the confirmed figures
        next.confirmedValidatorIds = _one(1);
        _submit(next);
        assertEq(pool.totalAssets(), assets);
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.Confirmed));
    }

    function test_held_lossSplitIsConfirmedByLaterReport() public {
        IStakingPool.OracleReport memory held = _holdSixPercentLoss();
        uint256 pre = pool.totalAssets();
        _expectRefused(_at(held.refSlot + 1), abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, held.refSlot));

        IStakingPool.OracleReport memory confirming = _withLoss(_at(held.refSlot + uint64(LOSS_CONFIRM_SLOTS)), 600);
        confirming.confirmedValidatorIds = _one(0);
        vm.expectEmit(true, true, false, false, address(pool));
        emit IStakingPool.HeldReportConfirmed(confirming.refSlot, oracle);
        _submit(confirming);
        assertEq(_heldHash(), bytes32(0));
        assertEq(pool.exposed_clBalanceGwei(), confirming.clBalanceGwei);
        assertLt(pool.totalAssets(), pre);

        IStakingPool.OracleReport memory next = _at(confirming.refSlot + 1);
        next.confirmedValidatorIds = _one(1);
        _submit(next);
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.Confirmed));
    }

    function test_held_rejectedThenContinuationsApplyAndValueWaitsAFrame() public {
        IStakingPool.OracleReport memory held = _holdSixPercentLoss();
        uint256 assets = pool.totalAssets();
        vm.prank(guardian);
        pool.rejectHeldReport();

        IStakingPool.OracleReport memory next = _at(held.refSlot + 1);
        next.confirmedValidatorIds = _one(0);
        _submit(next);
        assertEq(pool.totalAssets(), assets);

        IStakingPool.OracleReport memory value = _at(held.refSlot + FRAME - 1);
        value.clBalanceGwei += SMALL_RISE_GWEI;
        _expectRefused(value, _splitError(value.refSlot, held.refSlot));
        value = _at(held.refSlot + FRAME);
        value.clBalanceGwei += SMALL_RISE_GWEI;
        _submit(value);
        assertEq(pool.exposed_clBalanceGwei(), value.clBalanceGwei);
    }

    // ---------------------------------------------------------------------------------------
    // Regression: a loss above the bound cannot pass in pieces
    // ---------------------------------------------------------------------------------------

    function test_regression_twoRapidThreePercentLossesRefused() public {
        IStakingPool.OracleReport memory first = _withLoss(_at(opened + FRAME), 300);
        _submit(first);
        uint256 assets = pool.totalAssets();
        IStakingPool.OracleReport memory second = _withLoss(_at(first.refSlot + 1), 300);
        _expectRefused(second, _splitError(second.refSlot, first.refSlot));
        assertEq(pool.totalAssets(), assets);
    }

    function test_regression_heldSixThenThreeWithinFrameRefused() public {
        IStakingPool.OracleReport memory held = _holdSixPercentLoss();
        IStakingPool.OracleReport memory smaller = _withLoss(_at(held.refSlot + 1), 300);
        _expectRefused(smaller, abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, held.refSlot));
        assertEq(_heldHash(), keccak256(abi.encode(held)), "the hold stays");
    }

    function test_regression_threeThenSixWithinFrameRefused() public {
        IStakingPool.OracleReport memory first = _withLoss(_at(opened + FRAME), 300);
        _submit(first);
        IStakingPool.OracleReport memory second = _withLoss(_at(first.refSlot + 1), 600);
        _expectRefused(second, _splitError(second.refSlot, first.refSlot));
    }

    /// @dev Within one frame of a value report, no second report moves the value, whatever the
    ///      two losses and the gap.
    function testFuzz_regression_valueMovesOncePerFrame(uint256 firstBps, uint256 secondBps, uint256 gap) public {
        firstBps = bound(firstBps, 0, 600);
        secondBps = bound(secondBps, 1, 600);
        gap = bound(gap, 1, FRAME - 1);
        IStakingPool.OracleReport memory first = _withLoss(_at(opened + FRAME), firstBps);
        _submit(first);
        uint256 assets = pool.totalAssets();
        IStakingPool.OracleReport memory second = _withLoss(_at(first.refSlot + uint64(gap)), secondBps);
        bytes memory reason = _heldHash() != bytes32(0)
            ? abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, first.refSlot)
            : _splitError(second.refSlot, first.refSlot);
        _expectRefused(second, reason);
        assertEq(pool.totalAssets(), assets);
    }

    // ---------------------------------------------------------------------------------------
    // Rise bound after continuations (review finding: Δt from the frame anchor)
    // ---------------------------------------------------------------------------------------

    /// @dev The rise bound over `elapsedSlots` at the default 15 % APR (PoolReports.t.sol).
    function _frameRiseGwei(uint256 elapsedSlots) internal view returns (uint64) {
        uint256 elapsed = elapsedSlots * SECONDS_PER_SLOT;
        return uint64((pool.totalAssets() * 1500 * elapsed) / (10_000 * 365 days) / 1e9);
    }

    /// @dev A status-only continuation late in the frame must not shrink the rise allowance of
    ///      the next value report: the CL figures it repeats are as old as the anchor.
    function test_riseBound_lateContinuationKeepsTheFrameAllowance() public {
        IStakingPool.OracleReport memory late = _at(opened + FRAME - 200);
        late.confirmedValidatorIds = _ids(0, 1);
        _submit(late);
        IStakingPool.OracleReport memory value = _at(opened + FRAME);
        value.clBalanceGwei += _frameRiseGwei(FRAME) / 2;
        _submit(value);
        assertEq(pool.poolSummary().unrecognisedAssets, 0, "an honest rise over one frame applies in full");
        assertEq(pool.poolSummary().clBalanceGwei, value.clBalanceGwei);
    }

    function test_riseBound_lateContinuationStillBoundsTheFrame() public {
        IStakingPool.OracleReport memory late = _at(opened + FRAME - 200);
        late.confirmedValidatorIds = _ids(0, 1);
        _submit(late);
        IStakingPool.OracleReport memory value = _at(opened + FRAME);
        value.clBalanceGwei += 2 * _frameRiseGwei(FRAME);
        _submit(value);
        assertGt(pool.poolSummary().unrecognisedAssets, 0, "twice the frame allowance does not fit");
    }

    /// @dev After the guardian confirms a held loss, the allowance runs from the confirmed slot.
    function test_riseBound_confirmedHoldThenLateContinuation() public {
        IStakingPool.OracleReport memory held = _holdSixPercentLoss();
        vm.prank(guardian);
        pool.confirmHeldReport(held);
        IStakingPool.OracleReport memory late = _at(held.refSlot + FRAME - 200);
        late.confirmedValidatorIds = _one(1);
        _submit(late);
        IStakingPool.OracleReport memory value = _at(held.refSlot + FRAME);
        value.clBalanceGwei += _frameRiseGwei(FRAME) / 2;
        _submit(value);
        assertEq(_heldHash(), bytes32(0));
        assertEq(pool.poolSummary().unrecognisedAssets, 0);
    }

    /// @dev A continuation neither recognises nor drops what the value report left over.
    function test_continuation_keepsUnrecognisedValue() public {
        IStakingPool.OracleReport memory value = _at(opened + FRAME);
        value.clBalanceGwei += 5e9;
        _submit(value);
        uint256 assets = pool.totalAssets();
        uint256 left = pool.poolSummary().unrecognisedAssets;
        assertGt(left, 0);
        uint256 shares = pool.totalShares();
        _submit(_at(value.refSlot + 1));
        assertEq(pool.totalAssets(), assets);
        assertEq(pool.poolSummary().unrecognisedAssets, left);
        assertEq(pool.totalShares(), shares, "no commission");
    }
}
