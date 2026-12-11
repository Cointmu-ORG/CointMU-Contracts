// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IOracleCommittee} from "../../src/interfaces/IOracleCommittee.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

contract OracleOfflineScenarioTest is ScenarioBase {
    bytes32 internal constant ROLE_ORACLE = keccak256("ORACLE");

    uint256 internal finalizedId;

    /// @dev One ticket finalized, then a 60 CMU ticket the 37 CMU buffer cannot cover; then the
    ///      oracle goes silent for 10 days.
    function setUp() public override {
        super.setUp();
        _stakedPool(pool, operator);
        uint256 shares = pool.convertToShares(5 ether);
        vm.prank(alice);
        finalizedId = pool.requestWithdraw(shares);
        _valueReport(pool, 64e9, finalizedId);
        assertEq(uint8(pool.getWithdrawalRequest(finalizedId).status), uint8(IStakingPool.WithdrawalStatus.Finalized));
        shares = pool.convertToShares(60 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);
        vm.warp(block.timestamp + 10 days);
    }

    function test_offline_withdrawalsAndClaimsStillWork() public {
        vm.startPrank(alice);
        uint256 newId = pool.requestWithdraw(pool.convertToShares(1 ether));
        uint256 balance = alice.balance;
        pool.claim(finalizedId);
        vm.stopPrank();
        assertEq(alice.balance - balance, pool.getWithdrawalRequest(finalizedId).assets);
        assertEq(uint8(pool.getWithdrawalRequest(newId).status), uint8(IStakingPool.WithdrawalStatus.Pending));
    }

    function test_offline_forcedExitsWork() public {
        assertGt(pool.forcedExitCount(), 0);
        vm.prank(bob);
        pool.triggerForcedExits{value: EXIT_FEE}(1, EXIT_FEE);
        assertEq(pool.poolSummary().exitingValidators, 1);
    }

    function test_offline_guardianCannotReplaceTheOracle() public {
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, guardian));
        pool.setRole(ROLE_ORACLE, guardian);
    }

    function test_offline_ownerReplacesTheOracleAfterTheDelay() public {
        address replacement = makeAddr("replacementOracle");
        bytes memory data = abi.encodeCall(IStakingPool.setRole, (ROLE_ORACLE, replacement));
        bytes32 id = _schedule(address(pool), 0, data);
        vm.warp(block.timestamp + TIMELOCK_DELAY - 1);
        vm.prank(proposer);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                id,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        d.timelock.execute(address(pool), 0, data, bytes32(0), bytes32(salt));
        vm.warp(block.timestamp + 1);
        _execute(address(pool), 0, data);
        assertEq(pool.oracle(), replacement);

        IStakingPool.OracleReport memory r = _report(pool);
        for (uint256 i; i < QUORUM - 1; ++i) {
            vm.prank(members[i]);
            IOracleCommittee(d.committee).submitReport(address(pool), r);
        }
        vm.prank(members[QUORUM - 1]);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, d.committee));
        IOracleCommittee(d.committee).submitReport(address(pool), r);

        r.finalizeUpToRequestId = pool.nextRequestId() - 1;
        vm.prank(replacement);
        pool.submitReport(r);
        assertEq(pool.poolSummary().lastReportRefSlot, r.refSlot);
    }
}
