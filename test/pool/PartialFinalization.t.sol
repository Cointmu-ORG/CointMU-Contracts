// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 6.1: the first ticket the buffer does not cover gets a part and waits for the rest.
contract PartialFinalizationTest is PoolFixture {
    uint256 internal first;
    uint256 internal second;

    /// @dev Tickets of 100 (alice) and 20 CMU (bob), 30 CMU in the buffer, 91 on the CL.
    function setUp() public override {
        super.setUp();
        _deposit(alice, 100 ether);
        _deposit(bob, 20 ether);
        pool.exposed_moveBufferToCl(91 ether);
        first = _requestAll(alice);
        second = _requestAll(bob);
    }

    function _requestAll(address account) internal returns (uint256 id) {
        uint256 shares = pool.sharesOf(account);
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    function _claim(address account, uint256 id) internal returns (uint256 paid) {
        uint256 before = account.balance;
        vm.prank(account);
        paid = pool.claim(id);
        assertEq(account.balance - before, paid);
    }

    /// @dev `amount` of an exit arrives in the buffer.
    function _sweep(uint256 amount) internal {
        uint64 cl = pool.exposed_clBalanceGwei() - uint64(amount / 1e9);
        vm.deal(address(pool), address(pool).balance + amount);
        pool.exposed_setAccountedBalance(pool.exposed_accountedBalance() + amount);
        pool.exposed_setClBalanceGwei(cl);
    }

    function _status(uint256 id) internal view returns (uint8) {
        return uint8(pool.getWithdrawalRequest(id).status);
    }

    function test_part_paysTheBufferAndKeepsTheRestPending() public {
        uint256 price = pool.convertToAssets(1e30);
        IStakingPool.WithdrawalRequest memory before = pool.getWithdrawalRequest(first);
        vm.expectEmit(true, true, false, true, address(pool));
        emit IStakingPool.WithdrawalPartlyFinalized(first, alice, 30 ether, 70 ether);
        pool.exposed_finalizeUpTo(second);

        IStakingPool.WithdrawalRequest memory r = pool.getWithdrawalRequest(first);
        assertEq(_status(first), uint8(IStakingPool.WithdrawalStatus.Pending));
        assertEq(r.assets, 30 ether);
        assertEq(r.maxAssets, 70 ether);
        assertEq(r.shares, before.shares - before.shares * 30 / 100);
        assertEq(r.requestedAt, before.requestedAt, "keeps its age for forced exits");
        assertEq(pool.lastFinalizedRequestId(), 0);
        assertEq(pool.exposed_bufferedAssets(), 0);
        assertEq(pool.exposed_reservedAssets(), 30 ether);
        assertEq(pool.exposed_pendingWithdrawalAssets(), 90 ether);
        assertEq(pool.exposed_escrowedShares(alice), r.shares);
        assertEq(pool.positionOf(alice).claimableAssets, 30 ether);
        assertApproxEqAbs(pool.convertToAssets(1e30), price, 1e12, "price unchanged");

        IStakingPool.WithdrawalRequest memory next = pool.getWithdrawalRequest(second);
        uint256 ahead = next.cumulativeMaxAssets - next.maxAssets - pool.lastFinalizedCumulativeMaxAssets();
        assertEq(ahead, 70 ether, "still to be paid ahead of bob");
    }

    function test_part_isClaimedOnceAndTheRestLater() public {
        pool.exposed_finalizeUpTo(second);
        assertEq(_claim(alice, first), 30 ether);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidRequestStatus.selector, first, IStakingPool.WithdrawalStatus.Pending
            )
        );
        pool.claim(first);

        _sweep(90 ether);
        pool.exposed_finalizeUpTo(second);
        assertEq(_status(first), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertEq(_claim(alice, first), 70 ether);
        assertEq(_claim(bob, second), 20 ether);
        assertEq(_status(first), uint8(IStakingPool.WithdrawalStatus.Claimed));
        assertEq(pool.exposed_reservedAssets(), 0);
        assertEq(pool.exposed_pendingWithdrawalAssets(), 0);
    }

    function test_parts_addUpWithoutAClaimInBetween() public {
        pool.exposed_finalizeUpTo(second);
        _sweep(40 ether);
        pool.exposed_finalizeUpTo(second);
        assertEq(pool.getWithdrawalRequest(first).assets, 70 ether);
        _sweep(50 ether);
        pool.exposed_finalizeUpTo(second);
        assertEq(_claim(alice, first), 100 ether);
        assertEq(_claim(bob, second), 20 ether);
    }

    /// @dev What was paid is out; the rest still bears losses.
    function test_part_restBearsALaterLoss() public {
        pool.exposed_finalizeUpTo(second);
        pool.exposed_setClBalanceGwei(45.5e9); // half of the 91 CMU left
        _sweep(45.5 ether);
        pool.exposed_finalizeUpTo(second);
        assertApproxEqAbs(pool.getWithdrawalRequest(first).assets, 30 ether + 35 ether, 1e6);
        assertApproxEqAbs(pool.getWithdrawalRequest(second).assets, 10 ether, 1e6);
    }

    function test_part_notBelowTheMinimum() public {
        pool.exposed_setAccountedBalance(0.1 ether - 1);
        pool.exposed_finalizeUpTo(second);
        assertEq(pool.getWithdrawalRequest(first).assets, 0);
        pool.exposed_setAccountedBalance(0.1 ether);
        pool.exposed_finalizeUpTo(second);
        assertEq(pool.getWithdrawalRequest(first).assets, 0.1 ether);
    }

    function test_part_onlyTheOwnerClaims() public {
        pool.exposed_finalizeUpTo(second);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.NotRequestOwner.selector, first, bob));
        pool.claim(first);
    }
}
