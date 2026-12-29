// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {console} from "forge-std/console.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {RejectingReceiver} from "../mocks/RejectingReceiver.sol";
import {WithdrawalRequestsMock} from "../mocks/WithdrawalRequestsMock.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolExitsTest is PoolFixture {
    address internal constant WITHDRAWAL_REQUESTS = 0x00000961Ef480Eb55e80D19ad83579A64c007002;
    uint256 internal constant FEE = 7;
    uint256 internal constant STAKE = 32 ether;
    /// @dev A11: the 1 000-key forced exit must stay far below a 30M block; pinned with headroom.
    uint256 internal constant FORCED_GAS_CAP_AT_1000_KEYS = 6_500_000;
    /// @dev EIP-7825 per-transaction gas cap (Osaka).
    uint256 internal constant TX_GAS_CAP = 1 << 24;
    /// @dev Mirrors PoolConstants.PARTIAL_EXIT_COOLDOWN_SLOTS: (256 + 5 + 27) epochs of 32 slots.
    uint64 internal constant PARTIAL_COOLDOWN_SLOTS = (256 + 5 + 27) * 32;

    WithdrawalRequestsMock internal requests;

    function setUp() public override {
        super.setUp();
        vm.etch(WITHDRAWAL_REQUESTS, address(new WithdrawalRequestsMock()).code);
        requests = WithdrawalRequestsMock(payable(WITHDRAWAL_REQUESTS));
        requests.setFee(FEE);
        _deposit(alice, 100 ether);
        vm.deal(operator, 1 ether);
        vm.deal(owner, 1 ether);
        vm.deal(bob, 1 ether);
    }

    /// @dev `count` Staked validators, staked now (young until MIN_EXIT_AGE passes).
    function _staked(uint256 count) internal returns (uint256[] memory ids) {
        uint256 first = pool.validatorCount();
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(count, first);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        ids = _ids(first, count);
        for (uint256 i; i < count; ++i) {
            pool.exposed_setValidatorStatus(ids[i], IStakingPool.ValidatorStatus.Staked);
            pool.exposed_setStakedAt(ids[i], uint64(block.timestamp));
        }
    }

    function _status(uint256 id) internal view returns (IStakingPool.ValidatorStatus) {
        return pool.getValidator(id).status;
    }

    function _exit(address caller, uint256[] memory ids, uint256 value) internal {
        vm.prank(caller);
        pool.requestValidatorExits{value: value}(ids, FEE);
    }

    /// @dev Empties the buffer and queues a withdrawal of about `assets`; returns the request time.
    function _queue(uint256 assets) internal returns (uint64 requestedAt) {
        pool.exposed_moveBufferToCl(pool.exposed_bufferedAssets());
        uint256 shares = pool.convertToShares(assets);
        vm.prank(alice);
        pool.requestWithdraw(shares);
        return uint64(block.timestamp);
    }

    function _defaultsWith(uint32 vettedKeyLimit) internal pure returns (PoolDefaults memory d) {
        d = _defaults();
        d.vettedKeyLimit = vettedKeyLimit;
    }

    // ---------------------------------------------------------------------------------------
    // requestValidatorExits
    // ---------------------------------------------------------------------------------------

    function test_exit_payloadAndExactFee() public {
        uint256[] memory ids = _agedStaked(1);
        bytes memory pubkey = pool.getValidator(0).pubkey;
        assertEq(pool.exitRequestFee(), FEE);

        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorExitRequested(0, pubkey, false, FEE);
        _exit(operator, ids, FEE);

        assertEq(requests.lastInput(), abi.encodePacked(pubkey, uint64(0)));
        assertEq(requests.lastInput().length, 56);
        assertEq(requests.lastValue(), FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        (uint32 staked,, uint32 exiting) = pool.exposed_validatorCounts();
        assertEq(staked, 0);
        assertEq(exiting, 1);
    }

    function test_exit_refundsExcess() public {
        uint256[] memory ids = _staked(2);
        uint256 before = operator.balance;
        _exit(operator, ids, 100);
        assertEq(operator.balance, before - 2 * FEE);
        assertEq(requests.requestCount(), 2);
    }

    function test_exit_revertsAboveMaxFee() public {
        uint256[] memory ids = _staked(1);
        requests.setFee(FEE + 1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ExitFeeAboveLimit.selector, FEE + 1, FEE));
        pool.requestValidatorExits{value: 1 ether}(ids, FEE);
    }

    function test_exit_revertsShortValue() public {
        uint256[] memory ids = _staked(2);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InsufficientFeeValue.selector, 2 * FEE, 2 * FEE - 1));
        pool.requestValidatorExits{value: 2 * FEE - 1}(ids, FEE);
    }

    function test_exit_failedCall() public {
        uint256[] memory ids = _staked(1);
        requests.setFailing(true);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ExitRequestFailed.selector, 0));
        pool.requestValidatorExits{value: FEE}(ids, FEE);
    }

    function test_exit_operatorOrOwnerOnly() public {
        uint256[] memory ids = _agedStaked(2);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, bob));
        pool.requestValidatorExits{value: FEE}(_one(ids[0]), FEE);

        _exit(owner, _one(ids[0]), FEE);
        _exit(operator, _one(ids[1]), FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    function test_exit_reRequestAllowed() public {
        uint256[] memory ids = _agedStaked(1);
        _exit(operator, ids, FEE);
        uint256 firstRequestAt = block.timestamp;
        vm.warp(block.timestamp + 1 hours);
        _exit(operator, ids, FEE);

        assertEq(requests.requestCount(), 2);
        assertEq(pool.getValidator(0).updatedAt, firstRequestAt, "timeout counts from the first request");
        (,, uint32 exiting) = pool.exposed_validatorCounts();
        assertEq(exiting, 1);

        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(1, 77);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidValidatorStatus.selector, 1, IStakingPool.ValidatorStatus.Registered
            )
        );
        pool.requestValidatorExits{value: FEE}(_one(1), FEE);
    }

    /// @dev A batch survives validators that exited after it was scheduled.
    function test_exit_batchWithAnExitedValidator() public {
        uint256[] memory ids = _agedStaked(2);
        pool.exposed_setValidatorStatus(0, IStakingPool.ValidatorStatus.Exited);
        _exit(owner, ids, 2 * FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Exited));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(requests.requestCount(), 2);
    }

    /// @dev The request goes out, but the status changes only if the beacon chain can act on it.
    function test_exit_countsOnlyWhenTheBeaconChainCanAct() public {
        uint256[] memory ids = _staked(1);
        uint256 readyAt = block.timestamp + pool.exposed_minExitAge();
        _exit(operator, ids, FEE);
        assertEq(requests.requestCount(), 1);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked), "too young");

        vm.warp(readyAt);
        _partial(0);
        uint256 cooledAt = GENESIS_TIME + (_currentSlot() + PARTIAL_COOLDOWN_SLOTS) * SECONDS_PER_SLOT;
        _exit(operator, ids, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked), "partial pending");

        vm.warp(cooledAt - 1);
        _exit(operator, ids, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked), "one second early");
        vm.warp(cooledAt);
        _exit(operator, ids, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev An exit during the cooldown does not keep the forced path closed.
    function test_forced_opensAfterAnExitDuringTheCooldown() public {
        _agedStaked(1);
        _partial(0);
        _exit(operator, _one(0), FEE);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        assertEq(pool.forcedExitCount(), 1);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev A report can take back an exit that an earlier one listed by mistake.
    function test_report_undoesAnExitListedByMistake() public {
        _agedStaked(1);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.exitedValidatorIds = _one(0);
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Exited));

        uint64 timeout = _defaults().exitRequestTimeout;
        r = _reportAfter(timeout - SECONDS_PER_SLOT);
        r.droppedExitValidatorIds = _one(0);
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector,
                keccak256("VALIDATOR_STATUS"),
                0,
                uint256(IStakingPool.ValidatorStatus.Exited)
            )
        );
        pool.submitReport(r);

        r = _reportAfter(SECONDS_PER_SLOT);
        r.droppedExitValidatorIds = _one(0);
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        (uint32 staked,,) = pool.exposed_validatorCounts();
        assertEq(staked, 1);
    }

    /// @dev A request sent just before the report must not move the timeout.
    function test_exit_repeatRequestDoesNotBlockADroppedExit() public {
        uint256[] memory ids = _agedStaked(1);
        _exit(operator, ids, FEE);
        IStakingPool.OracleReport memory r = _reportAfter(_defaults().exitRequestTimeout);
        r.droppedExitValidatorIds = ids;
        _exit(operator, ids, FEE);
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
    }

    function test_exit_rejectedRefundRevertsEverything() public {
        uint256[] memory ids = _staked(1);
        vm.etch(operator, address(new RejectingReceiver(pool)).code);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.TransferFailed.selector, operator, 10));
        pool.requestValidatorExits{value: FEE + 10}(ids, FEE);

        assertEq(requests.requestCount(), 0);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
    }

    function test_exit_poolBalanceNeverPaysFee() public {
        uint256[] memory ids = _staked(3);
        uint256 balance = address(pool).balance;
        uint256 accounted = pool.exposed_accountedBalance();
        uint256 assets = pool.totalAssets();

        _exit(operator, ids, 3 * FEE + 5);

        assertEq(address(pool).balance, balance);
        assertEq(pool.exposed_accountedBalance(), accounted);
        assertEq(pool.totalAssets(), assets);
        assertEq(WITHDRAWAL_REQUESTS.balance, 3 * FEE);
    }

    // ---------------------------------------------------------------------------------------
    // requestPartialWithdrawal
    // ---------------------------------------------------------------------------------------

    function test_partial_amountNonZeroAndStakedOnly() public {
        uint256[] memory ids = _agedStaked(2);
        bytes memory pubkey = pool.getValidator(0).pubkey;

        vm.prank(operator);
        vm.expectRevert(IStakingPool.ZeroAmount.selector);
        pool.requestPartialWithdrawal{value: FEE}(0, 0, FEE);

        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.PartialWithdrawalRequested(0, pubkey, 5e9, FEE);
        vm.prank(owner);
        pool.requestPartialWithdrawal{value: FEE + 3}(0, 5e9, FEE);
        assertEq(requests.lastInput(), abi.encodePacked(pubkey, uint64(5e9)));
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(owner.balance, 1 ether - FEE);

        _exit(operator, _one(ids[1]), FEE);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidValidatorStatus.selector, 1, IStakingPool.ValidatorStatus.ExitRequested
            )
        );
        pool.requestPartialWithdrawal{value: FEE}(1, 5e9, FEE);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, bob));
        pool.requestPartialWithdrawal{value: FEE}(0, 5e9, FEE);
    }

    /// @dev Electra ignores a full exit while a partial withdrawal is pending. Partials while
    ///      the queue is uncovered would let the operator neutralise forced exits (final review).
    function test_partial_blockedWhileQueueUncovered() public {
        uint256[] memory ids = _agedStaked(3);
        _queue(40 ether);
        uint256 shortfall = pool.poolSummary().pendingWithdrawalAssets;

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.WithdrawalQueueUncovered.selector, shortfall));
        pool.requestPartialWithdrawal{value: FEE}(ids[2], 5e9, FEE);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.WithdrawalQueueUncovered.selector, shortfall));
        pool.requestPartialWithdrawal{value: FEE}(ids[2], 5e9, FEE);

        // Two exits cover 40 CMU (2 x 32): partials work again.
        _exit(operator, _ids(0, 2), 2 * FEE);
        vm.prank(operator);
        pool.requestPartialWithdrawal{value: FEE}(ids[2], 5e9, FEE);
        assertEq(requests.lastInput(), abi.encodePacked(pool.getValidator(ids[2]).pubkey, uint64(5e9)));
    }

    // ---------------------------------------------------------------------------------------
    // triggerForcedExits
    // ---------------------------------------------------------------------------------------

    function test_forced_notBeforeDelay() public {
        _staked(3);
        vm.warp(block.timestamp + 1 days);
        assertEq(pool.forcedExitEligibleAt(), 0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, 0));
        pool.triggerForcedExits{value: FEE}(1, FEE);

        uint64 eligibleAt = _queue(70 ether) + 3 days;
        assertEq(pool.forcedExitDelay(), 3 days);
        assertEq(pool.forcedExitEligibleAt(), eligibleAt);
        vm.warp(eligibleAt - 1);
        assertEq(pool.forcedExitCount(), 0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, eligibleAt));
        pool.triggerForcedExits{value: FEE}(1, FEE);
    }

    function test_forced_countMatchesShortfall() public {
        _staked(5);
        _queue(70 ether);
        vm.warp(block.timestamp + 3 days);
        assertEq(pool.forcedExitCount(), 3, "ceil(70 / 32)");

        uint256 before = bob.balance;
        vm.prank(bob);
        pool.triggerForcedExits{value: 1 ether}(10, FEE);

        assertEq(bob.balance, before - 3 * FEE);
        for (uint256 id; id < 5; ++id) {
            IStakingPool.ValidatorStatus expected =
                id < 3 ? IStakingPool.ValidatorStatus.ExitRequested : IStakingPool.ValidatorStatus.Staked;
            assertEq(uint8(_status(id)), uint8(expected));
        }
        assertEq(pool.forcedExitCount(), 0);
    }

    function test_forced_cappedByMaxValidators() public {
        _staked(5);
        _queue(70 ether);
        vm.warp(block.timestamp + 3 days);
        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.ValidatorExitRequested(0, pool.getValidator(0).pubkey, true, FEE);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(requests.requestCount(), 1);
        assertEq(pool.forcedExitCount(), 2);
    }

    function test_forced_secondCallReverts() public {
        _staked(5);
        uint64 eligibleAt = _queue(70 ether) + 3 days;
        vm.warp(eligibleAt);
        vm.prank(bob);
        pool.triggerForcedExits{value: 100}(10, FEE);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, eligibleAt));
        pool.triggerForcedExits{value: 100}(10, FEE);
    }

    function test_forced_skipsYoungValidators() public {
        _staked(1);
        uint64 eligibleAt = _queue(10 ether) + 3 days;
        vm.warp(eligibleAt);
        uint256[] memory young = _staked(1);
        assertEq(pool.forcedExitCount(), 1);

        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(5, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(uint8(_status(young[0])), uint8(IStakingPool.ValidatorStatus.Staked));

        // Only young validators left: the revert names the time the first one is old enough.
        pool.exposed_setValidatorStatus(0, IStakingPool.ValidatorStatus.Exited);
        uint64 youngReadyAt = eligibleAt + pool.exposed_minExitAge();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, youngReadyAt));
        pool.triggerForcedExits{value: FEE}(5, FEE);
    }

    /// @dev Sets the devnet forced-exit delay (1 h), shorter than the partial cooldown.
    function _shortForcedExitDelay() internal {
        PoolDefaults memory d = _defaults();
        d.forcedExitDelay = 1 hours;
        pool.exposed_setParams(d);
    }

    /// @dev Old enough for the forced path (MIN_EXIT_AGE).
    function _agedStaked(uint256 count) internal returns (uint256[] memory ids) {
        ids = _staked(count);
        vm.warp(block.timestamp + pool.exposed_minExitAge());
    }

    function _partial(uint256 id) internal {
        vm.prank(operator);
        pool.requestPartialWithdrawal{value: FEE}(id, 1, FEE);
    }

    /// @dev Review (a): a partial requested while the queue was covered makes the beacon chain
    ///      ignore an exit for that validator, so the forced path picks another one.
    function test_forced_skipsValidatorWithRecentPartial() public {
        _shortForcedExitDelay();
        uint256[] memory ids = _agedStaked(2);
        _partial(ids[0]);
        _queue(10 ether);
        vm.warp(block.timestamp + 1 hours);

        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(ids[0])), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(uint8(_status(ids[1])), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev Review (b): every candidate cooling down reverts with the earliest time one is free.
    function test_forced_allCoolingRevertsWithEarliestEligibleAt() public {
        _shortForcedExitDelay();
        uint256[] memory ids = _agedStaked(2);
        uint64 firstSlot = _currentSlot();
        _partial(ids[0]);
        vm.warp(block.timestamp + 10 minutes);
        _partial(ids[1]);
        _queue(10 ether);
        vm.warp(block.timestamp + 1 hours);

        uint64 freeAt = GENESIS_TIME + (firstSlot + PARTIAL_COOLDOWN_SLOTS) * SECONDS_PER_SLOT;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, freeAt));
        pool.triggerForcedExits{value: FEE}(1, FEE);

        vm.warp(freeAt);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(ids[0])), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(uint8(_status(ids[1])), uint8(IStakingPool.ValidatorStatus.Staked));
    }

    function test_forced_droppedExitCanBePickedAgain() public {
        _staked(1);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(pool.forcedExitCount(), 0);

        IStakingPool.OracleReport memory r = _reportAfter((5 + 225) * EPOCH_SECONDS);
        r.droppedExitValidatorIds = _one(0);
        _submit(r);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(pool.forcedExitCount(), 1);

        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(requests.requestCount(), 2);
    }

    /// @dev The beacon chain ignored the exit of the first validator: the next call takes another one,
    ///      and a new request for the first one does not count as an exit on its way.
    function test_forced_picksAnotherValidatorAfterADroppedExit() public {
        _staked(2);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        IStakingPool.OracleReport memory r = _reportAfter((5 + 225) * EPOCH_SECONDS);
        r.droppedExitValidatorIds = _one(0);
        _submit(r);

        vm.deal(operator, FEE);
        vm.prank(operator);
        pool.requestValidatorExits{value: FEE}(_one(0), FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(pool.forcedExitCount(), 1);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev Two validators the beacon chain never exits: the third one is asked after both were
    ///      dropped, however long the first one has rested.
    function test_forced_reachesEveryValidatorBeforeADroppedOne() public {
        _staked(3);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        for (uint256 id; id < 2; ++id) {
            vm.prank(bob);
            pool.triggerForcedExits{value: FEE}(1, FEE);
            assertEq(uint8(_status(id)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
            IStakingPool.OracleReport memory r = _reportAfter((5 + 225) * EPOCH_SECONDS);
            r.droppedExitValidatorIds = _one(id);
            _submit(r);
            vm.warp(block.timestamp + PARTIAL_COOLDOWN_SLOTS * SECONDS_PER_SLOT);
        }
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(2)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev The other validator still rests after a partial: the call waits for it and does not take
    ///      the one whose exit was dropped.
    function test_forced_waitsForARestingValidatorBeforeADroppedOne() public {
        _staked(2);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        IStakingPool.OracleReport memory r = _reportAfter((5 + 225) * EPOCH_SECONDS);
        r.droppedExitValidatorIds = _one(0);
        vm.deal(operator, FEE);
        vm.prank(operator);
        pool.requestPartialWithdrawal{value: FEE}(1, 1e9, FEE);
        uint256 readyAt = block.timestamp + PARTIAL_COOLDOWN_SLOTS * SECONDS_PER_SLOT;
        _submit(r);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, readyAt));
        pool.triggerForcedExits{value: FEE}(1, FEE);
        vm.warp(readyAt);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    function _setDrops(uint32 first, uint32 second, uint32 third) internal {
        pool.exposed_setDrops(0, first);
        pool.exposed_setDrops(1, second);
        pool.exposed_setDrops(2, third);
    }

    /// @dev Every validator had a dropped exit request: the one with the fewest is next, and each call
    ///      takes only validators with the same number.
    function test_forced_picksTheFewestDropsFirst() public {
        _staked(3);
        _queue(90 ether);
        vm.warp(block.timestamp + 3 days);
        _setDrops(2, 1, 1);
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        pool.triggerForcedExits{value: 3 * FEE}(3, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.Staked));
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        assertEq(uint8(_status(2)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(3, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev Each dropped request counts: a validator dropped twice comes after one dropped once.
    function test_forced_everyDropCounts() public {
        _staked(2);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        pool.exposed_setDrops(0, 1);
        pool.exposed_setDrops(1, 1);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        IStakingPool.OracleReport memory r = _reportAfter((5 + 225) * EPOCH_SECONDS);
        r.droppedExitValidatorIds = _one(0);
        _submit(r);
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev The named time is that of the validator with the fewest drops, also when it is young and
    ///      its rest after a partial ends later than its age.
    function test_forced_namesTheTimeOfTheFewestDrops() public {
        _staked(3);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        _setDrops(1, 0, 1);
        uint64 slot = uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
        pool.exposed_setLastPartialSlot(0, slot - 100);
        pool.exposed_setLastPartialSlot(1, slot);
        pool.exposed_setStakedAt(1, uint64(block.timestamp - 1 hours));
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ForcedExitNotAllowed.selector,
                GENESIS_TIME + (slot + PARTIAL_COOLDOWN_SLOTS) * SECONDS_PER_SLOT
            )
        );
        pool.triggerForcedExits{value: FEE}(1, FEE);
    }

    /// @dev A new validator is too young to exit. The others do not wait for it.
    function test_forced_doesNotWaitForAYoungValidator() public {
        _staked(3);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        _setDrops(1, 1, 0);
        pool.exposed_setStakedAt(2, uint64(block.timestamp));
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev One of two equal validators rests after a partial: the other one is taken. If both rest,
    ///      the error names the time when the first of them is ready.
    function test_forced_restingValidatorHoldsBackOnlyMoreDrops() public {
        _staked(3);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        _setDrops(1, 1, 2);
        uint64 slot = uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
        pool.exposed_setLastPartialSlot(0, slot);
        uint256 snapshot = vm.snapshotState();
        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(1)), uint8(IStakingPool.ValidatorStatus.ExitRequested));

        vm.revertToState(snapshot);
        pool.exposed_setLastPartialSlot(1, slot - 100);
        uint256 readyAt = GENESIS_TIME + (slot - 100 + PARTIAL_COOLDOWN_SLOTS) * SECONDS_PER_SLOT;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ForcedExitNotAllowed.selector, readyAt));
        pool.triggerForcedExits{value: FEE}(1, FEE);
    }

    /// @dev The key that reuses the slot of a removed one starts without drops.
    function test_stake_startsWithoutDrops() public {
        _staked(1);
        pool.exposed_setDrops(0, 1);
        pool.exposed_setValidatorStatus(0, IStakingPool.ValidatorStatus.Confirmed);
        _deposit(alice, 60 ether);
        vm.prank(operator);
        pool.stake(_one(0));
        vm.warp(block.timestamp + 3 days);
        vm.deal(operator, FEE);
        vm.prank(operator);
        pool.requestValidatorExits{value: FEE}(_one(0), FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    /// @dev Undoing a wrong exited listing is no ignored request: a new exit request counts at once.
    function test_requestExit_countsAfterAWrongExitedListingWasUndone() public {
        _staked(1);
        vm.warp(block.timestamp + 3 days);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.exitedValidatorIds = _one(0);
        _submit(r);
        r = _reportAfter((5 + 225) * EPOCH_SECONDS);
        r.droppedExitValidatorIds = _one(0);
        _submit(r);
        vm.deal(operator, FEE);
        vm.prank(operator);
        pool.requestValidatorExits{value: FEE}(_one(0), FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    function test_forced_worksWhilePausedAndHeld() public {
        _staked(1);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        pool.exposed_setDepositsPaused(true);
        pool.exposed_setReportsPaused(true);
        pool.exposed_setHeld(keccak256("held"), 1);

        vm.prank(bob);
        pool.triggerForcedExits{value: FEE}(1, FEE);
        assertEq(uint8(_status(0)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    function test_forced_feeRulesApply() public {
        _staked(2);
        _queue(40 ether);
        vm.warp(block.timestamp + 3 days);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.InsufficientFeeValue.selector, 2 * FEE, FEE));
        pool.triggerForcedExits{value: FEE}(2, FEE);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ExitFeeAboveLimit.selector, FEE, FEE - 1));
        pool.triggerForcedExits{value: 1 ether}(2, FEE - 1);
    }

    /// @dev A11: worst case for the linear scan. `keys - 1` Staked validators in the partial cooldown
    ///      before the only eligible one, so three words are read for each.
    function _forcedGasWorstCase(uint32 keys) internal returns (uint256 used) {
        pool.exposed_setParams(_defaultsWith(keys + 1));
        _staked(1);
        _queue(10 ether);
        vm.warp(block.timestamp + 3 days);
        pool.exposed_setValidatorStatus(0, IStakingPool.ValidatorStatus.Exited);
        for (uint256 left = keys - 1; left > 0;) {
            uint256 batch = left < 100 ? left : 100;
            _staked(batch);
            left -= batch;
        }
        _staked(1); // id `keys`: the eligible one, aged below
        pool.exposed_setStakedAt(keys, 0);
        uint64 slot = uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
        for (uint256 id = 1; id < keys; ++id) {
            pool.exposed_setStakedAt(id, 0);
            pool.exposed_setLastPartialSlot(id, slot);
        }
        assertEq(pool.validatorCount(), keys + 1);

        vm.prank(bob);
        uint256 gasBefore = gasleft();
        pool.triggerForcedExits{value: FEE}(1, FEE);
        used = gasBefore - gasleft();
        assertEq(uint8(_status(keys)), uint8(IStakingPool.ValidatorStatus.ExitRequested));
    }

    function test_forced_gasAtThousandKeys() public {
        uint256 used = _forcedGasWorstCase(1000);
        console.log("triggerForcedExits gas, 1000 keys scanned:", used);
        assertLt(used, FORCED_GAS_CAP_AT_1000_KEYS);
    }

    /// @dev MAX_VETTED_KEY_LIMIT (1 500) keeps the worst case under 60 % of the EIP-7825
    ///      transaction gas cap (2^24), the binding limit on a chain with Osaka active.
    function test_forced_gasAtVettedKeyCeiling() public {
        uint256 used = _forcedGasWorstCase(1499); // 1 500 slots, the most a pool can have
        console.log("triggerForcedExits gas, 1500 keys scanned:", used);
        assertLt(used, TX_GAS_CAP * 60 / 100);
    }
}
