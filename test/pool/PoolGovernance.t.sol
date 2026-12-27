// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {SplitterMock} from "../mocks/SplitterMock.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolGovernanceTest is PoolFixture {
    uint16 internal constant CAP_BPS = 2000;

    function _unauthorized(address caller) internal {
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, caller));
    }

    // ---------------------------------------------------------------------------------------
    // Pauses
    // ---------------------------------------------------------------------------------------

    function test_pauseDeposits_guardianOrOwner_unpauseOwnerOnly() public {
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.DepositsPausedSet(guardian, true);
        vm.prank(guardian);
        pool.pauseDeposits();
        assertTrue(pool.depositsPaused());

        vm.prank(guardian);
        _unauthorized(guardian);
        pool.unpauseDeposits();

        vm.prank(owner);
        pool.unpauseDeposits();
        assertFalse(pool.depositsPaused());

        vm.prank(owner);
        pool.pauseDeposits();
        assertTrue(pool.depositsPaused());

        vm.prank(alice);
        _unauthorized(alice);
        pool.pauseDeposits();
    }

    function test_pauseReports_guardianOrOwner_unpauseOwnerOnly() public {
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ReportsPausedSet(guardian, true);
        vm.prank(guardian);
        pool.pauseReports();
        assertTrue(pool.reportsPaused());

        vm.prank(guardian);
        _unauthorized(guardian);
        pool.unpauseReports();

        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ReportsPausedSet(owner, false);
        vm.prank(owner);
        pool.unpauseReports();
        assertFalse(pool.reportsPaused());

        vm.prank(operator);
        _unauthorized(operator);
        pool.pauseReports();
    }

    // ---------------------------------------------------------------------------------------
    // Roles and recipient
    // ---------------------------------------------------------------------------------------

    function test_setRole_eachRole() public {
        address next = makeAddr("next");
        vm.expectEmit(true, true, true, false, address(pool));
        emit IStakingPool.RoleChanged(keccak256("OPERATOR"), operator, next);
        vm.prank(owner);
        pool.setRole(keccak256("OPERATOR"), next);
        assertEq(pool.operator(), next);

        vm.prank(owner);
        pool.setRole(keccak256("ORACLE"), next);
        assertEq(pool.oracle(), next);

        vm.prank(owner);
        pool.setRole(keccak256("GUARDIAN"), next);
        assertEq(pool.guardian(), next);
    }

    function test_setRole_rejectsZeroUnknownAndNonOwner() public {
        vm.prank(owner);
        vm.expectRevert(IStakingPool.ZeroAddress.selector);
        pool.setRole(keccak256("ORACLE"), address(0));

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.UnknownParameter.selector, keccak256("OWNER")));
        pool.setRole(keccak256("OWNER"), alice);

        vm.prank(guardian);
        _unauthorized(guardian);
        pool.setRole(keccak256("ORACLE"), alice);
    }

    function test_setCommissionRecipient() public {
        address next = address(new SplitterMock());
        vm.expectEmit(true, true, false, false, address(pool));
        emit IStakingPool.CommissionRecipientChanged(recipient, next);
        vm.prank(owner);
        pool.setCommissionRecipient(next);
        assertEq(pool.commissionRecipient(), next);

        vm.prank(owner);
        vm.expectRevert(IStakingPool.ZeroAddress.selector);
        pool.setCommissionRecipient(address(0));

        vm.prank(operator);
        _unauthorized(operator);
        pool.setCommissionRecipient(next);
    }

    // ---------------------------------------------------------------------------------------
    // Parameters
    // ---------------------------------------------------------------------------------------

    function _setParameter(string memory name, uint256 value) internal {
        bytes32 id = keccak256(bytes(name));
        vm.recordLogs();
        vm.prank(owner);
        pool.setParameter(id, value);
        assertEq(vm.getRecordedLogs()[0].topics[1], id, name);
    }

    function test_setParameter_allTenNames() public {
        _setParameter("MIN_DEPOSIT", 2 ether);
        _setParameter("BUFFER_TARGET_BPS", 700);
        _setParameter("VETTED_KEY_LIMIT", 64);
        _setParameter("MAX_REWARD_APR_BPS", 200_000);
        _setParameter("MAX_LOSS_BPS", 1000);
        _setParameter("MAX_REPORT_GAP", 14 days);
        _setParameter("LOSS_CONFIRM_SLOTS", 7200);
        _setParameter("FORCED_EXIT_DELAY", 1 hours);
        _setParameter("MIN_EXIT_AGE", 1 days);
        _setParameter("EXIT_REQUEST_TIMEOUT", 2 days);

        assertEq(pool.minDeposit(), 2 ether);
        assertEq(pool.forcedExitDelay(), 1 hours);
        (uint256 vetted, uint256 buffer) = pool.exposed_paramsSample();
        assertEq(vetted, 64);
        assertEq(buffer, 700);
    }

    function test_setParameter_emitsOldAndNew() public {
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ParameterChanged(keccak256("FORCED_EXIT_DELAY"), 3 days, 1 hours);
        vm.prank(owner);
        pool.setParameter(keccak256("FORCED_EXIT_DELAY"), 1 hours);
    }

    function test_setParameter_rejectsBadValues() public {
        _expectInvalid("BUFFER_TARGET_BPS", 10_001);
        _expectInvalid("MAX_REWARD_APR_BPS", 200_001);
        _expectInvalid("MAX_LOSS_BPS", 10_001);
        _expectInvalid("MAX_REPORT_GAP", 0);
        _expectInvalid("FORCED_EXIT_DELAY", 0);
        _expectInvalid("MIN_DEPOSIT", 0);
        _expectInvalid("VETTED_KEY_LIMIT", uint256(type(uint32).max) + 1);
        _expectInvalid("VETTED_KEY_LIMIT", 1501);
        vm.prank(owner);
        pool.setParameter(keccak256("VETTED_KEY_LIMIT"), 1500);
        _expectInvalid("MIN_EXIT_AGE", uint256(type(uint64).max) + 1);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IStakingPool.UnknownParameter.selector, keccak256("COMMISSION_TIMELOCK"))
        );
        pool.setParameter(keccak256("COMMISSION_TIMELOCK"), 1);

        vm.prank(guardian);
        _unauthorized(guardian);
        pool.setParameter(keccak256("MIN_DEPOSIT"), 1 ether);
    }

    /// @dev Durations and slot counts are added to uint64 timestamps and slots; a value above
    ///      type(uint32).max (about 136 years) could overflow those sums and brick reports or exits.
    function test_setParameter_capsDurationsAtUint32() public {
        string[5] memory names =
            ["MAX_REPORT_GAP", "FORCED_EXIT_DELAY", "LOSS_CONFIRM_SLOTS", "MIN_EXIT_AGE", "EXIT_REQUEST_TIMEOUT"];
        uint256 cap = type(uint32).max;
        for (uint256 i; i < names.length; ++i) {
            _expectInvalid(names[i], cap + 1);
            vm.prank(owner);
            pool.setParameter(keccak256(bytes(names[i])), cap);
        }
    }

    function _expectInvalid(string memory name, uint256 value) internal {
        bytes32 id = keccak256(bytes(name));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InvalidParameter.selector, id, value));
        pool.setParameter(id, value);
    }

    // ---------------------------------------------------------------------------------------
    // Commission (D2)
    // ---------------------------------------------------------------------------------------

    function test_commission_decreaseAppliesAtOnce() public {
        vm.expectEmit(false, false, false, true, address(pool));
        emit IStakingPool.CommissionChanged(COMMISSION_BPS, 500);
        vm.prank(operator);
        pool.proposeCommission(500);
        assertEq(pool.commissionBps(), 500);
        (uint16 pendingBps, uint64 eta) = pool.pendingCommission();
        assertEq(pendingBps, 0);
        assertEq(eta, 0);
    }

    function test_commission_increaseAfterTimelock() public {
        uint64 eta = uint64(block.timestamp) + 7 days;
        assertEq(pool.commissionTimelock(), 7 days);
        vm.expectEmit(false, false, false, true, address(pool));
        emit IStakingPool.CommissionChangeProposed(1500, eta);
        vm.prank(operator);
        pool.proposeCommission(1500);
        assertEq(pool.commissionBps(), COMMISSION_BPS);

        vm.warp(eta - 1);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.CommissionTimelockActive.selector, eta));
        pool.applyCommission();

        vm.warp(eta);
        vm.expectEmit(false, false, false, true, address(pool));
        emit IStakingPool.CommissionChanged(COMMISSION_BPS, 1500);
        vm.prank(alice);
        pool.applyCommission();
        assertEq(pool.commissionBps(), 1500);

        vm.expectRevert(IStakingPool.NoPendingCommission.selector);
        pool.applyCommission();
    }

    function test_commission_capAndOperatorOnly() public {
        assertEq(pool.maxCommissionBps(), CAP_BPS);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.CommissionAboveCap.selector, CAP_BPS + 1, CAP_BPS));
        pool.proposeCommission(CAP_BPS + 1);

        vm.prank(owner);
        _unauthorized(owner);
        pool.proposeCommission(500);
    }

    function test_commission_ownerCancels() public {
        vm.prank(owner);
        vm.expectRevert(IStakingPool.NoPendingCommission.selector);
        pool.cancelCommission();

        vm.prank(operator);
        pool.proposeCommission(1500);
        vm.prank(operator);
        _unauthorized(operator);
        pool.cancelCommission();

        vm.expectEmit(false, false, false, true, address(pool));
        emit IStakingPool.CommissionChangeCancelled(1500);
        vm.prank(owner);
        pool.cancelCommission();
        (uint16 pendingBps,) = pool.pendingCommission();
        assertEq(pendingBps, 0);
    }

    /// @dev The new operator must propose again and wait the whole delay.
    function test_commission_operatorChangeCancelsPendingIncrease() public {
        vm.prank(operator);
        pool.proposeCommission(1500);
        vm.expectEmit(false, false, false, true, address(pool));
        emit IStakingPool.CommissionChangeCancelled(1500);
        vm.prank(owner);
        pool.setRole(keccak256("OPERATOR"), alice);

        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(IStakingPool.NoPendingCommission.selector);
        pool.applyCommission();
        assertEq(pool.commissionBps(), 1000);
    }

    function test_commission_otherRoleChangesKeepPendingIncrease() public {
        vm.prank(operator);
        pool.proposeCommission(1500);
        vm.startPrank(owner);
        pool.setRole(keccak256("ORACLE"), alice);
        pool.setRole(keccak256("GUARDIAN"), alice);
        vm.stopPrank();
        (uint16 pendingBps,) = pool.pendingCommission();
        assertEq(pendingBps, 1500);
    }

    function test_commission_decreaseClearsPendingIncrease() public {
        vm.prank(operator);
        pool.proposeCommission(1500);
        vm.prank(operator);
        pool.proposeCommission(800);
        assertEq(pool.commissionBps(), 800);
        (uint16 pendingBps, uint64 eta) = pool.pendingCommission();
        assertEq(pendingBps, 0);
        assertEq(eta, 0);
    }

    function test_commission_increaseExpiresAfterItsWindow() public {
        vm.prank(operator);
        pool.proposeCommission(2000);
        (, uint64 eta) = pool.pendingCommission();
        uint256 snapshot = vm.snapshotState();
        vm.warp(eta + 14 days - 1);
        pool.applyCommission();
        assertEq(pool.commissionBps(), 2000);

        vm.revertToState(snapshot);
        vm.warp(eta + 14 days);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.CommissionProposalExpired.selector, eta + 14 days));
        pool.applyCommission();
        assertEq(pool.commissionBps(), COMMISSION_BPS);

        vm.prank(operator);
        pool.proposeCommission(2000); // starts a new timelock
        (, uint64 newEta) = pool.pendingCommission();
        assertEq(newEta, block.timestamp + pool.commissionTimelock());
    }
}
