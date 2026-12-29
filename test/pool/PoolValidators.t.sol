// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Vm} from "forge-std/Vm.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolValidatorsTest is PoolFixture {
    bytes32 internal constant DEPOSIT_EVENT = keccak256("DepositEvent(bytes,bytes,bytes,bytes,bytes)");
    bytes32 internal constant VALIDATOR_STATUS = keccak256("VALIDATOR_STATUS");
    bytes32 internal constant VALIDATOR_ORDER = keccak256("VALIDATOR_ORDER");

    function setUp() public override {
        super.setUp();
        _deposit(alice, 100 ether);
    }

    function _add(uint256 count) internal returns (uint256[] memory ids) {
        uint256 first = pool.validatorCount();
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(count, first);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        ids = _ids(first, count);
    }

    function _predeposited(uint256 count) internal returns (uint256[] memory ids) {
        ids = _add(count);
        vm.prank(operator);
        pool.predeposit(ids);
    }

    function _confirmed(uint256 count) internal returns (uint256[] memory ids) {
        ids = _predeposited(count);
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.confirmedValidatorIds = ids;
        _submit(r);
    }

    function _status(uint256 id) internal view returns (IStakingPool.ValidatorStatus) {
        return pool.getValidator(id).status;
    }

    function _expectReportRejected(IStakingPool.OracleReport memory r, bytes32 check, uint256 value, uint256 limit)
        internal
    {
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, check, value, limit));
        pool.submitReport(r);
    }

    // ---------------------------------------------------------------------------------------
    // addValidators / removeValidators
    // ---------------------------------------------------------------------------------------

    function test_addValidators_storesKeys() public {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(2, 0);
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorAdded(0, pubkeys[0]);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);

        assertEq(pool.validatorCount(), 2);
        IStakingPool.Validator memory v = pool.getValidator(1);
        assertEq(v.pubkey, pubkeys[1]);
        assertEq(uint8(v.status), uint8(IStakingPool.ValidatorStatus.Registered));
        assertEq(v.depositedGwei, 0);
        assertEq(v.updatedAt, block.timestamp);
        (, uint32 pending,) = pool.exposed_validatorCounts();
        assertEq(pending, 2);
    }

    function test_addValidators_rejectsBadLengths() public {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(2, 0);
        pubkeys[1] = abi.encodePacked(bytes32(0), bytes15(0)); // 47 bytes
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InvalidKeyData.selector, 1));
        pool.addValidators(pubkeys, signatures);

        (pubkeys, signatures) = _keys(2, 0);
        signatures[0] = abi.encodePacked(bytes32(0), bytes32(0), bytes31(0)); // 95 bytes
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InvalidKeyData.selector, 0));
        pool.addValidators(pubkeys, signatures);

        (pubkeys,) = _keys(2, 0);
        (, signatures) = _keys(1, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InvalidKeyData.selector, 1));
        pool.addValidators(pubkeys, signatures);
    }

    function test_addValidators_rejectsEmptyList() public {
        vm.prank(operator);
        vm.expectRevert(IStakingPool.ZeroAmount.selector);
        pool.addValidators(new bytes[](0), new bytes[](0));
    }

    function test_addValidators_rejectsDuplicates() public {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(2, 0);
        pubkeys[1] = pubkeys[0];
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.DuplicatePubkey.selector, pubkeys[0]));
        pool.addValidators(pubkeys, signatures);

        _add(1);
        (pubkeys, signatures) = _keys(1, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.DuplicatePubkey.selector, pubkeys[0]));
        pool.addValidators(pubkeys, signatures);
    }

    function test_addValidators_rejectsAboveVettedLimit() public {
        _add(16);
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 99);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.VettedKeyLimitExceeded.selector, 16));
        pool.addValidators(pubkeys, signatures);
    }

    function test_addValidators_operatorOnlyAndPausable() public {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, alice));
        pool.addValidators(pubkeys, signatures);

        pool.exposed_setDepositsPaused(true);
        vm.prank(operator);
        vm.expectRevert(IStakingPool.DepositsPaused.selector);
        pool.addValidators(pubkeys, signatures);
    }

    // ---------------------------------------------------------------------------------------
    // Slots of removed keys
    // ---------------------------------------------------------------------------------------

    function _remove(uint256[] memory ids) internal {
        vm.prank(operator);
        pool.removeValidators(ids);
    }

    function _addSalted(uint256 count, uint256 salt) internal returns (bytes[] memory pubkeys) {
        bytes[] memory signatures;
        (pubkeys, signatures) = _keys(count, salt);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
    }

    function test_removedKeys_freeTheirSlots() public {
        _add(16);
        _remove(_ids(4, 3));
        bytes[] memory pubkeys = _addSalted(3, 50);

        assertEq(pool.validatorCount(), 16, "no new slot");
        // Last freed, first used.
        for (uint256 i; i < 3; ++i) {
            IStakingPool.Validator memory v = pool.getValidator(6 - i);
            assertEq(v.pubkey, pubkeys[i]);
            assertEq(uint8(v.status), uint8(IStakingPool.ValidatorStatus.Registered));
        }
        (, uint32 pending,) = pool.exposed_validatorCounts();
        assertEq(pending, 16);

        (bytes[] memory more, bytes[] memory signatures) = _keys(1, 51);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.VettedKeyLimitExceeded.selector, 16));
        pool.addValidators(more, signatures);
    }

    function test_removedKeys_mixReusedAndNewSlots() public {
        _add(3);
        _remove(_one(1));
        bytes[] memory pubkeys = _addSalted(2, 50);
        assertEq(pool.getValidator(1).pubkey, pubkeys[0]);
        assertEq(pool.getValidator(3).pubkey, pubkeys[1]);
        assertEq(pool.validatorCount(), 4);
    }

    /// @dev However often keys are added and removed, the array the forced exit scans stays
    ///      within the limit.
    function test_removedKeys_churnNeverGrowsTheArray() public {
        for (uint256 i; i < 20; ++i) {
            _addSalted(16, 100 + i);
            _remove(_ids(0, 16));
        }
        assertEq(pool.validatorCount(), 16);
        _addSalted(16, 200);
    }

    function test_removedKeys_cannotBeAddedAgain() public {
        _add(1);
        _remove(_one(0));
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.DuplicatePubkey.selector, pubkeys[0]));
        pool.addValidators(pubkeys, signatures);
    }

    /// @dev The oracle found foreign credentials: the pool did deposit, so the record stays.
    function test_invalidKeyWithADeposit_keepsItsSlot() public {
        uint256[] memory ids = _add(1);
        _deposit(alice, 10 ether);
        vm.prank(operator);
        pool.predeposit(ids);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.invalidValidatorIds = ids;
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Invalid));
        _addSalted(1, 50);
        assertEq(pool.validatorCount(), 2);
        assertEq(pool.getValidator(0).depositedGwei, 1e9);
    }

    function test_invalidKeyWithADeposit_canStillBeConfirmed() public {
        uint256[] memory ids = _add(1);
        _deposit(alice, 10 ether);
        vm.prank(operator);
        pool.predeposit(ids);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.invalidValidatorIds = ids;
        _submit(r);

        r = _reportAfter(1 days);
        r.confirmedValidatorIds = ids;
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Confirmed));
    }

    function test_confirmedKey_canBeListedAsInvalidUntilItIsStaked() public {
        uint256[] memory ids = _confirmed(2);
        vm.prank(operator);
        pool.stake(_one(ids[1]));
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.invalidValidatorIds = _one(ids[0]);
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Invalid));
        (, uint32 pending,) = pool.exposed_validatorCounts();
        assertEq(pending, 0);
        vm.prank(operator);
        vm.expectRevert();
        pool.stake(_one(ids[0]));

        r = _reportAfter(1 days);
        r.invalidValidatorIds = _one(ids[1]);
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector,
                keccak256("VALIDATOR_STATUS"),
                ids[1],
                uint256(IStakingPool.ValidatorStatus.Staked)
            )
        );
        pool.submitReport(r);
    }

    function test_removedKey_cannotBeConfirmed() public {
        _add(1);
        _remove(_one(0));
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.confirmedValidatorIds = _one(0);
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector,
                keccak256("VALIDATOR_STATUS"),
                0,
                uint256(IStakingPool.ValidatorStatus.Invalid)
            )
        );
        pool.submitReport(r);
    }

    function _exitAll(uint256[] memory ids) internal {
        for (uint256 i; i < ids.length; ++i) {
            pool.exposed_setValidatorStatus(ids[i], IStakingPool.ValidatorStatus.Exited);
        }
    }

    function test_exitedKeys_doNotCountAgainstTheLimit() public {
        _exitAll(_add(16));
        _addSalted(16, 50);
        assertEq(pool.validatorCount(), 32);
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 51);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.VettedKeyLimitExceeded.selector, 16));
        pool.addValidators(pubkeys, signatures);
    }

    /// @dev A key that lost its pre-deposit still counts: the limit bounds that loss (D8).
    function test_keysThatLostTheirDeposit_countAgainstTheLimit() public {
        uint256[] memory ids = _add(16);
        for (uint256 i; i < ids.length; ++i) {
            pool.exposed_setValidatorStatus(ids[i], IStakingPool.ValidatorStatus.Invalid);
        }
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 51);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.VettedKeyLimitExceeded.selector, 16));
        pool.addValidators(pubkeys, signatures);
    }

    function test_exitedKey_canBeRemovedAfterItsRetention() public {
        uint256[] memory ids = _add(1);
        _exitAll(ids);
        vm.warp(block.timestamp + 60 days - 1);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IStakingPool.InvalidValidatorStatus.selector, 0, IStakingPool.ValidatorStatus.Exited)
        );
        pool.removeValidators(ids);

        vm.warp(block.timestamp + 1);
        _remove(ids);
        bytes[] memory pubkeys = _addSalted(1, 50);
        assertEq(pool.validatorCount(), 1, "the slot is reused");
        assertEq(pool.getValidator(0).pubkey, pubkeys[0]);
    }

    /// @dev The slots, exited keys included, never exceed what the forced-exit scan can read.
    function test_keySlots_haveAHardLimit() public {
        PoolDefaults memory d = _defaults();
        d.vettedKeyLimit = 1500;
        pool.exposed_setParams(d);
        for (uint256 i; i < 15; ++i) {
            _addSalted(100, 1000 + i);
            _exitAll(_ids(i * 100, 100));
        }
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 51);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.VettedKeyLimitExceeded.selector, 1500));
        pool.addValidators(pubkeys, signatures);
    }

    /// @dev The deposit uses the new key's own signature, not the one stored before.
    function test_reusedSlot_depositsTheNewKey() public {
        _add(1);
        _remove(_one(0));
        bytes[] memory pubkeys = _addSalted(1, 50);
        _deposit(alice, 10 ether);
        vm.expectEmit(address(pool));
        emit IStakingPool.ValidatorDeposited(0, pubkeys[0], 1e9, true);
        vm.prank(operator);
        pool.predeposit(_one(0));
    }

    function test_removeValidators_onlyRegistered() public {
        uint256[] memory ids = _add(2);
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorInvalidated(0, pool.getValidator(0).pubkey);
        vm.prank(operator);
        pool.removeValidators(_one(0));
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Invalid));
        (, uint32 pending,) = pool.exposed_validatorCounts();
        assertEq(pending, 1);

        vm.prank(operator);
        pool.predeposit(_one(ids[1]));
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidValidatorStatus.selector, 1, IStakingPool.ValidatorStatus.Predeposited
            )
        );
        pool.removeValidators(_one(1));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.UnknownValidator.selector, 5));
        pool.removeValidators(_one(5));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, alice));
        pool.removeValidators(_one(1));
    }

    // ---------------------------------------------------------------------------------------
    // predeposit / stake
    // ---------------------------------------------------------------------------------------

    function test_predeposit_sendsOneCmuWithPoolCredentials() public {
        uint256[] memory ids = _add(1);
        bytes memory pubkey = pool.getValidator(0).pubkey;
        uint256 assetsBefore = pool.totalAssets();

        vm.recordLogs();
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorDeposited(0, pubkey, 1e9, true);
        vm.prank(operator);
        pool.predeposit(ids);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool isFound;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != DEPOSIT_CONTRACT || logs[i].topics[0] != DEPOSIT_EVENT) continue;
            (bytes memory key, bytes memory credentials, bytes memory amount,,) =
                abi.decode(logs[i].data, (bytes, bytes, bytes, bytes, bytes));
            assertEq(key, pubkey);
            assertEq(credentials, abi.encodePacked(pool.withdrawalCredentials()));
            assertEq(amount, abi.encodePacked(bytes8(0x00ca9a3b00000000))); // 1e9 gwei, little-endian
            isFound = true;
        }
        assertTrue(isFound, "the real deposit contract accepted the deposit");
        assertEq(DEPOSIT_CONTRACT.balance, 1 ether);
        assertEq(pool.totalAssets(), assetsBefore, "buffer moved to in flight");
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Predeposited));
        assertEq(pool.getValidator(0).depositedGwei, 1e9);
    }

    function test_withdrawalCredentials_are0x02AndPoolAddress() public view {
        assertEq(pool.withdrawalCredentials(), bytes32(abi.encodePacked(bytes1(0x02), bytes11(0), address(pool))));
        assertEq(pool.stakePerValidatorGwei(), 32e9);
    }

    function test_predeposit_blockedWhenHeldOrPaused() public {
        uint256[] memory ids = _add(1);
        pool.exposed_setHeld(keccak256("held"), 7);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, 7));
        pool.predeposit(ids);

        pool.exposed_setHeld(bytes32(0), 0);
        pool.exposed_setDepositsPaused(true);
        vm.prank(operator);
        vm.expectRevert(IStakingPool.DepositsPaused.selector);
        pool.predeposit(ids);
    }

    function test_stake_topsUpToThirtyTwo() public {
        uint256[] memory ids = _confirmed(1);
        bytes memory pubkey = pool.getValidator(0).pubkey;
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorDeposited(0, pubkey, 31e9, false);
        vm.prank(operator);
        pool.stake(ids);

        IStakingPool.Validator memory v = pool.getValidator(0);
        assertEq(uint8(v.status), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(v.depositedGwei, 32e9);
        assertEq(DEPOSIT_CONTRACT.balance, 32 ether);
        (uint32 staked, uint32 pending,) = pool.exposed_validatorCounts();
        assertEq(staked, 1);
        assertEq(pending, 0);
    }

    function test_stake_respectsBufferRule() public {
        uint256[] memory ids = _confirmed(1);
        // Leave 40 CMU buffered, then queue a 10 CMU withdrawal.
        pool.exposed_moveBufferToCl(pool.exposed_bufferedAssets() - 40 ether);
        uint256 shares = pool.convertToShares(10 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);
        uint256 target = (pool.totalAssets() * 500) / 10_000;
        uint256 needed = 31 ether + pool.exposed_pendingWithdrawalAssets() + target;

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InsufficientBuffer.selector, 40 ether, needed));
        pool.stake(ids);
    }

    function test_stake_onlyConfirmedAndOperator() public {
        uint256[] memory ids = _add(1);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidValidatorStatus.selector, 0, IStakingPool.ValidatorStatus.Registered
            )
        );
        pool.stake(ids);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, alice));
        pool.stake(ids);
    }

    function test_stake_blockedWhenHeldOrPaused() public {
        uint256[] memory ids = _confirmed(1);
        pool.exposed_setHeld(keccak256("held"), 9);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportIsHeld.selector, 9));
        pool.stake(ids);

        pool.exposed_setHeld(bytes32(0), 0);
        pool.exposed_setDepositsPaused(true);
        vm.prank(operator);
        vm.expectRevert(IStakingPool.DepositsPaused.selector);
        pool.stake(ids);
    }

    // ---------------------------------------------------------------------------------------
    // Report status updates (spec 5.5, 10.2)
    // ---------------------------------------------------------------------------------------

    function test_report_confirmsAndInvalidates() public {
        uint256[] memory ids = _predeposited(3);
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.confirmedValidatorIds = _one(ids[0]);
        r.invalidValidatorIds = _ids(1, 2);
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorConfirmed(0, pool.getValidator(0).pubkey);
        _submit(r);

        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Confirmed));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.Invalid));
        assertEq(uint8(_status(2)), uint8(IStakingPool.ValidatorStatus.Invalid));
        (, uint32 pending,) = pool.exposed_validatorCounts();
        assertEq(pending, 1);
    }

    function test_report_exitsFromStakedAndExitRequested() public {
        uint256[] memory ids = _confirmed(2);
        vm.prank(operator);
        pool.stake(ids);
        pool.exposed_setValidatorStatus(1, IStakingPool.ValidatorStatus.ExitRequested);

        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.exitedValidatorIds = ids;
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorExited(0, pool.getValidator(0).pubkey);
        _submit(r);

        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Exited));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.Exited));
        (uint32 staked,, uint32 exiting) = pool.exposed_validatorCounts();
        assertEq(staked, 0);
        assertEq(exiting, 0);
    }

    function test_report_droppedExitOnlyAfterTimeout() public {
        uint256[] memory ids = _confirmed(1);
        uint256 stakedTime = block.timestamp;
        vm.prank(operator);
        pool.stake(ids);
        vm.warp(block.timestamp + 1 days);
        pool.exposed_setValidatorStatus(0, IStakingPool.ValidatorStatus.ExitRequested);

        IStakingPool.OracleReport memory early = _reportAfter((5 + 225) * EPOCH_SECONDS - 1);
        early.droppedExitValidatorIds = ids;
        _expectReportRejected(early, VALIDATOR_STATUS, 0, uint8(IStakingPool.ValidatorStatus.ExitRequested));

        IStakingPool.OracleReport memory late = _reportAfter(1);
        late.droppedExitValidatorIds = ids;
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorExitDropped(0, pool.getValidator(0).pubkey);
        _submit(late);

        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(pool.exposed_stakedAt(0), stakedTime, "keeps its stake time for MIN_EXIT_AGE");
        (uint32 staked,, uint32 exiting) = pool.exposed_validatorCounts();
        assertEq(staked, 1);
        assertEq(exiting, 0);
    }

    function test_report_rejectsWrongStatus() public {
        _add(1);
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.confirmedValidatorIds = _one(0);
        _expectReportRejected(r, VALIDATOR_STATUS, 0, uint8(IStakingPool.ValidatorStatus.Registered));

        r.confirmedValidatorIds = new uint256[](0);
        r.exitedValidatorIds = _one(0);
        _expectReportRejected(r, VALIDATOR_STATUS, 0, uint8(IStakingPool.ValidatorStatus.Registered));

        r.exitedValidatorIds = _one(3);
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.UnknownValidator.selector, 3));
        pool.submitReport(r);
    }

    function test_report_duplicateIdRejectsWholeReport() public {
        _predeposited(2);
        uint256 cl = pool.exposed_clBalanceGwei();
        IStakingPool.OracleReport memory r = _reportAfter(1 hours);
        r.confirmedValidatorIds = new uint256[](2); // [0, 0]
        _expectReportRejected(r, VALIDATOR_ORDER, 0, 0);

        r.confirmedValidatorIds = _one(1);
        r.invalidValidatorIds = _one(1);
        _expectReportRejected(r, VALIDATOR_STATUS, 1, uint8(IStakingPool.ValidatorStatus.Predeposited));

        r.invalidValidatorIds = new uint256[](0);
        r.confirmedValidatorIds = new uint256[](2);
        r.confirmedValidatorIds[0] = 1; // unsorted [1, 0]
        _expectReportRejected(r, VALIDATOR_ORDER, 0, 1);

        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Predeposited));
        assertEq(pool.exposed_clBalanceGwei(), cl);
    }

    function test_getValidators_paginated() public {
        _add(5);
        IStakingPool.Validator[] memory page = pool.getValidators(3, 10);
        assertEq(page.length, 2);
        assertEq(page[0].pubkey, pool.getValidator(3).pubkey);
        assertEq(pool.getValidators(9, 10).length, 0);
        assertEq(uint8(pool.getValidator(77).status), uint8(IStakingPool.ValidatorStatus.None));
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.PageLimitTooLarge.selector, 101, 100));
        pool.getValidators(0, 101);
    }
}
