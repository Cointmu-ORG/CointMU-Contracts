// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 5.5: how old a report may be, which loss confirms a held loss, and what a report
///      pause stops.
contract ReportRulesTest is PoolFixture {
    bytes32 internal constant TOO_OLD = keccak256("REF_SLOT_TOO_OLD");
    uint64 internal constant MAX_AGE = 900;
    uint64 internal constant FRAME = 7200;
    uint64 internal constant LOSS_CONFIRM_SLOTS = 14_400;
    /// @dev Storage word of the held-report slots (Upgrade.t.sol pins the offsets).
    uint256 internal constant HELD_SLOTS_WORD = 21;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 99 ether);
        pool.exposed_moveBufferToCl(96 ether); // totalAssets 100: a 5 CMU loss is the bound
    }

    function _loss(uint256 secondsLater, uint64 lossGwei) internal returns (IStakingPool.OracleReport memory r) {
        r = _reportAfter(secondsLater);
        r.clBalanceGwei = 96e9 - lossGwei;
        _submit(r);
    }

    function _held() internal view returns (bool isHeld, uint64 firstHeld) {
        bytes32 heldHash;
        (heldHash,, firstHeld,) = pool.heldReport();
        isHeld = heldHash != bytes32(0);
    }

    // ---------------------------------------------------------------------------------------
    // Report age
    // ---------------------------------------------------------------------------------------

    function test_age_atLimitApplies() public {
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.refSlot -= MAX_AGE;
        _submit(r);
        assertEq(pool.exposed_lastRefSlot(), r.refSlot);
    }

    function test_age_aboveLimitReverts() public {
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        uint64 current = r.refSlot;
        r.refSlot -= MAX_AGE + 1;
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, TOO_OLD, r.refSlot, current - MAX_AGE)
        );
        pool.submitReport(r);
    }

    function test_age_appliesToContinuations() public {
        _submit(_reportAfter(1 days));
        IStakingPool.OracleReport memory r = _baseReport();
        r.refSlot += 1;
        vm.warp(block.timestamp + uint256(MAX_AGE + 2) * SECONDS_PER_SLOT);
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector, TOO_OLD, r.refSlot, _currentSlot() - MAX_AGE
            )
        );
        pool.submitReport(r);
    }

    function test_age_heldReportStaysConfirmable() public {
        IStakingPool.OracleReport memory r = _loss(1 days, 6e9);
        vm.warp(block.timestamp + 10 days);
        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertEq(pool.totalAssets(), 94 ether);
    }

    // ---------------------------------------------------------------------------------------
    // Snapshot after the last applied report
    // ---------------------------------------------------------------------------------------

    /// @dev The snapshot still shows the 2 CMU that the confirmed report accounted for meanwhile.
    function test_snapshot_beforeAConfirmedReportIsStale() public {
        vm.deal(address(pool), pool.exposed_accountedBalance() + 2 ether);
        IStakingPool.OracleReport memory held = _reportAfter(1 days);
        held.clBalanceGwei -= 10e9;
        held.elReceivedWei = 2 ether;
        _submit(held);
        IStakingPool.OracleReport memory next = _reportAfter(12 hours);
        (next.clBalanceGwei, next.elReceivedWei) = (held.clBalanceGwei, 2 ether);

        vm.warp(block.timestamp + 10 minutes);
        vm.prank(guardian);
        pool.confirmHeldReport(held);
        vm.deal(address(pool), address(pool).balance + 2 ether); // arrives after the snapshot
        uint64 landed = _currentSlot();

        vm.expectRevert(abi.encodeWithSelector(IStakingPool.StaleReport.selector, next.refSlot, landed));
        vm.prank(oracle);
        pool.submitReport(next);
    }

    function test_snapshot_firstSlotAfterTheLandingBlockApplies() public {
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        vm.warp(block.timestamp + 10 minutes);
        _submit(r);
        uint64 landed = _currentSlot();
        r = _reportAfter(SECONDS_PER_SLOT);
        assertEq(r.refSlot, landed + 1);
        _submit(r);
        assertEq(pool.exposed_lastRefSlot(), landed + 1);
    }

    // ---------------------------------------------------------------------------------------
    // Confirming a held loss
    // ---------------------------------------------------------------------------------------

    function test_loss_confirmedUpToOneBoundLarger() public {
        _loss(1 days, 6e9);
        _loss(uint256(LOSS_CONFIRM_SLOTS) * SECONDS_PER_SLOT, 11e9); // 6 held + 5 bound
        (bool isHeld,) = _held();
        assertFalse(isHeld);
        assertEq(pool.totalAssets(), 89 ether);
    }

    function test_loss_largerThanThatStartsItsOwnWindow() public {
        IStakingPool.OracleReport memory first = _loss(1 days, 6e9);
        IStakingPool.OracleReport memory larger = _loss(uint256(LOSS_CONFIRM_SLOTS) * SECONDS_PER_SLOT, 11e9 + 1);
        (bool isHeld, uint64 firstHeld) = _held();
        assertTrue(isHeld);
        assertGt(firstHeld, first.refSlot);
        assertEq(firstHeld, larger.refSlot);
        assertEq(pool.totalAssets(), 100 ether, "nothing applied");

        _loss(uint256(LOSS_CONFIRM_SLOTS) * SECONDS_PER_SLOT, 11e9 + 1);
        (isHeld,) = _held();
        assertFalse(isHeld, "confirmed after its own window");
    }

    /// @dev The bound is measured from the loss that opened the window, so it cannot creep up
    ///      from one replacement to the next.
    function test_loss_windowKeepsItsFirstLoss() public {
        _loss(1 days, 6e9);
        _loss(uint256(FRAME) * SECONDS_PER_SLOT, 11e9); // inside the window: replaces the hold
        IStakingPool.OracleReport memory third = _loss(uint256(FRAME) * SECONDS_PER_SLOT, 12e9);
        (bool isHeld, uint64 firstHeld) = _held();
        assertTrue(isHeld);
        assertEq(firstHeld, third.refSlot);
    }

    /// @dev A window ends with a silence of more than 3 days, like a series.
    function test_loss_afterALongSilenceIsHeldAgain() public {
        _loss(1 days, 6e9);
        uint256 snapshot = vm.snapshotState();
        _loss(3 days, 6e9);
        (bool isHeld,) = _held();
        assertFalse(isHeld, "3 days: still confirms");

        vm.revertToState(snapshot);
        IStakingPool.OracleReport memory r = _loss(3 days + SECONDS_PER_SLOT, 6e9);
        uint64 firstHeld;
        (isHeld, firstHeld) = _held();
        assertTrue(isHeld, "longer: a new hold");
        assertEq(firstHeld, r.refSlot);
    }

    function test_loss_openingLossIsStoredRoundedUpAndCleared() public {
        pool.exposed_setAccountedBalance(4 ether - 1); // totalAssets 100 CMU - 1 wei
        IStakingPool.OracleReport memory r = _loss(1 days, 6e9);
        bytes32 slot = bytes32(uint256(pool.exposed_storageSlot()) + HELD_SLOTS_WORD);
        assertEq(uint256(vm.load(address(pool), slot)) >> 192, 6e9);
        vm.prank(guardian);
        pool.rejectHeldReport();
        assertEq(uint256(vm.load(address(pool), slot)) >> 192, 0);
        assertEq(r.clBalanceGwei, 90e9);
    }

    // ---------------------------------------------------------------------------------------
    // Paused reports
    // ---------------------------------------------------------------------------------------

    function test_pausedReports_blockConfirmForGuardianAndOwner() public {
        IStakingPool.OracleReport memory r = _loss(1 days, 6e9);
        vm.prank(guardian);
        pool.pauseReports();
        address[2] memory callers = [guardian, owner];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IStakingPool.ReportsPaused.selector);
            pool.confirmHeldReport(r);
        }
        assertEq(pool.totalAssets(), 100 ether);

        vm.prank(owner);
        pool.unpauseReports();
        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertEq(pool.totalAssets(), 94 ether);
    }

    function test_pausedReports_rejectStaysOpen() public {
        _loss(1 days, 6e9);
        vm.startPrank(guardian);
        pool.pauseReports();
        pool.rejectHeldReport();
        vm.stopPrank();
        (bool isHeld,) = _held();
        assertFalse(isHeld);
    }
}
