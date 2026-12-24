// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 12.1: a guardian pause ends by itself and cannot be renewed at once.
contract GuardianPauseTest is PoolFixture {
    uint256 internal constant DURATION = 14 days;
    uint256 internal constant COOLDOWN = 14 days;

    function _guardianPausesBoth() internal {
        vm.startPrank(guardian);
        pool.pauseDeposits();
        pool.pauseReports();
        vm.stopPrank();
    }

    function _expectCooldown(uint256 availableAt) internal {
        bytes memory reason = abi.encodeWithSelector(IStakingPool.GuardianPauseCooldown.selector, availableAt);
        vm.startPrank(guardian);
        vm.expectRevert(reason);
        pool.pauseDeposits();
        vm.expectRevert(reason);
        pool.pauseReports();
        vm.stopPrank();
    }

    function _assertPaused(bool isPaused) internal view {
        assertEq(pool.depositsPaused(), isPaused);
        assertEq(pool.reportsPaused(), isPaused);
        assertEq(pool.poolSummary().depositsPaused, isPaused);
        assertEq(pool.poolSummary().reportsPaused, isPaused);
    }

    function test_guardianPause_endsAfterItsDuration() public {
        uint256 end = block.timestamp + DURATION;
        _guardianPausesBoth();
        (uint64 depositsEnd, uint64 reportsEnd) = pool.guardianPauseEnds();
        assertEq(depositsEnd, end);
        assertEq(reportsEnd, end);

        vm.warp(end - 1);
        _assertPaused(true);
        vm.prank(alice);
        vm.expectRevert(IStakingPool.DepositsPaused.selector);
        pool.deposit{value: 1 ether}();

        vm.warp(end);
        _assertPaused(false);
        _deposit(alice, 1 ether);
        _submit(_baseReport());
    }

    function test_guardianPause_cannotBeExtendedOrRenewedInTheCooldown() public {
        uint256 availableAt = block.timestamp + DURATION + COOLDOWN;
        _guardianPausesBoth();
        _expectCooldown(availableAt);
        vm.warp(availableAt - 1);
        _expectCooldown(availableAt);
        vm.warp(availableAt);
        _guardianPausesBoth();
        _assertPaused(true);
    }

    function test_guardianPause_kindsAreIndependent() public {
        vm.prank(guardian);
        pool.pauseDeposits();
        vm.warp(block.timestamp + 10 days);
        vm.prank(guardian);
        pool.pauseReports();
        assertTrue(pool.reportsPaused());
    }

    function test_ownerUnpause_cutsItShortAndStartsTheCooldown() public {
        _guardianPausesBoth();
        vm.warp(block.timestamp + 1 days);
        vm.startPrank(owner);
        pool.unpauseDeposits();
        pool.unpauseReports();
        vm.stopPrank();
        _assertPaused(false);
        _expectCooldown(block.timestamp + COOLDOWN);
    }

    /// @dev Unpausing long after the end must not start a new cooldown.
    function test_ownerUnpause_afterTheEndKeepsTheCooldown() public {
        uint256 availableAt = block.timestamp + DURATION + COOLDOWN;
        _guardianPausesBoth();
        vm.warp(availableAt - 1 days);
        vm.startPrank(owner);
        pool.unpauseDeposits();
        pool.unpauseReports();
        vm.stopPrank();
        vm.warp(availableAt);
        _guardianPausesBoth();
    }

    function test_ownerPause_hasNoEnd() public {
        _guardianPausesBoth();
        vm.startPrank(owner);
        pool.pauseDeposits();
        pool.pauseReports();
        vm.stopPrank();
        vm.warp(block.timestamp + 3650 days);
        _assertPaused(true);
        vm.startPrank(owner);
        pool.unpauseDeposits();
        pool.unpauseReports();
        vm.stopPrank();
        _assertPaused(false);
    }

    function test_newGuardian_endsTheOldPausesAndMayPauseAtOnce() public {
        _guardianPausesBoth();
        address next = makeAddr("nextGuardian");
        vm.prank(owner);
        pool.setRole(keccak256("GUARDIAN"), next);
        _assertPaused(false);
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, guardian));
        pool.pauseReports();
        vm.prank(next);
        pool.pauseReports();
        assertTrue(pool.reportsPaused());
    }

    function test_newGuardian_keepsTheOwnersPause() public {
        vm.startPrank(owner);
        pool.pauseReports();
        pool.setRole(keccak256("GUARDIAN"), makeAddr("nextGuardian"));
        vm.stopPrank();
        assertTrue(pool.reportsPaused());
    }
}
