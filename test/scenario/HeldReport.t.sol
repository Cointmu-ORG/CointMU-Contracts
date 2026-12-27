// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IOracleCommittee} from "../../src/interfaces/IOracleCommittee.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

contract HeldReportScenarioTest is ScenarioBase {
    bytes32 internal constant MAX_LOSS = keccak256("MAX_LOSS");

    IStakingPool.OracleReport internal held;

    /// @dev The pool's validators lose 10 of 64 CMU: the loss is held (spec 5.5).
    function setUp() public override {
        super.setUp();
        _stakedPool(pool, operator);
        held = _valueReport(pool, 54e9, 0);
        (bytes32 heldHash,,, bytes32 reason) = pool.heldReport();
        assertEq(reason, MAX_LOSS);
        assertEq(heldHash, keccak256(abi.encode(held)));
        assertEq(IOracleCommittee(d.committee).votes(address(pool), heldHash), QUORUM, "same hash as the votes");
    }

    function test_guardianConfirms() public {
        vm.prank(guardian);
        pool.confirmHeldReport(held);
        assertEq(pool.poolSummary().clBalanceGwei, 54e9);
        assertFalse(pool.poolSummary().isReportHeld);
    }

    function test_guardianRejects() public {
        uint256 assets = pool.totalAssets();
        vm.prank(guardian);
        pool.rejectHeldReport();
        assertEq(pool.totalAssets(), assets);
        assertFalse(pool.poolSummary().isReportHeld);
    }

    function test_newerPassingReportReplacesTheHoldOneFrameLater() public {
        vm.warp(block.timestamp + SECONDS_PER_SLOT);
        IStakingPool.OracleReport memory early = _report(pool);
        for (uint256 i; i < QUORUM - 1; ++i) {
            vm.prank(members[i]);
            IOracleCommittee(d.committee).submitReport(address(pool), early);
        }
        vm.prank(members[QUORUM - 1]);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, held.refSlot));
        IOracleCommittee(d.committee).submitReport(address(pool), early);

        _valueReport(pool, 64e9, 0); // a day later: the loss was a glitch after all
        assertFalse(pool.poolSummary().isReportHeld);
        assertEq(pool.poolSummary().clBalanceGwei, 64e9);
    }

    /// @dev A committee keeps its address when its members change, so the pool sees no change.
    function test_newMembersAloneKeepTheLossWindow() public {
        address[] memory next = _nextMembers();
        bytes memory call = abi.encodeCall(IOracleCommittee.setMembers, (next, QUORUM));
        _schedule(d.committee, 0, call);
        vm.warp(block.timestamp + TIMELOCK_DELAY - 1 days);
        _valueReport(pool, 54e9, 0); // the old members open a window just before they go
        assertTrue(pool.poolSummary().isReportHeld);
        _execute(d.committee, 0, call);
        members = next;
        _valueReport(pool, 54e9, 0);
        assertFalse(pool.poolSummary().isReportHeld, "confirms the old members' report");
    }

    /// @dev Spec 5.4: the same timelock operation also sets the committee as the pool's oracle again.
    function test_newMembersWithSetRoleStartAWindowOfTheirOwn() public {
        address[] memory next = _nextMembers();
        address[] memory targets = new address[](2);
        bytes[] memory calls = new bytes[](2);
        (targets[0], targets[1]) = (d.committee, address(pool));
        calls[0] = abi.encodeCall(IOracleCommittee.setMembers, (next, QUORUM));
        calls[1] = abi.encodeCall(IStakingPool.setRole, (keccak256("ORACLE"), d.committee));
        uint256[] memory values = new uint256[](2);
        vm.prank(proposer);
        d.timelock.scheduleBatch(targets, values, calls, bytes32(0), bytes32(0), TIMELOCK_DELAY);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(proposer);
        d.timelock.executeBatch(targets, values, calls, bytes32(0), bytes32(0));
        members = next;

        _valueReport(pool, 54e9, 0);
        assertTrue(pool.poolSummary().isReportHeld);
        assertTrue(pool.poolSummary().isLossUnresolved);
        _valueReport(pool, 54e9, 0);
        assertFalse(pool.poolSummary().isLossUnresolved, "confirmed by the new members alone");
    }

    function _nextMembers() internal returns (address[] memory next) {
        next = new address[](5);
        for (uint256 i; i < next.length; ++i) {
            next[i] = makeAddr(string.concat("next member", vm.toString(i)));
        }
    }
}
