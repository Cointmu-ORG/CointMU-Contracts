// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {RejectingReceiver} from "../mocks/RejectingReceiver.sol";
import {ReentrantClaimer} from "../mocks/ReentrantClaimer.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolWithdrawalsTest is PoolFixture {
    function _request(address account, uint256 shares) internal returns (uint256 id) {
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    function test_requestWithdraw_escrowsSharesAndFixesMaxAssets() public {
        uint256 shares = _deposit(alice, 10 ether);
        vm.warp(block.timestamp + 7 days); // past the early-exit window (EarlyExit.t.sol)
        pool.exposed_setClBalanceGwei(3e9); // price above 1 so maxAssets rounds
        uint256 part = shares / 3;
        uint256 expectedMax = (part * (pool.totalAssets() + 1)) / (pool.totalShares() + VIRTUAL);
        uint256 expectedBasisCut = (10 ether * part) / shares;
        uint256 supply = pool.totalShares();

        vm.expectEmit(true, true, false, true, address(pool));
        emit IStakingPool.WithdrawalRequested(1, alice, part, expectedMax);
        uint256 id = _request(alice, part);

        assertEq(id, 1);
        assertEq(pool.nextRequestId(), 2);
        assertEq(pool.sharesOf(alice), shares - part);
        assertEq(pool.exposed_escrowedShares(alice), part);
        assertEq(pool.totalShares(), supply, "escrowed shares stay in totalShares");
        assertEq(pool.exposed_costBasis(alice), 10 ether - expectedBasisCut);
        assertEq(pool.exposed_pendingWithdrawalAssets(), expectedMax);

        IStakingPool.WithdrawalRequest memory r = pool.getWithdrawalRequest(id);
        assertEq(r.owner, alice);
        assertEq(uint8(r.status), uint8(IStakingPool.WithdrawalStatus.Pending));
        assertEq(r.shares, part);
        assertEq(r.maxAssets, expectedMax);
        assertEq(r.assets, 0);
        assertEq(r.cumulativeMaxAssets, expectedMax);
        assertEq(r.requestedAt, block.timestamp);

        uint256 id2 = _request(alice, part);
        assertEq(pool.getWithdrawalRequest(id2).cumulativeMaxAssets, 2 * expectedMax);
    }

    function test_requestWithdraw_revertsOnZeroShares() public {
        vm.prank(alice);
        vm.expectRevert(IStakingPool.ZeroAmount.selector);
        pool.requestWithdraw(0);
    }

    function test_requestWithdraw_revertsWhenWorthZeroWei() public {
        _deposit(alice, 1 ether);
        // At about 1e-3 wei per share, 999 shares are worth 0 wei.
        vm.prank(alice);
        vm.expectRevert(IStakingPool.ZeroAmount.selector);
        pool.requestWithdraw(999);
    }

    function test_requestWithdraw_revertsBelowTheMinimum() public {
        _deposit(alice, 10 ether);
        uint256 shares = pool.convertToShares(0.1 ether) - VIRTUAL;
        uint256 value = pool.convertToAssets(shares);
        assertLt(value, 0.1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.WithdrawalTooSmall.selector, value, 0.1 ether));
        pool.requestWithdraw(shares);
    }

    function test_requestWithdraw_acceptsExactlyTheMinimum() public {
        _deposit(alice, 10 ether);
        uint256 id = _request(alice, pool.convertToShares(0.1 ether));
        assertEq(pool.getWithdrawalRequest(id).maxAssets, 0.1 ether);
    }

    /// @dev Whatever is left can always leave, also below the minimum.
    function test_requestWithdraw_fullBalanceHasNoMinimum() public {
        uint256 shares = _deposit(alice, 1 ether);
        uint256 rest = pool.convertToShares(0.05 ether);
        _request(alice, shares - rest);
        uint256 id = _request(alice, rest);
        assertApproxEqAbs(pool.getWithdrawalRequest(id).maxAssets, 0.05 ether, 2);
        assertEq(pool.sharesOf(alice), 0);
    }

    function test_requestWithdraw_revertsAboveFreeShares() public {
        uint256 shares = _deposit(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InsufficientShares.selector, shares, shares + 1));
        pool.requestWithdraw(shares + 1);
    }

    function test_requestWithdraw_and_claim_workWhilePaused() public {
        uint256 shares = _deposit(alice, 2 ether);
        pool.exposed_setDepositsPaused(true);
        pool.exposed_setReportsPaused(true);

        uint256 id = _request(alice, shares);
        pool.exposed_finalizeUpTo(id);
        uint256 balanceBefore = alice.balance;
        vm.prank(alice);
        uint256 paid = pool.claim(id);

        assertEq(alice.balance, balanceBefore + paid);
        assertGt(paid, 0);
    }

    function test_finalize_burnsSharesAndReserves() public {
        uint256 shares = _deposit(alice, 4 ether);
        uint256 id = _request(alice, shares);
        uint256 maxAssets = pool.getWithdrawalRequest(id).maxAssets;
        uint256 supply = pool.totalShares();
        uint256 assetsBefore = pool.totalAssets();

        vm.expectEmit(true, true, false, true, address(pool));
        emit IStakingPool.WithdrawalFinalized(id, alice, maxAssets);
        pool.exposed_finalizeUpTo(id);

        IStakingPool.WithdrawalRequest memory r = pool.getWithdrawalRequest(id);
        assertEq(uint8(r.status), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertEq(r.assets, maxAssets);
        assertEq(r.finalizedAt, block.timestamp);
        assertEq(pool.totalShares(), supply - shares);
        assertEq(pool.exposed_escrowedShares(alice), 0);
        assertEq(pool.exposed_reservedAssets(), maxAssets);
        assertEq(pool.exposed_pendingWithdrawalAssets(), 0);
        assertEq(pool.totalAssets(), assetsBefore - maxAssets);
        assertEq(pool.lastFinalizedRequestId(), id);
        assertEq(pool.lastFinalizedCumulativeMaxAssets(), r.cumulativeMaxAssets);
    }

    function test_finalize_fifoStopsAtFirstUncovered() public {
        uint256 aliceShares = _deposit(alice, 4 ether);
        uint256 bobShares = _deposit(bob, 4 ether);
        uint256 first = _request(alice, aliceShares);
        uint256 second = _request(bob, bobShares);
        // Stake all but 5 CMU: the buffer covers the first ticket only.
        pool.exposed_moveBufferToCl(4 ether);

        pool.exposed_finalizeUpTo(second);

        assertEq(pool.lastFinalizedRequestId(), first);
        assertEq(uint8(pool.getWithdrawalRequest(second).status), uint8(IStakingPool.WithdrawalStatus.Pending));
    }

    function test_finalize_takesLowerOfRequestAndNow() public {
        uint256 aliceShares = _deposit(alice, 10 ether);
        uint256 bobShares = _deposit(bob, 10 ether);
        uint256 lossTicket = _request(alice, aliceShares);
        uint256 lossMax = pool.getWithdrawalRequest(lossTicket).maxAssets;
        pool.exposed_moveBufferToCl(10 ether);
        pool.exposed_setClBalanceGwei(5e9); // 5 CMU of the 10 CMU staked is lost

        pool.exposed_finalizeUpTo(lossTicket);
        assertLt(pool.getWithdrawalRequest(lossTicket).assets, lossMax, "a loss lowers the ticket");

        uint256 gainTicket = _request(bob, bobShares);
        uint256 gainMax = pool.getWithdrawalRequest(gainTicket).maxAssets;
        vm.deal(guardian, 10 ether);
        _deposit(guardian, 10 ether); // liquidity for the second ticket
        pool.exposed_setClBalanceGwei(50e9); // a gain after the request
        pool.exposed_finalizeUpTo(gainTicket);
        assertEq(pool.getWithdrawalRequest(gainTicket).assets, gainMax, "a gain never raises the ticket");
    }

    function test_claim_paysOwnerOnly() public {
        uint256 shares = _deposit(alice, 1 ether);
        uint256 id = _request(alice, shares);
        pool.exposed_finalizeUpTo(id);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.NotRequestOwner.selector, id, bob));
        pool.claim(id);
    }

    function test_claim_paysAndClears() public {
        uint256 shares = _deposit(alice, 3 ether);
        uint256 id = _request(alice, shares);
        pool.exposed_finalizeUpTo(id);
        uint256 assets = pool.getWithdrawalRequest(id).assets;
        uint256 aliceBefore = alice.balance;

        vm.expectEmit(true, true, false, true, address(pool));
        emit IStakingPool.WithdrawalClaimed(id, alice, assets);
        vm.prank(alice);
        assertEq(pool.claim(id), assets);

        assertEq(alice.balance, aliceBefore + assets);
        assertEq(pool.exposed_reservedAssets(), 0);
        assertEq(uint8(pool.getWithdrawalRequest(id).status), uint8(IStakingPool.WithdrawalStatus.Claimed));
        assertEq(address(pool).balance, pool.exposed_accountedBalance());
    }

    function test_claim_revertsWhenPending() public {
        uint256 shares = _deposit(alice, 1 ether);
        uint256 id = _request(alice, shares);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidRequestStatus.selector, id, IStakingPool.WithdrawalStatus.Pending
            )
        );
        pool.claim(id);
    }

    function test_claim_revertsUnknown() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.UnknownRequest.selector, 7));
        pool.claim(7);
    }

    function test_claim_twiceReverts() public {
        uint256 shares = _deposit(alice, 1 ether);
        uint256 id = _request(alice, shares);
        pool.exposed_finalizeUpTo(id);
        vm.startPrank(alice);
        pool.claim(id);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidRequestStatus.selector, id, IStakingPool.WithdrawalStatus.Claimed
            )
        );
        pool.claim(id);
        vm.stopPrank();
    }

    function test_claim_rejectingReceiverRevertsAndKeepsTicket() public {
        RejectingReceiver user = new RejectingReceiver(pool);
        uint256 shares = user.deposit{value: 2 ether}();
        uint256 id = user.requestWithdraw(shares);
        pool.exposed_finalizeUpTo(id);
        uint256 assets = pool.getWithdrawalRequest(id).assets;
        uint256 reservedBefore = pool.exposed_reservedAssets();

        vm.expectRevert(abi.encodeWithSelector(IStakingPool.TransferFailed.selector, address(user), assets));
        user.claim(id);

        assertEq(uint8(pool.getWithdrawalRequest(id).status), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertEq(pool.exposed_reservedAssets(), reservedBefore);
    }

    function test_claim_reentrancyBlocked() public {
        ReentrantClaimer user = new ReentrantClaimer(pool);
        uint256 shares = user.deposit{value: 2 ether}();
        uint256 id = user.requestWithdraw(shares);
        pool.exposed_finalizeUpTo(id);
        uint256 assets = pool.getWithdrawalRequest(id).assets;

        user.claim();

        bytes memory lock = abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(user.claimRevertData(), lock);
        assertEq(user.depositRevertData(), lock);
        assertEq(user.received(), assets, "paid exactly once");
    }

    function test_withdrawalRequestIdsOf_newestFirstPaginated() public {
        uint256 shares = _deposit(alice, 5 ether);
        for (uint256 i; i < 5; ++i) {
            _request(alice, shares / 5);
        }
        (uint256[] memory ids, uint256 total) = pool.withdrawalRequestIdsOf(alice, 1, 2);
        assertEq(total, 5);
        assertEq(ids.length, 2);
        assertEq(ids[0], 4);
        assertEq(ids[1], 3);

        (ids,) = pool.withdrawalRequestIdsOf(alice, 4, 10);
        assertEq(ids.length, 1);
        assertEq(ids[0], 1);
        (ids,) = pool.withdrawalRequestIdsOf(alice, 9, 10);
        assertEq(ids.length, 0);

        vm.expectRevert(abi.encodeWithSelector(IStakingPool.PageLimitTooLarge.selector, 101, 100));
        pool.withdrawalRequestIdsOf(alice, 0, 101);
    }

    function test_lastUserLeaves_nextDepositFair() public {
        uint256 shares = _deposit(alice, 10 ether);
        uint256 id = _request(alice, shares);
        pool.exposed_finalizeUpTo(id);
        vm.prank(alice);
        pool.claim(id);
        assertEq(pool.totalShares(), pool.deadShares(), "only dead shares remain");

        uint256 bobShares = _deposit(bob, 1 ether);
        assertGe(pool.convertToAssets(bobShares), 1 ether - 1);
    }
}
