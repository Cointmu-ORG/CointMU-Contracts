// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 6.1: within 7 days of the account's last deposit, a withdrawal request is worth at
///      most the cost basis of its shares. The pool starts with 100 CMU, alice's 99 and the seed.
contract EarlyExitTest is PoolFixture {
    uint256 internal constant WINDOW = 7 days;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 99 ether);
        vm.warp(block.timestamp + WINDOW);
    }

    function _gain(uint64 gwei_) internal {
        pool.exposed_setClBalanceGwei(pool.exposed_clBalanceGwei() + gwei_);
    }

    /// @dev Requests `shares` and returns the ticket's maxAssets.
    function _requestValue(address account, uint256 shares) internal returns (uint256) {
        vm.prank(account);
        return pool.getWithdrawalRequest(pool.requestWithdraw(shares)).maxAssets;
    }

    function test_withinTheWindow_paysAtMostTheDeposit() public {
        uint256 shares = _deposit(bob, 100 ether);
        _gain(20e9);
        assertGt(pool.convertToAssets(shares), 109 ether);
        vm.warp(block.timestamp + WINDOW - 1);
        assertEq(_requestValue(bob, shares), 100 ether);
    }

    function test_afterTheWindow_paysTheFullValue() public {
        uint256 shares = _deposit(bob, 100 ether);
        _gain(20e9);
        vm.warp(block.timestamp + WINDOW);
        uint256 value = pool.convertToAssets(shares);
        assertEq(_requestValue(bob, shares), value);
    }

    function test_withinTheWindow_stillBearsLosses() public {
        _gain(50e9);
        uint256 shares = _deposit(bob, 100 ether);
        pool.exposed_setClBalanceGwei(20e9);
        uint256 value = pool.convertToAssets(shares);
        assertLt(value, 100 ether);
        assertEq(_requestValue(bob, shares), value);
    }

    function test_partialRequests_addUpToTheDeposit() public {
        uint256 shares = _deposit(bob, 100 ether);
        _gain(20e9);
        uint256 total = _requestValue(bob, shares / 3) + _requestValue(bob, shares / 3);
        total += _requestValue(bob, pool.sharesOf(bob));
        assertEq(total, 100 ether);
        assertEq(pool.exposed_costBasis(bob), 0);
    }

    /// @dev The window is per account: a top-up restarts it for all of the account's shares.
    function test_topUp_restartsTheWindowForTheWholeAccount() public {
        _gain(20e9);
        uint256 value = pool.convertToAssets(pool.sharesOf(alice));
        uint256 snapshot = vm.snapshotState();
        assertEq(_requestValue(alice, pool.sharesOf(alice)), value, "alice has waited long enough");

        vm.revertToState(snapshot);
        _deposit(alice, 1 ether);
        assertEq(pool.positionOf(alice).fullValueFrom, block.timestamp + WINDOW);
        snapshot = vm.snapshotState();
        assertEq(_requestValue(alice, pool.sharesOf(alice)), 100 ether);

        vm.revertToState(snapshot);
        vm.warp(block.timestamp + WINDOW);
        assertApproxEqAbs(_requestValue(alice, pool.sharesOf(alice)), value + 1 ether, 2, "nothing is lost by waiting");
    }

    function test_forfeitedRewards_goToTheOtherHolders() public {
        uint256 shares = _deposit(bob, 100 ether);
        _gain(20e9);
        uint256 before = pool.convertToAssets(pool.sharesOf(alice));
        vm.prank(bob);
        uint256 id = pool.requestWithdraw(shares);
        pool.exposed_finalizeUpTo(id);
        assertGt(pool.convertToAssets(pool.sharesOf(alice)), before + 9 ether);
    }

    function test_positionOf_showsWhenTheFullValueIsPaid() public {
        assertEq(pool.positionOf(bob).fullValueFrom, 0);
        _deposit(bob, 1 ether);
        assertEq(pool.positionOf(bob).fullValueFrom, block.timestamp + WINDOW);
    }

    /// @dev Rewards that arrived before a large deposit are recognised over several reports. The
    ///      deposit leaves two days later without a part of them.
    function test_largeShortDeposit_takesNoEarlierRewards() public {
        vm.deal(address(pool), address(pool).balance + 5 ether);
        vm.deal(bob, 100_000 ether);
        uint256 shares = _deposit(bob, 100_000 ether);
        for (uint256 i; i < 2; ++i) {
            IStakingPool.OracleReport memory r = _reportAfter(1 days);
            if (i == 0) r.elReceivedWei = 5 ether;
            _submit(r);
        }
        assertGt(pool.convertToAssets(shares), 100_000 ether, "the deposit did share in them");
        assertEq(_requestValue(bob, shares), 100_000 ether);
    }

    // ---------------------------------------------------------------------------------------
    // Shares do not move between accounts (D6), so the window cannot be passed around
    // ---------------------------------------------------------------------------------------

    function test_sharesHaveNoTransferFunctions() public {
        uint256 shares = _deposit(bob, 10 ether);
        bytes[6] memory calls = [
            abi.encodeWithSignature("transfer(address,uint256)", alice, 1),
            abi.encodeWithSignature("transferFrom(address,address,uint256)", bob, alice, 1),
            abi.encodeWithSignature("approve(address,uint256)", alice, 1),
            abi.encodeWithSignature("transferShares(address,uint256)", alice, 1),
            abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", bob, alice, 1),
            abi.encodeWithSignature("redeem(uint256,address,address)", 1, alice, bob)
        ];
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(bob);
            (bool success, bytes memory data) = address(pool).call(calls[i]);
            assertFalse(success);
            assertEq(data.length, 0, "unknown function");
        }
        assertEq(pool.sharesOf(bob), shares);
    }
}
