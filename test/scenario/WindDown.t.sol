// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

/// @dev Everyone leaves a pool that still has keys with only their 1 CMU pre-deposit.
contract WindDownTest is ScenarioBase {
    uint256 internal constant EXTRA_KEYS = 14;
    uint256 internal constant TOP_UP = 31 ether;
    address internal carol = makeAddr("carol");
    uint256 internal aliceTicket;
    uint256 internal bobTicket;

    function setUp() public override {
        super.setUp();
        _stakedPool(pool, operator);
        vm.prank(bob);
        pool.deposit{value: 2 ether}();
        vm.deal(carol, 1000 ether);
        _predepositAndConfirm(EXTRA_KEYS);
        aliceTicket = _requestAll(alice);
        bobTicket = _requestAll(bob);
    }

    function _requestAll(address account) internal returns (uint256 id) {
        uint256 shares = pool.sharesOf(account);
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    function _predepositAndConfirm(uint256 count) internal {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(count, 777);
        vm.startPrank(operator);
        pool.addValidators(pubkeys, signatures);
        pool.predeposit(_ids(2, count));
        vm.stopPrank();
        processedGwei[address(pool)] += uint64(count) * 1e9;
        vm.warp(block.timestamp + 1 days);
        IStakingPool.OracleReport memory r = _report(pool);
        r.clBalanceGwei = 64e9 + uint64(count) * 1e9;
        r.confirmedValidatorIds = _ids(2, count);
        _submit(pool, r);
    }

    /// @dev Anyone exits `count` validators from id `first`; their balance arrives.
    function _forceExits(uint256 first, uint256 count, uint64 clAfterGwei) internal {
        vm.warp(block.timestamp + 3 days);
        vm.prank(bob);
        pool.triggerForcedExits{value: count * EXIT_FEE}(count, EXIT_FEE);
        vm.warp(block.timestamp + 2 days);
        vm.deal(address(pool), address(pool).balance + count * 32 ether);
        IStakingPool.OracleReport memory r = _report(pool);
        r.clBalanceGwei = clAfterGwei;
        r.elReceivedWei = count * 32 ether;
        r.exitedValidatorIds = _ids(first, count);
        r.finalizeUpToRequestId = pool.nextRequestId() - 1;
        _submit(pool, r);
    }

    /// @dev The operator does nothing. A deposit straight into the keys gets the last CMU out.
    function test_everyoneIsPaid_withoutTheOperator() public {
        _forceExits(0, 2, 14e9);
        assertEq(pool.getWithdrawalRequest(aliceTicket).assets, 89 ether, "all that is liquid");
        vm.prank(alice);
        pool.claim(aliceTicket);

        vm.prank(carol);
        pool.depositAndStake{value: EXTRA_KEYS * TOP_UP}(_ids(2, EXTRA_KEYS));
        processedGwei[address(pool)] += uint64(EXTRA_KEYS) * 31e9;
        _valueReport(pool, uint64(EXTRA_KEYS) * 32e9, 0);
        uint256 carolTicket = _requestAll(carol);
        _forceExits(2, EXTRA_KEYS, 0);

        assertEq(pool.lastFinalizedRequestId(), carolTicket);
        assertEq(pool.getWithdrawalRequest(aliceTicket).assets, 11 ether);
        assertEq(pool.getWithdrawalRequest(bobTicket).assets, 2 ether);
        assertEq(pool.getWithdrawalRequest(carolTicket).assets, EXTRA_KEYS * TOP_UP);
    }

    function test_depositAndStake_checks() public {
        vm.startPrank(carol);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.WrongStakeValue.selector, 62 ether, 31 ether));
        pool.depositAndStake{value: TOP_UP}(_ids(2, 2));
        vm.expectPartialRevert(IStakingPool.InvalidValidatorStatus.selector);
        pool.depositAndStake{value: TOP_UP}(_ids(0, 1)); // staked already

        uint256 shares = pool.depositAndStake{value: TOP_UP}(_ids(2, 1));
        assertEq(pool.sharesOf(carol), shares);
        assertEq(pool.positionOf(carol).costBasis, TOP_UP);
        assertEq(uint8(pool.getValidator(2).status), uint8(IStakingPool.ValidatorStatus.Staked));

        pool.deposit{value: 200 ether}(); // covers the queue
        vm.expectRevert(IStakingPool.WithdrawalQueueCovered.selector);
        pool.depositAndStake{value: TOP_UP}(_ids(3, 1));
        vm.stopPrank();
    }

    function test_depositAndStake_closedWhileDepositsArePaused() public {
        vm.prank(guardian);
        pool.pauseDeposits();
        vm.prank(carol);
        vm.expectRevert(IStakingPool.DepositsPaused.selector);
        pool.depositAndStake{value: TOP_UP}(_ids(2, 1));
    }
}
