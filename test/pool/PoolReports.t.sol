// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {RevertingSplitter} from "../mocks/SplitterMock.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolReportsTest is PoolFixture {
    bytes32 internal constant MAX_LOSS = keccak256("MAX_LOSS");

    /// @dev 101 CMU: 5 buffered, 96 on the CL.
    function _stakedPool() internal {
        _deposit(alice, 100 ether);
        pool.exposed_moveBufferToCl(96 ether);
    }

    function _maxRise(uint256 pre, uint256 elapsed) internal pure returns (uint256) {
        return (pre * 1500 * Math.min(elapsed, 7 days)) / (10_000 * 365 days);
    }

    function _hash(IStakingPool.OracleReport memory r) internal pure returns (bytes32) {
        return keccak256(abi.encode(r));
    }

    /// @dev A loss of 6 of 101 CMU, above the 5 % bound.
    function _holdLoss() internal returns (IStakingPool.OracleReport memory r) {
        _stakedPool();
        r = _reportAfter(1 days);
        r.clBalanceGwei = 90e9;
        _submit(r);
    }

    // ---------------------------------------------------------------------------------------
    // Structural checks
    // ---------------------------------------------------------------------------------------

    function test_submitReport_onlyOracle() public {
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, alice));
        pool.submitReport(r);
    }

    function test_submitReport_revertsWhenPaused() public {
        pool.exposed_setReportsPaused(true);
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        vm.prank(oracle);
        vm.expectRevert(IStakingPool.ReportsPaused.selector);
        pool.submitReport(r);
    }

    function test_submitReport_revertsOnStaleSlot() public {
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        _submit(r);
        uint64 last = r.refSlot;
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.StaleReport.selector, last, last));
        pool.submitReport(r);
    }

    function test_submitReport_revertsOnFutureSlot() public {
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.refSlot += 1;
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector, keccak256("REF_SLOT_IN_FUTURE"), r.refSlot, r.refSlot - 1
            )
        );
        pool.submitReport(r);
    }

    function test_submitReport_revertsOnProcessedDepositsOutOfRange() public {
        pool.exposed_setDepositedGwei(64e9, 32e9);
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.clProcessedDepositsGwei = 65e9;
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, keccak256("PROCESSED_DEPOSITS"), 65e9, 64e9)
        );
        pool.submitReport(r);
    }

    /// @dev An earlier report counted deposits as processed that still waited in the queue.
    function test_submitReport_correctsProcessedDepositsCountedTooEarly() public {
        _deposit(alice, 99 ether);
        pool.exposed_moveBufferToCl(50 ether);
        pool.exposed_setDepositedGwei(64e9, 64e9);
        uint256 value = pool.totalAssets();
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei -= 32e9;
        r.clProcessedDepositsGwei = 32e9;
        _submit(r);
        assertEq(pool.totalAssets(), value);
        assertFalse(pool.poolSummary().isReportHeld);
    }

    function test_submitReport_revertsWhenElAboveUnaccounted() public {
        vm.deal(address(pool), address(pool).balance + 1 ether);
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.elReceivedWei = 1 ether + 1;
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector, keccak256("EL_RECEIVED"), 1 ether + 1, 1 ether
            )
        );
        pool.submitReport(r);
    }

    // ---------------------------------------------------------------------------------------
    // Accounting and the worked example (spec 5.6)
    // ---------------------------------------------------------------------------------------

    function test_report_workedExample_5_6() public {
        // 400 "shares" of the spec = 400e21 here (1 CMU of seed = 1e21 shares).
        pool.exposed_mint(alice, 400e21 - pool.totalShares());
        vm.deal(address(pool), 100 ether);
        pool.exposed_setAccountedBalance(100 ether);
        pool.exposed_setClBalanceGwei(320e9);
        pool.exposed_setStakedValidators(10);
        pool.exposed_setHighWaterMark(pool.exposed_sharePriceCeil());
        assertEq(pool.totalAssets(), 420 ether);

        IStakingPool.OracleReport memory r = _reportAfter(7 days);
        r.clBalanceGwei = 320.3e9;
        r.elReceivedWei = 0.5 ether;
        vm.deal(address(pool), address(pool).balance + 0.5 ether);
        uint256 supply = pool.totalShares();
        // Spec 4.2: commission × (S + V) / (A + 1 − commission); the mark rounds up, so the
        // implementation may charge a few wei less than this.
        uint256 specShares = Math.mulDiv(0.08 ether, supply + VIRTUAL, 420.8 ether + 1 - 0.08 ether);

        _submit(r);

        assertEq(pool.totalAssets(), 420.8 ether);
        assertApproxEqRel(pool.sharesOf(recipient), specShares, 1e9); // within 1e-9
        assertLe(pool.sharesOf(recipient), specShares);
        assertApproxEqRel(specShares, 0.07606e21, 1e14); // spec: ≈ 0.07606
        assertApproxEqRel(pool.exposed_sharePriceCeil(), 1.0518e15, 1e14); // 1.05180 CMU per 1e21 shares
        assertEq(pool.exposed_lastRefSlot(), r.refSlot);
    }

    function test_report_movesInFlightToCl() public {
        pool.exposed_setDepositedGwei(32e9, 0);
        uint256 before = pool.totalAssets();
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clProcessedDepositsGwei = 32e9;
        r.clBalanceGwei = 32e9;
        _submit(r);
        assertEq(pool.totalAssets(), before);
    }

    // ---------------------------------------------------------------------------------------
    // Rise bound
    // ---------------------------------------------------------------------------------------

    function test_report_elRiseAppliesUpToTheBound() public {
        _stakedPool();
        uint256 pre = pool.totalAssets();
        vm.deal(address(pool), address(pool).balance + 1 ether);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.elReceivedWei = 1 ether;
        uint256 limit = _maxRise(pre, 1 days);
        uint256 accountedBefore = pool.exposed_accountedBalance();
        pool.exposed_setCommissionBps(0); // commission is tested separately

        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ReportApplied(
            r.refSlot, r.clBalanceGwei, int256(limit), 0, 1 ether - limit, pre + limit, pool.totalShares()
        );
        _submit(r);

        assertEq(pool.exposed_accountedBalance(), accountedBefore + 1 ether, "all the cash is usable");
        assertEq(pool.poolSummary().unrecognisedAssets, 1 ether - limit);

        // The next report recognises more of it, although it brings no new CMU.
        uint256 limit2 = _maxRise(pool.totalAssets(), 1 days);
        _submit(_reportAfter(1 days));
        assertEq(pool.totalAssets(), pre + limit + limit2);
        assertEq(pool.poolSummary().unrecognisedAssets, 1 ether - limit - limit2);
    }

    /// @dev Anyone can top up a validator: the pool keeps finalizing and taking deposits.
    function test_report_clRiseAppliesUpToTheBound() public {
        _stakedPool();
        uint256 shares = pool.sharesOf(alice);
        vm.prank(alice);
        uint256 ticket = pool.requestWithdraw(shares / 100);
        uint256 pre = pool.totalAssets();
        uint256 limit = _maxRise(pre - pool.exposed_pendingWithdrawalAssets(), 1 days); // the free shares, more than the stake
        pool.exposed_setCommissionBps(0);

        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei += 5e9;
        r.finalizeUpToRequestId = ticket;
        _submit(r);

        (bytes32 heldHash,,,) = pool.heldReport();
        assertEq(heldHash, bytes32(0));
        assertEq(uint8(pool.getWithdrawalRequest(ticket).status), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertEq(pool.totalAssets() + pool.exposed_reservedAssets(), pre + limit);
        assertEq(pool.poolSummary().unrecognisedAssets, 5 ether - limit);
        assertEq(pool.exposed_clBalanceGwei(), r.clBalanceGwei);
        _deposit(bob, 1 ether);
    }

    /// @dev Exit cash that arrives together with a top-up is spendable at once.
    function test_report_topUpDoesNotHoldBackExitCash() public {
        _stakedPool();
        uint256 shares = pool.convertToShares(36 ether);
        vm.prank(alice);
        uint256 ticket = pool.requestWithdraw(shares);
        vm.deal(address(pool), address(pool).balance + 32 ether);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = 96e9 - 32e9 + 5e9; // one validator swept, another topped up
        r.elReceivedWei = 32 ether;
        r.finalizeUpToRequestId = ticket;
        _submit(r);
        assertEq(uint8(pool.getWithdrawalRequest(ticket).status), uint8(IStakingPool.WithdrawalStatus.Finalized));
    }

    function test_report_lossUsesUpUnrecognisedValueFirst() public {
        _stakedPool();
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = 106e9; // +10
        _submit(r);
        uint256 pre = pool.totalAssets();
        uint256 left = pool.poolSummary().unrecognisedAssets;

        r = _reportAfter(1 days);
        r.clBalanceGwei = 98e9; // -8: covered
        _submit(r);
        uint256 limit = _maxRise(pre, 1 days);
        assertEq(pool.totalAssets(), pre + limit);
        assertEq(pool.poolSummary().unrecognisedAssets, left - 8 ether - limit);

        pre = pool.totalAssets();
        left = pool.poolSummary().unrecognisedAssets;
        r = _reportAfter(1 days);
        r.clBalanceGwei = 93e9; // -5: more than what is left
        _submit(r);
        assertEq(pool.totalAssets(), pre + left - 5 ether);
        assertEq(pool.poolSummary().unrecognisedAssets, 0);
    }

    /// @dev Full rewards with 64 validators are about 732 % a year (64 / sqrt(stake in gwei) per
    ///      epoch): one frame of them fits the devnet bound, and does not fit 100 % a year.
    function test_report_smallNetworkRewardsFitTheDevnetBound() public {
        _stakedPool();
        IStakingPool.OracleReport memory r = _baseReport();
        uint64 perFrame = uint64(uint256(96e9) * 64 * 225 / Math.sqrt(64 * 32e9));
        vm.startPrank(owner);
        pool.setParameter(keccak256("MAX_REWARD_APR_BPS"), 10_000);
        r = _reportAfter(12 hours);
        r.clBalanceGwei += perFrame;
        vm.stopPrank();
        _submit(r);
        assertGt(pool.poolSummary().unrecognisedAssets, 0);

        vm.prank(owner);
        pool.setParameter(keccak256("MAX_REWARD_APR_BPS"), 106_000);
        _submit(_reportAfter(12 hours)); // catches up
        assertEq(pool.poolSummary().unrecognisedAssets, 0);
        uint256 pre = pool.totalAssets();
        r = _reportAfter(12 hours);
        r.clBalanceGwei += perFrame;
        _submit(r);
        assertEq(pool.poolSummary().unrecognisedAssets, 0);
        assertEq(pool.totalAssets(), pre + uint256(perFrame) * 1e9);
    }

    /// @dev Every holder leaves while the unrecognised value is many times totalAssets. Only the
    ///      dead shares stay; the pool must keep working for whoever comes next.
    function testFuzz_everyoneLeavesWithLargeUnrecognisedValue(uint256 topUpGwei, uint256 lossBps, bool isSwept)
        public
    {
        topUpGwei = bound(topUpGwei, 200e9, 1_000_000e9);
        _stakedPool();
        _deposit(bob, 50 ether);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei += uint64(topUpGwei);
        _submit(r);
        assertGt(pool.poolSummary().unrecognisedAssets, pool.totalAssets(), "large");

        address[3] memory holders = [alice, bob, recipient];
        uint256[3] memory tickets;
        for (uint256 i; i < holders.length; ++i) {
            uint256 shares = pool.sharesOf(holders[i]);
            vm.prank(holders[i]);
            tickets[i] = pool.requestWithdraw(shares);
        }
        // The validators exit: all of the balance, or just enough for the tickets, is swept.
        uint64 cl = pool.exposed_clBalanceGwei();
        uint64 swept = isSwept ? cl : uint64(200e9);
        vm.deal(address(pool), address(pool).balance + uint256(swept) * 1e9);
        r = _reportAfter(1 days);
        (r.clBalanceGwei, r.elReceivedWei) = (cl - swept, uint256(swept) * 1e9);
        r.finalizeUpToRequestId = tickets[2];
        _submit(r);
        _assertTerms();
        assertLt(pool.totalAssets(), 2 ether, "only the dead shares' value is left");

        bytes memory splitterCode = recipient.code;
        vm.etch(recipient, ""); // the mock splitter cannot receive CMU, the real one can
        for (uint256 i; i < holders.length; ++i) {
            uint256 before = holders[i].balance;
            vm.prank(holders[i]);
            pool.claim(tickets[i]);
            assertEq(holders[i].balance - before, pool.getWithdrawalRequest(tickets[i]).assets);
        }
        vm.etch(recipient, splitterCode);
        _assertTerms();

        // A newcomer gets a fair price, reports go on, also with a loss, and they can leave.
        uint256 newShares = _deposit(bob, 10 ether);
        assertApproxEqAbs(pool.convertToAssets(newShares), 10 ether, 1e6);
        r = _reportAfter(1 days);
        r.clBalanceGwei -= uint64(uint256(r.clBalanceGwei) * bound(lossBps, 0, 9000) / 10_000);
        _submit(r);
        _assertTerms();
        vm.prank(bob);
        uint256 last = pool.requestWithdraw(newShares);
        r = _reportAfter(1 days);
        r.finalizeUpToRequestId = last;
        _submit(r);
        vm.prank(bob);
        pool.claim(last);
        _assertTerms();
    }

    /// @dev totalAssets reverts if it underflows; nothing is in flight in this fixture.
    function _assertTerms() internal view {
        IStakingPool.PoolSummary memory s = pool.poolSummary();
        assertEq(s.totalAssets + s.unrecognisedAssets, s.bufferedAssets + uint256(s.clBalanceGwei) * 1e9);
        assertGt(s.totalAssets, 0);
        assertFalse(s.isReportHeld);
    }

    function test_report_heldLossKeepsUnrecognisedValueUntilApplied() public {
        _stakedPool();
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = 98e9; // +2
        _submit(r);
        uint256 pre = pool.totalAssets();
        uint256 left = pool.poolSummary().unrecognisedAssets;
        r = _reportAfter(1 days);
        r.clBalanceGwei = 88e9; // -10
        _submit(r);
        assertEq(pool.poolSummary().unrecognisedAssets, left);
        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertEq(pool.totalAssets(), pre + left - 10 ether);
        assertEq(pool.poolSummary().unrecognisedAssets, 0);
    }

    // ---------------------------------------------------------------------------------------
    // Loss bound and held reports
    // ---------------------------------------------------------------------------------------

    function test_report_lossHeldThenConfirmedAfterWindow() public {
        _stakedPool();
        uint256 pre = pool.totalAssets();
        IStakingPool.OracleReport memory first = _reportAfter(1 days);
        first.clBalanceGwei = 90e9; // 6 CMU of 101 lost: above 5 %
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ReportHeld(first.refSlot, _hash(first), MAX_LOSS, 6 ether, (pre * 500) / 10_000);
        _submit(first);

        // One slot before the window ends, a second loss report only replaces the hold.
        vm.warp(block.timestamp + (14_400 - 1) * SECONDS_PER_SLOT);
        IStakingPool.OracleReport memory second = _baseReport();
        second.clBalanceGwei = 90e9;
        _submit(second);
        (bytes32 heldHash, uint64 heldSlot, uint64 firstHeld,) = pool.heldReport();
        assertEq(heldHash, _hash(second));
        assertEq(heldSlot, second.refSlot);
        assertEq(firstHeld, first.refSlot, "window counts from the first held slot");

        // The replacement starts a new frame (spec 5.3): nothing moves the value until it ends.
        vm.warp(block.timestamp + SECONDS_PER_SLOT);
        IStakingPool.OracleReport memory early = _baseReport();
        early.clBalanceGwei = 90e9;
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, second.refSlot));
        pool.submitReport(early);

        // One frame after the replacement: 21 599 slots after the first held loss, only 7 200
        // after the second, so it confirms only because the window counts from the first.
        vm.warp(block.timestamp + (7200 - 1) * SECONDS_PER_SLOT);
        IStakingPool.OracleReport memory third = _baseReport();
        third.clBalanceGwei = 90e9;
        vm.expectEmit(true, true, false, false, address(pool));
        emit IStakingPool.HeldReportConfirmed(third.refSlot, oracle);
        _submit(third);

        (heldHash,,,) = pool.heldReport();
        assertEq(heldHash, bytes32(0));
        assertEq(pool.totalAssets(), pre - 6 ether);
    }

    function test_report_newerPassingReportClearsHold() public {
        _holdLoss();
        // One frame later: within a frame of the hold only continuations are allowed (spec 5.3).
        IStakingPool.OracleReport memory r = _reportAfter(12 hours);
        _submit(r);
        (bytes32 heldHash,,,) = pool.heldReport();
        assertEq(heldHash, bytes32(0));
        assertEq(pool.exposed_lastRefSlot(), r.refSlot);
    }

    function test_submitReport_revertsAtOrBelowHeldRefSlot() public {
        IStakingPool.OracleReport memory held = _holdLoss();
        IStakingPool.OracleReport memory again = _baseReport();
        assertEq(again.refSlot, held.refSlot);
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.StaleReport.selector, held.refSlot, held.refSlot));
        pool.submitReport(again);
    }

    function test_confirmHeldReport_byGuardian() public {
        IStakingPool.OracleReport memory r = _holdLoss();
        vm.expectEmit(true, true, false, false, address(pool));
        emit IStakingPool.HeldReportConfirmed(r.refSlot, guardian);
        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertEq(pool.exposed_clBalanceGwei(), r.clBalanceGwei);
        assertEq(pool.exposed_lastRefSlot(), r.refSlot);
        (bytes32 heldHash,,,) = pool.heldReport();
        assertEq(heldHash, bytes32(0));
    }

    function test_confirmHeldReport_byOwner() public {
        IStakingPool.OracleReport memory r = _holdLoss();
        vm.prank(owner);
        pool.confirmHeldReport(r);
        assertEq(pool.exposed_clBalanceGwei(), r.clBalanceGwei);
    }

    function test_confirmHeldReport_hashMismatch() public {
        IStakingPool.OracleReport memory r = _holdLoss();
        bytes32 held = _hash(r);
        r.clBalanceGwei += 1;
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.HeldReportMismatch.selector, held, _hash(r)));
        pool.confirmHeldReport(r);
    }

    function test_confirmAndReject_withoutHoldRevert() public {
        IStakingPool.OracleReport memory r = _baseReport();
        vm.startPrank(guardian);
        vm.expectRevert(IStakingPool.NoHeldReport.selector);
        pool.confirmHeldReport(r);
        vm.expectRevert(IStakingPool.NoHeldReport.selector);
        pool.rejectHeldReport();
        vm.stopPrank();
    }

    function test_rejectHeldReport_clears() public {
        IStakingPool.OracleReport memory r = _holdLoss();
        vm.expectEmit(true, true, false, false, address(pool));
        emit IStakingPool.HeldReportRejected(r.refSlot, guardian);
        vm.prank(guardian);
        pool.rejectHeldReport();
        (bytes32 heldHash,,,) = pool.heldReport();
        assertEq(heldHash, bytes32(0));
        _submit(_reportAfter(12 hours));
        _deposit(bob, 1 ether); // deposits work again after a value report (LossSeries.t.sol)
    }

    function test_held_byOthers_unauthorized() public {
        IStakingPool.OracleReport memory r = _holdLoss();
        vm.startPrank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, oracle));
        pool.confirmHeldReport(r);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, oracle));
        pool.rejectHeldReport();
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------
    // Commission and the high-water mark (D14, spec 9.1)
    // ---------------------------------------------------------------------------------------

    function _longGapDefaults() internal pure returns (PoolDefaults memory d) {
        d = _defaults();
        d.maxReportGap = 365 days;
    }

    function test_commission_onlyAboveHighWaterMark() public {
        _stakedPool();
        pool.exposed_setParams(_longGapDefaults());
        uint256 markBefore = pool.highWaterMark();

        IStakingPool.OracleReport memory loss = _reportAfter(1 days);
        loss.clBalanceGwei = 92e9; // −4 CMU, within the 5 % bound
        _submit(loss);
        assertEq(pool.highWaterMark(), markBefore, "a loss leaves the mark");

        IStakingPool.OracleReport memory recovery = _reportAfter(200 days);
        recovery.clBalanceGwei = 96e9; // +4 CMU: back to the mark, no commission
        _submit(recovery);
        assertEq(splitter.calls(), 0);
        assertEq(pool.sharesOf(recipient), 0);

        IStakingPool.OracleReport memory gain = _reportAfter(100 days);
        gain.clBalanceGwei = 97e9; // +1 CMU above the mark
        _submit(gain);
        uint256 commissionValue = pool.convertToAssets(pool.sharesOf(recipient));
        assertApproxEqAbs(commissionValue, 0.1 ether, 1e6, "10 % of the 1 CMU above the mark");
        assertGt(pool.highWaterMark(), markBefore);
    }

    function test_commission_callsSplitterWithCurrentOperator() public {
        _stakedPool();
        IStakingPool.OracleReport memory r = _reportAfter(7 days);
        r.clBalanceGwei += 0.1e9;
        _submit(r);
        assertEq(splitter.calls(), 1);
        assertEq(splitter.lastPool(), address(pool));
        assertEq(splitter.lastOperator(), operator);
        assertEq(splitter.lastShares(), pool.sharesOf(recipient));
        assertGt(splitter.lastShares(), 0);
    }

    /// @dev The splitter hook is the report's last step (checks-effects-interactions): when it
    ///      runs, the high-water mark is already raised.
    function test_commission_splitterHookRunsAfterAllState() public {
        _stakedPool();
        uint256 markBefore = pool.highWaterMark();
        IStakingPool.OracleReport memory r = _reportAfter(7 days);
        r.clBalanceGwei += 0.1e9;
        _submit(r);
        assertGt(pool.highWaterMark(), markBefore);
        assertEq(splitter.lastSeenHighWaterMark(), pool.highWaterMark());
    }

    function test_revertingRecipient_onlyBlocksMintingReports() public {
        _stakedPool();
        pool.exposed_setCommissionRecipient(address(new RevertingSplitter()));

        _submit(_reportAfter(1 days)); // no rewards, no commission: applies

        IStakingPool.OracleReport memory gain = _reportAfter(7 days);
        gain.clBalanceGwei = 96.2e9;
        vm.prank(oracle);
        vm.expectRevert(RevertingSplitter.HookFailed.selector);
        pool.submitReport(gain);
    }

    /// @dev Spec 5.3 and review focus 5: rewards that only rebuild the price up to the mark mint
    ///      no commission, so the splitter hook is not called and a reverting splitter cannot
    ///      block the report.
    function test_revertingRecipient_appliesPositiveReportBelowMark() public {
        _stakedPool();
        pool.exposed_setParams(_longGapDefaults());
        IStakingPool.OracleReport memory loss = _reportAfter(1 days);
        loss.clBalanceGwei = 92e9; // −4 CMU, within the 5 % bound
        _submit(loss);
        uint256 mark = pool.highWaterMark();
        address reverting = address(new RevertingSplitter());
        pool.exposed_setCommissionRecipient(reverting);

        IStakingPool.OracleReport memory recovery = _reportAfter(100 days);
        recovery.clBalanceGwei = 94e9; // +2 CMU: positive, still below the mark
        _submit(recovery);

        assertEq(pool.exposed_lastRefSlot(), recovery.refSlot, "the report applied");
        assertEq(pool.exposed_clBalanceGwei(), 94e9);
        assertEq(pool.sharesOf(reverting), 0, "no commission below the mark");
        assertEq(pool.highWaterMark(), mark);
        assertLt(pool.exposed_sharePriceCeil(), mark);
    }

    /// @dev A waiting ticket stops earning; finalizing it hands its rewards to the other shares.
    ///      That higher price is a peak like any other: climbing back to it is free.
    function test_highWaterMark_includesThePriceAfterFinalization() public {
        _stakedPool();
        pool.exposed_setParams(_longGapDefaults());
        uint256 half = pool.sharesOf(alice) / 2;
        vm.prank(alice);
        uint256 id = pool.requestWithdraw(half);

        IStakingPool.OracleReport memory r = _reportAfter(100 days);
        r.clBalanceGwei = 40e9; // an exit pays 58 CMU into the pool, 2 of them rewards
        r.elReceivedWei = 58 ether;
        vm.deal(address(pool), address(pool).balance + 58 ether);
        r.finalizeUpToRequestId = id;
        _submit(r);
        assertEq(pool.lastFinalizedRequestId(), id);
        uint256 peak = pool.exposed_sharePriceCeil();
        assertEq(pool.highWaterMark(), peak);

        r = _reportAfter(1 days);
        r.clBalanceGwei = 38.5e9;
        _submit(r);
        uint256 before = pool.sharesOf(recipient);
        r = _reportAfter(100 days);
        r.clBalanceGwei = 39.9e9; // still below the peak
        _submit(r);
        assertLt(pool.exposed_sharePriceCeil(), peak);
        assertEq(pool.sharesOf(recipient), before, "no commission below the peak");
    }

    // ---------------------------------------------------------------------------------------
    // Finalization through reports
    // ---------------------------------------------------------------------------------------

    function test_report_finalizesUpToRequestIdOnly() public {
        uint256 shares = _deposit(alice, 9 ether);
        vm.startPrank(alice);
        uint256 a = pool.requestWithdraw(shares / 3);
        uint256 b = pool.requestWithdraw(shares / 3);
        uint256 c = pool.requestWithdraw(shares / 3);
        vm.stopPrank();

        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.finalizeUpToRequestId = b;
        _submit(r);

        assertEq(pool.lastFinalizedRequestId(), b);
        assertEq(uint8(pool.getWithdrawalRequest(a).status), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertEq(uint8(pool.getWithdrawalRequest(c).status), uint8(IStakingPool.WithdrawalStatus.Pending));
    }

    function test_report_lossLowersPendingTickets() public {
        _stakedPool();
        pool.exposed_setCommissionBps(0);
        uint256 shares = pool.sharesOf(alice);
        vm.prank(alice);
        uint256 id = pool.requestWithdraw(shares / 50);
        uint256 maxAssets = pool.getWithdrawalRequest(id).maxAssets;

        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = 92e9;
        r.finalizeUpToRequestId = id;
        _submit(r);

        assertLt(pool.getWithdrawalRequest(id).assets, maxAssets);
    }
}
