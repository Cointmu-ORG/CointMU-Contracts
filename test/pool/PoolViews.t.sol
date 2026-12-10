// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolViewsTest is PoolFixture {
    uint256 internal reportTime;

    /// @dev deposit → predeposit → confirm → stake → request → report (finalize #1) → request.
    function setUp() public override {
        super.setUp();
        _deposit(alice, 100 ether);
        _deposit(bob, 50 ether);

        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 0);
        vm.startPrank(operator);
        pool.addValidators(pubkeys, signatures);
        pool.predeposit(_one(0));
        vm.stopPrank();

        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.clBalanceGwei = 1e9;
        r.clProcessedDepositsGwei = 1e9;
        r.confirmedValidatorIds = _one(0);
        _submit(r);
        vm.prank(operator);
        pool.stake(_one(0));

        uint256 firstShares = pool.convertToShares(10 ether);
        vm.prank(alice);
        pool.requestWithdraw(firstShares);

        r = _reportAfter(1 days);
        r.clBalanceGwei = 32e9 + 1e7;
        r.clProcessedDepositsGwei = 32e9;
        r.finalizeUpToRequestId = 1;
        _submit(r);
        reportTime = block.timestamp;

        uint256 secondShares = pool.convertToShares(5 ether);
        vm.prank(alice);
        pool.requestWithdraw(secondShares);
    }

    function test_poolSummary_fieldByField() public view {
        IStakingPool.PoolSummary memory s = pool.poolSummary();
        assertEq(s.name, "Test pool");
        assertEq(s.operator, operator);
        assertEq(s.commissionBps, COMMISSION_BPS);
        assertEq(s.pendingCommissionBps, 0);
        assertEq(s.pendingCommissionEta, 0);
        assertEq(s.totalAssets, pool.totalAssets());
        assertEq(s.totalShares, pool.totalShares());
        assertEq(s.minDeposit, MIN_DEPOSIT);
        assertEq(s.bufferedAssets, pool.exposed_bufferedAssets());
        assertEq(s.reservedAssets, pool.exposed_reservedAssets());
        assertEq(s.reservedAssets, pool.getWithdrawalRequest(1).assets);
        assertEq(s.pendingWithdrawalAssets, pool.getWithdrawalRequest(2).maxAssets);
        assertEq(s.clBalanceGwei, 32e9 + 1e7);
        assertEq(s.stakedValidators, 1);
        assertEq(s.pendingValidators, 0);
        assertEq(s.exitingValidators, 0);
        assertEq(s.lastReportRefSlot, pool.exposed_lastRefSlot());
        assertEq(s.lastReportTimestamp, reportTime);
        assertFalse(s.depositsPaused);
        assertFalse(s.reportsPaused);
        assertFalse(s.isReportHeld);
        assertEq(s.totalAssets, s.bufferedAssets + uint256(s.clBalanceGwei) * 1e9, "no deposit in flight");
    }

    function test_poolSummary_flagsAndPendingCommission() public {
        vm.prank(operator);
        pool.proposeCommission(1500);
        vm.prank(guardian);
        pool.pauseDeposits();
        vm.prank(guardian);
        pool.pauseReports();
        pool.exposed_setHeld(keccak256("held"), 3);

        IStakingPool.PoolSummary memory s = pool.poolSummary();
        assertEq(s.pendingCommissionBps, 1500);
        assertEq(s.pendingCommissionEta, block.timestamp + 7 days);
        assertTrue(s.depositsPaused);
        assertTrue(s.reportsPaused);
        assertTrue(s.isReportHeld);
    }

    function test_positionOf_fieldByField() public view {
        IStakingPool.Position memory p = pool.positionOf(alice);
        assertEq(p.shares, pool.sharesOf(alice));
        assertEq(p.assets, pool.convertToAssets(p.shares));
        assertEq(p.costBasis, pool.exposed_costBasis(alice));
        assertEq(p.pendingWithdrawalShares, pool.getWithdrawalRequest(2).shares);
        assertEq(p.claimableAssets, pool.getWithdrawalRequest(1).assets);
        assertGt(p.claimableAssets, 0);

        IStakingPool.Position memory b = pool.positionOf(bob);
        assertEq(b.costBasis, 50 ether);
        assertEq(b.pendingWithdrawalShares, 0);
        assertEq(b.claimableAssets, 0);
    }

    function test_positionOf_claimedTicketNoLongerClaimable() public {
        vm.prank(alice);
        pool.claim(1);
        assertEq(pool.positionOf(alice).claimableAssets, 0);
    }

    function test_roleAndFlagGetters() public view {
        assertEq(pool.name(), "Test pool");
        assertEq(pool.owner(), owner);
        assertEq(pool.operator(), operator);
        assertEq(pool.oracle(), oracle);
        assertEq(pool.guardian(), guardian);
        assertEq(pool.commissionRecipient(), recipient);
        assertEq(pool.registry(), registry);
        assertEq(pool.commissionBps(), COMMISSION_BPS);
        assertEq(pool.maxCommissionBps(), 2000);
        assertEq(pool.commissionTimelock(), 7 days);
        assertFalse(pool.depositsPaused());
        assertFalse(pool.reportsPaused());
    }
}
