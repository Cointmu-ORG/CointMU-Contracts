// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

contract OperatorChangeScenarioTest is ScenarioBase {
    bytes32 internal constant ROLE_OPERATOR = keccak256("OPERATOR");

    address internal newOperator = makeAddr("newOperator");
    ICommissionSplitter internal splitter;

    function setUp() public override {
        super.setUp();
        _stakedPool(pool, operator);
        splitter = ICommissionSplitter(d.splitter);
    }

    /// @dev A report a day later with half the allowed CL rise: mints commission.
    function _riseReport() internal {
        vm.warp(block.timestamp + 1 days);
        IStakingPool.OracleReport memory r = _report(pool);
        r.clBalanceGwei += uint64(_maxRise(pool, 1 days) / 2e9);
        _submit(pool, r);
    }

    function test_operatorChange_commissionAttributionAndLostPowers() public {
        _riseReport();
        uint256 oldOperatorShares = splitter.commissionShares(address(pool), operator);
        assertGt(oldOperatorShares, 0, "commission before the change");

        _governance(address(pool), 0, abi.encodeCall(IStakingPool.setRole, (ROLE_OPERATOR, newOperator)));
        assertEq(pool.operator(), newOperator);

        _riseReport();
        assertEq(splitter.commissionShares(address(pool), operator), oldOperatorShares, "kept, not moved");
        assertGt(splitter.commissionShares(address(pool), newOperator), 0, "later commission to the new one");

        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 99);
        vm.deal(operator, 1 ether); // so an exit request fails on the role, not on funds
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, operator));
        pool.addValidators(pubkeys, signatures);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, operator));
        pool.proposeCommission(1500);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, operator));
        pool.requestValidatorExits{value: EXIT_FEE}(_ids(0, 1), EXIT_FEE);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, operator));
        pool.stake(_ids(0, 1));
        vm.stopPrank();

        vm.prank(newOperator);
        pool.addValidators(pubkeys, signatures);
        assertEq(pool.validatorCount(), 3);
    }
}
