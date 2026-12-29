// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {StakingTimelock} from "../../src/governance/StakingTimelock.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

/// @dev Spec 12.1, 12.3: what governance can do when the guardian cancels every operation.
contract GuardianReplacementTest is ScenarioBase {
    address internal next = makeAddr("nextGuardianSafe");
    address[] internal pools;

    function setUp() public override {
        super.setUp();
        pools.push(address(pool));
        pools.push(address(_createPool("Second pool", makeAddr("secondOperator"))));
        _stakedPool(pool, operator);
    }

    function _propose() internal returns (bytes32 id) {
        vm.prank(proposer);
        id = d.timelock.proposeGuardianReplacement(guardian, next, pools);
    }

    function _replace() internal {
        vm.prank(proposer);
        d.timelock.replaceGuardian(guardian, next, pools);
    }

    function _requestAll(address account) internal returns (uint256 id) {
        uint256 shares = pool.sharesOf(account) / 10;
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    function _isFinalized(uint256 id) internal view returns (bool) {
        return pool.getWithdrawalRequest(id).status == IStakingPool.WithdrawalStatus.Finalized;
    }

    function test_replacement_endsThePauseAfterOneDelay() public {
        uint256 ticket = _requestAll(alice);
        vm.prank(guardian);
        pool.pauseReports();
        bytes32 id = _propose();

        // The guardian can cancel operations, not the replacement.
        bytes32 operation = _schedule(address(pool), 0, abi.encodeCall(pool.unpauseReports, ()));
        vm.startPrank(guardian);
        d.timelock.cancel(operation);
        vm.expectRevert();
        d.timelock.cancel(id);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, d.timelock.PROPOSER_ROLE()
            )
        );
        d.timelock.cancelGuardianReplacement(id);
        vm.stopPrank();

        uint256 readyAt = block.timestamp + TIMELOCK_DELAY;
        vm.warp(readyAt - 1);
        vm.prank(proposer);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementNotReady.selector, id, readyAt));
        d.timelock.replaceGuardian(guardian, next, pools);

        vm.warp(readyAt);
        _replace();
        for (uint256 i; i < pools.length; ++i) {
            assertEq(IStakingPool(pools[i]).guardian(), next);
        }
        assertFalse(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), guardian));
        assertTrue(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), next));
        assertFalse(pool.reportsPaused());
        _valueReport(pool, 64e9, ticket);
        assertTrue(_isFinalized(ticket));

        operation = _schedule(address(pool), 0, abi.encodeCall(pool.unpauseReports, ()));
        bytes32 cancellerRole = d.timelock.CANCELLER_ROLE();
        vm.prank(guardian);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, cancellerRole)
        );
        d.timelock.cancel(operation);
    }

    /// @dev Even if governance does nothing, the pause ends and tickets are paid.
    function test_pauseEndsWithoutAnyGovernanceAction() public {
        uint256 ticket = _requestAll(alice);
        vm.prank(guardian);
        pool.pauseReports();
        vm.warp(block.timestamp + 13 days);
        _valueReport(pool, 64e9, ticket); // one day later
        assertTrue(_isFinalized(ticket));
    }

    /// @dev Reports are paused with a loss held: the owner cannot confirm directly, but one
    ///      timelock batch unpauses, confirms and pauses again, with no gap in between.
    function test_ownerConfirmsAHeldLossDuringAPauseInOneBatch() public {
        IStakingPool.OracleReport memory held = _valueReport(pool, 54e9, 0);
        vm.prank(guardian);
        pool.pauseReports();
        vm.prank(address(d.timelock));
        vm.expectRevert(IStakingPool.ReportsPaused.selector);
        pool.confirmHeldReport(held);

        address[] memory targets = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory data = new bytes[](3);
        (targets[0], targets[1], targets[2]) = (address(pool), address(pool), address(pool));
        data[0] = abi.encodeCall(pool.unpauseReports, ());
        data[1] = abi.encodeCall(pool.confirmHeldReport, (held));
        data[2] = abi.encodeCall(pool.pauseReports, ());
        vm.startPrank(proposer);
        d.timelock.scheduleBatch(targets, values, data, 0, 0, TIMELOCK_DELAY);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        d.timelock.executeBatch(targets, values, data, 0, 0);
        vm.stopPrank();
        assertEq(pool.poolSummary().clBalanceGwei, 54e9);
        assertFalse(pool.poolSummary().isReportHeld);
        assertTrue(pool.reportsPaused());
    }

    function test_replacement_proposerMayWithdrawIt() public {
        bytes32 id = _propose();
        vm.prank(proposer);
        d.timelock.cancelGuardianReplacement(id);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.startPrank(proposer);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementNotReady.selector, id, 0));
        d.timelock.replaceGuardian(guardian, next, pools);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementNotReady.selector, id, 0));
        d.timelock.cancelGuardianReplacement(id);
        vm.stopPrank();
    }

    function test_replacement_runsOnceAndOnlyAsProposed() public {
        bytes32 id = _propose();
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        address[] memory others = new address[](1);
        others[0] = pools[0];
        bytes32 otherId = d.timelock.hashReplacement(guardian, next, others);
        vm.startPrank(proposer);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementAlreadyProposed.selector, id));
        d.timelock.proposeGuardianReplacement(guardian, next, pools);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementNotReady.selector, otherId, 0));
        d.timelock.replaceGuardian(guardian, next, others);
        d.timelock.replaceGuardian(guardian, next, pools);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementNotReady.selector, id, 0));
        d.timelock.replaceGuardian(guardian, next, pools);
        vm.stopPrank();
    }

    /// @dev A to B is proposed, then A to C runs: A to B is stale and must change nothing.
    function test_replacement_staleAfterAnotherOneRan() public {
        address other = makeAddr("otherGuardianSafe");
        _propose();
        vm.prank(proposer);
        d.timelock.proposeGuardianReplacement(guardian, other, pools);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.startPrank(proposer);
        d.timelock.replaceGuardian(guardian, other, pools);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.InvalidGuardian.selector, guardian));
        d.timelock.replaceGuardian(guardian, next, pools);
        vm.stopPrank();
        assertTrue(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), other));
        assertFalse(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), next));
        for (uint256 i; i < pools.length; ++i) {
            assertEq(IStakingPool(pools[i]).guardian(), other);
        }
    }

    /// @dev The same when the role moved through ordinary timelock operations.
    function test_replacement_staleAfterTheRoleWasRevoked() public {
        bytes32 cancellerRole = d.timelock.CANCELLER_ROLE();
        _propose();
        _governance(address(d.timelock), 0, abi.encodeCall(d.timelock.revokeRole, (cancellerRole, guardian)));
        vm.prank(proposer);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.InvalidGuardian.selector, guardian));
        d.timelock.replaceGuardian(guardian, next, pools);
        assertFalse(d.timelock.hasRole(cancellerRole, next));
    }

    function test_renounce_cancellerRoleIsRefused() public {
        bytes32 cancellerRole = d.timelock.CANCELLER_ROLE();
        vm.prank(guardian);
        vm.expectRevert(StakingTimelock.CancellerCannotRenounce.selector);
        d.timelock.renounceRole(cancellerRole, guardian);
        assertTrue(d.timelock.hasRole(cancellerRole, guardian));
    }

    /// @dev The guardian tries to leave the role one second before the replacement is ready.
    function test_replacement_runsAfterTheGuardianTriedToRenounce() public {
        _propose();
        vm.warp(block.timestamp + TIMELOCK_DELAY - 1);
        bytes memory renounce = abi.encodeCall(d.timelock.renounceRole, (d.timelock.CANCELLER_ROLE(), guardian));
        vm.startPrank(guardian);
        pool.pauseReports();
        (bool isRenounced,) = address(d.timelock).call(renounce);
        vm.stopPrank();
        assertFalse(isRenounced);

        vm.warp(block.timestamp + 1);
        _replace();
        assertEq(pool.guardian(), next);
        assertFalse(pool.reportsPaused());
        assertFalse(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), guardian));
        assertTrue(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), next));
    }

    function test_renounce_otherRolesStillCan() public {
        StakingTimelock timelock =
            new StakingTimelock(TIMELOCK_DELAY, new address[](0), new address[](0), address(this));
        bytes32 adminRole = timelock.DEFAULT_ADMIN_ROLE();
        assertTrue(timelock.hasRole(adminRole, address(this)));
        timelock.renounceRole(adminRole, address(this));
        assertFalse(timelock.hasRole(adminRole, address(this)));
    }

    function test_revoke_timelockCanRemoveTheCancellerRole() public {
        bytes32 cancellerRole = d.timelock.CANCELLER_ROLE();
        _governance(address(d.timelock), 0, abi.encodeCall(d.timelock.revokeRole, (cancellerRole, guardian)));
        assertFalse(d.timelock.hasRole(cancellerRole, guardian));
    }

    function test_replacement_runsUntilTheWindowEnds() public {
        _propose();
        vm.warp(block.timestamp + TIMELOCK_DELAY + d.timelock.REPLACEMENT_WINDOW() - 1);
        _replace();
        assertEq(pool.guardian(), next);
    }

    function test_replacement_expiresAndNeedsAFreshDelay() public {
        bytes32 id = _propose();
        uint256 expiresAt = block.timestamp + TIMELOCK_DELAY + 14 days;
        vm.warp(expiresAt);
        vm.prank(proposer);
        vm.expectRevert(abi.encodeWithSelector(StakingTimelock.ReplacementExpired.selector, id, expiresAt));
        d.timelock.replaceGuardian(guardian, next, pools);
        assertEq(pool.guardian(), guardian);

        assertEq(_propose(), id, "the same replacement can be proposed again");
        vm.prank(proposer);
        vm.expectRevert(
            abi.encodeWithSelector(StakingTimelock.ReplacementNotReady.selector, id, expiresAt + TIMELOCK_DELAY)
        );
        d.timelock.replaceGuardian(guardian, next, pools);
        vm.warp(expiresAt + TIMELOCK_DELAY);
        _replace();
        assertEq(pool.guardian(), next);
    }

    function test_replacement_onlyProposerAndExecutor() public {
        _propose();
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        bytes32 proposerRole = d.timelock.PROPOSER_ROLE();
        bytes32 executorRole = d.timelock.EXECUTOR_ROLE();
        vm.startPrank(guardian);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, proposerRole)
        );
        d.timelock.proposeGuardianReplacement(guardian, next, pools);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, executorRole)
        );
        d.timelock.replaceGuardian(guardian, next, pools);
        vm.stopPrank();
    }

    function test_replacement_rejectsBadAddresses() public {
        address[3] memory olds = [guardian, guardian, alice];
        address[3] memory news = [address(0), guardian, next];
        address[3] memory blamed = [address(0), guardian, alice];
        for (uint256 i; i < 3; ++i) {
            vm.prank(proposer);
            vm.expectRevert(abi.encodeWithSelector(StakingTimelock.InvalidGuardian.selector, blamed[i]));
            d.timelock.proposeGuardianReplacement(olds[i], news[i], pools);
        }
    }
}
