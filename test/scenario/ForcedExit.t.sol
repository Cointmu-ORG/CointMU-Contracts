// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {WithdrawalRequestsMock} from "../mocks/WithdrawalRequestsMock.sol";
import {ScenarioBase} from "./Base.t.sol";

contract ForcedExitScenarioTest is ScenarioBase {
    /// @dev The operator disappears; alice asks for 60 CMU while 37 CMU are buffered, so one
    ///      validator (32 CMU) covers the 23 CMU shortfall.
    function setUp() public override {
        super.setUp();
        _stakedPool(pool, operator);
        uint256 shares = pool.convertToShares(60 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);
    }

    function _status(uint256 id) internal view returns (IStakingPool.ValidatorStatus) {
        return pool.getValidator(id).status;
    }

    function test_forcedExit_feeRefundCountAndSecondCall() public {
        vm.prank(bob);
        vm.expectPartialRevert(IStakingPool.ForcedExitNotAllowed.selector);
        pool.triggerForcedExits{value: EXIT_FEE}(1, EXIT_FEE);

        vm.warp(block.timestamp + pool.forcedExitDelay());
        assertEq(pool.forcedExitCount(), 1, "one validator covers the shortfall");
        uint256 balance = bob.balance;
        vm.prank(bob);
        pool.triggerForcedExits{value: 1 ether}(2, EXIT_FEE);
        assertEq(balance - bob.balance, EXIT_FEE, "pays one fee, the rest is refunded");
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.Staked), "only the needed count");

        vm.prank(bob);
        vm.expectPartialRevert(IStakingPool.ForcedExitNotAllowed.selector);
        pool.triggerForcedExits{value: EXIT_FEE}(1, EXIT_FEE);
    }

    function test_forcedExit_droppedExitIsReplacedByAnother() public {
        vm.warp(block.timestamp + pool.forcedExitDelay());
        vm.prank(bob);
        pool.triggerForcedExits{value: EXIT_FEE}(1, EXIT_FEE);

        // The beacon chain ignored it: still active EXIT_REQUEST_TIMEOUT later (spec 7.1).
        vm.warp(block.timestamp + _defaults().exitRequestTimeout);
        IStakingPool.OracleReport memory r = _report(pool);
        r.droppedExitValidatorIds = _ids(0, 1);
        _submit(pool, r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(pool.forcedExitCount(), 1);

        vm.prank(bob);
        pool.triggerForcedExits{value: EXIT_FEE}(1, EXIT_FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested), "another one picked");
        assertEq(WithdrawalRequestsMock(payable(WITHDRAWAL_REQUESTS)).requestCount(), 2);
    }
}
