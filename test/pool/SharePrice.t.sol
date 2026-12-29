// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 4.2 and 5.5: the price of the free shares while tickets wait, and the rise bound.
contract SharePriceTest is PoolFixture {
    uint256 internal constant SHARES = 1e30;

    function setUp() public override {
        super.setUp();
        pool.exposed_setCommissionBps(0);
        _deposit(alice, 99 ether);
        _deposit(bob, 400 ether);
        vm.warp(block.timestamp + 7 days); // past the early-exit window
    }

    function _requestAll(address account) internal returns (uint256 id) {
        uint256 shares = pool.sharesOf(account);
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    /// @dev 10 validators' worth of stake, so tickets can wait for exits.
    function _stake10() internal {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(10, 1);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        for (uint256 i; i < 10; ++i) {
            pool.exposed_setValidatorStatus(i, IStakingPool.ValidatorStatus.Staked);
        }
        pool.exposed_moveBufferToCl(320 ether);
        pool.exposed_setStakedValidators(10);
    }

    /// @dev Rewards a ticket cannot get count for the free shares at once, so a deposit pays for them.
    function test_depositAfterRewards_paysForWhatTicketsGaveUp() public {
        _stake10();
        uint256 id = _requestAll(bob);
        pool.exposed_setClBalanceGwei(325e9); // 5 CMU of rewards; bob's ticket gets none
        uint256 aliceValue = pool.convertToAssets(pool.sharesOf(alice));
        assertApproxEqAbs(aliceValue, 99 ether + 5 ether * uint256(99) / 100, 1e6);

        address carol = makeAddr("carol");
        vm.deal(carol, 5000 ether);
        uint256 shares = _deposit(carol, 5000 ether);
        pool.exposed_finalizeUpTo(id);
        assertEq(pool.getWithdrawalRequest(id).assets, 400 ether);
        assertApproxEqAbs(pool.convertToAssets(shares), 5000 ether, 1e6, "no part of earlier rewards");
        assertApproxEqAbs(pool.convertToAssets(pool.sharesOf(alice)), aliceValue, 1e6);
    }

    /// @dev Tickets paid from the buffer allow no rise; the bound is that of the free shares.
    function test_riseBound_ignoresTicketsThatWaitInTheBuffer() public {
        _requestAll(bob);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = 50e9;
        _submit(r);
        uint256 limit = uint256(100 ether) * 1500 * (8 days) / (10_000 * 365 days);
        limit = limit * 7 / 8; // MAX_REPORT_GAP: 7 days count
        assertApproxEqAbs(pool.totalAssets(), 500 ether + limit, 1);
        assertApproxEqAbs(pool.poolSummary().unrecognisedAssets, 50 ether - limit, 1);
    }

    /// @dev Tickets that wait for validators still earn, for the free shares: the bound is that of the
    ///      stake. A ticket that waits in the buffer does not add to it.
    function test_riseBound_isThatOfTheStakeWhileTicketsWait() public {
        _stake10();
        _requestAll(bob);
        address carol = makeAddr("carol");
        vm.deal(carol, 1000 ether);
        _deposit(carol, 1000 ether);
        _requestAll(carol);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        uint256 limit = uint256(320 ether) * 1500 * (7 days) / (10_000 * 365 days); // 320 staked, 100 free
        r.clBalanceGwei += uint64(limit / 1e9) + 1e9;
        _submit(r);
        assertApproxEqAbs(pool.poolSummary().unrecognisedAssets, 1 ether, 1e9);
        assertApproxEqAbs(pool.convertToAssets(pool.sharesOf(alice)), 99 ether + limit * 99 / 100, 1e10);
    }

    /// @dev A large deposit in the buffer allows a larger rise, but that rise is not stake: when the
    ///      deposit leaves, the price of the others rises by what 10 validators can earn.
    function test_stake_growsByNoMoreThanItCanEarn() public {
        _stake10();
        _requestAll(bob);
        address carol = makeAddr("carol");
        vm.deal(carol, 1_000_000 ether);
        _deposit(carol, 1_000_000 ether);
        _submitGain(1000e9);
        assertGt(pool.totalAssets(), 1_000_900 ether);

        uint256 price = pool.convertToAssets(SHARES);
        _submitGain(1000e9);
        _requestAll(carol);
        uint256 earned = uint256(322 ether) * 1500 * (1 days) / (10_000 * 365 days); // 320, plus 8 days
        assertLe(pool.convertToAssets(SHARES) - price, price * earned / 99 ether);
    }

    /// @dev CMU sent to the pool is not in the price at once, but it does not lower the stake either.
    function test_stake_isNotLoweredByAGift() public {
        _stake10();
        _requestAll(bob);
        pool.exposed_setClBalanceGwei(960e9); // compounded to three times the deposits
        uint256 capBefore = pool.exposed_stakeCap();
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        vm.deal(address(pool), address(pool).balance + 900 ether);
        r.elReceivedWei = 900 ether;
        _submit(r);
        assertGt(pool.poolSummary().unrecognisedAssets, 890 ether);
        _submitGain(0);
        assertGe(pool.exposed_stakeCap(), capBefore);
    }

    /// @dev The counts come from the oracle's lists, so they do not move the bound.
    function test_stake_doesNotFollowTheValidatorCounts() public {
        _stake10();
        _requestAll(bob);
        pool.exposed_setStakedValidators(1000);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        uint256 limit = uint256(320 ether) * 1500 * (7 days) / (10_000 * 365 days);
        r.clBalanceGwei += 100e9;
        _submit(r);
        assertApproxEqAbs(pool.poolSummary().unrecognisedAssets, 100 ether - limit, 1);
    }

    /// @dev CMU came back from 9 of 10 validators, but the reports keep their balance. The price follows
    ///      what is left.
    function test_riseBound_leavesOutStakeWhoseCmuArrived() public {
        _stake10();
        _requestAll(bob);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        vm.deal(address(pool), address(pool).balance + 288 ether);
        r.elReceivedWei = 288 ether;
        _submit(r);
        uint256 left = 32 ether + uint256(320 ether) * 1500 * (7 days) / (10_000 * 365 days);
        assertEq(pool.exposed_priceStakeCap(), left);

        uint256 free = pool.totalAssets() - 400 ether;
        uint256 pre = pool.totalAssets();
        _submitGain(100e9);
        assertApproxEqAbs(pool.totalAssets() - pre, free * 1500 * (1 days) / (10_000 * 365 days), 1);
    }

    /// @dev The same when the reports do not mention the CMU that arrived: the pool sees its own balance.
    function test_riseBound_leavesOutCmuThatNoReportPassedOn() public {
        _stake10();
        _requestAll(bob);
        vm.deal(address(pool), address(pool).balance + 288 ether);
        uint256 pre = pool.totalAssets();
        _submitGain(100e9);
        uint256 rise = uint256(100 ether) * 1500 * (7 days) / (10_000 * 365 days); // 100 free, 32 staked
        assertApproxEqAbs(pool.totalAssets() - pre, rise, 1);
        uint256 cap = 320 ether + uint256(32 ether) * 1500 * (7 days) / (10_000 * 365 days);
        assertEq(pool.exposed_priceStakeCap(), cap, "only CMU that a report passes on lowers it for good");

        pre = pool.totalAssets();
        _submitGain(100e9);
        assertApproxEqAbs(pool.totalAssets() - pre, (pre - 400 ether) * 1500 * (1 days) / (10_000 * 365 days), 1);
    }

    /// @dev A large deposit that leaves early after an exit: the price of the others rises by what the
    ///      validators that are left can earn.
    function test_priceLimit_followsTheStakeThatIsLeft() public {
        _stake10();
        _requestAll(bob);
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        vm.deal(address(pool), address(pool).balance + 288 ether);
        r.elReceivedWei = 288 ether;
        _submit(r);
        address carol = makeAddr("carol");
        vm.deal(carol, 1000 ether);
        _deposit(carol, 1000 ether);
        uint256 price = pool.convertToAssets(SHARES);
        _submitGain(100e9);
        _requestAll(carol);
        // The bound of 1100 free CMU at the report. What 33 CMU earn is less, also for 100 CMU alone.
        assertLe(pool.convertToAssets(SHARES) - price, price * 1500 * (1 days) / (10_000 * 365 days) + 1e9);
        _submitGain(0);
        assertLt(pool.exposed_priceStakeCap(), 33 ether, "stays down in later reports");
    }

    /// @dev The same when the report leaves out the CMU that arrived.
    function test_priceLimit_leavesOutCmuThatNoReportPassedOn() public {
        _stake10();
        _requestAll(bob);
        _submitGain(0);
        address carol = makeAddr("carol");
        vm.deal(carol, 1000 ether);
        _deposit(carol, 1000 ether);
        vm.deal(address(pool), address(pool).balance + 288 ether);
        uint256 price = pool.convertToAssets(SHARES);
        _submitGain(100e9);
        _requestAll(carol);
        assertLe(pool.convertToAssets(SHARES) - price, price * 1500 * (1 days) / (10_000 * 365 days) + 1e9);
    }

    /// @dev A loss lowers both caps with the stake.
    function test_stakeCaps_fallWithALoss() public {
        _stake10();
        _submitGain(-10e9);
        _submitGain(0);
        uint256 cap = 310 ether + uint256(310 ether) * 1500 * (1 days) / (10_000 * 365 days);
        assertEq(pool.exposed_stakeCap(), cap);
        assertEq(pool.exposed_priceStakeCap(), cap);
    }

    /// @dev Real deposits: each one adds to the cap, and a report adds what the stake can earn.
    function test_stakeCap_isDepositsPlusWhatTheyCanEarn() public {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(2, 1);
        uint256[] memory ids = new uint256[](2);
        ids[1] = 1;
        vm.startPrank(operator);
        pool.addValidators(pubkeys, signatures);
        pool.predeposit(ids);
        vm.stopPrank();
        assertEq(pool.exposed_stakeCap(), 2 ether);

        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = 2e9;
        r.clProcessedDepositsGwei = 2e9;
        r.confirmedValidatorIds = ids;
        _submit(r);
        uint256 cap = 2 ether + uint256(2 ether) * 1500 * (7 days) / (10_000 * 365 days);
        assertEq(pool.exposed_stakeCap(), cap);

        vm.prank(operator);
        pool.stake(ids);
        assertEq(pool.exposed_stakeCap(), cap + 62 ether);
        assertEq(pool.exposed_priceStakeCap(), cap + 62 ether);
        _submitGain(0);
        assertEq(pool.exposed_stakeCap(), 64 ether + uint256(64 ether) * 1500 * (1 days) / (10_000 * 365 days));
    }

    /// @dev The older ticket gave up rewards, so the pool still covers all tickets together, but not
    ///      the newer one.
    function test_deposit_waitsWhileOnlyTheNewerTicketSharesALoss() public {
        _stake10();
        uint256 older = _requestAll(bob);
        pool.exposed_setClBalanceGwei(330e9);
        uint256 shares = pool.sharesOf(alice) / 2;
        vm.prank(alice);
        uint256 newer = pool.requestWithdraw(shares);
        pool.exposed_setClBalanceGwei(329e9);
        address carol = makeAddr("carol");
        vm.deal(carol, 1000 ether);
        vm.prank(carol);
        vm.expectRevert(IStakingPool.TicketsNotCovered.selector);
        pool.deposit{value: 1000 ether}();

        pool.exposed_setClBalanceGwei(0); // every validator left
        vm.deal(address(pool), 509 ether);
        pool.exposed_setAccountedBalance(pool.exposed_accountedBalance() + 329 ether);
        pool.exposed_finalizeUpTo(older);
        vm.prank(carol);
        vm.expectRevert(IStakingPool.TicketsNotCovered.selector);
        pool.deposit{value: 1000 ether}();
        pool.exposed_finalizeUpTo(newer);
        _deposit(carol, 1000 ether);
    }

    /// @dev After a loss that tickets share, the price can be too low, so nobody buys at it.
    function test_deposit_waitsWhileTicketsShareALoss() public {
        _stake10();
        uint256 first = _requestAll(bob);
        pool.exposed_setClBalanceGwei(340e9); // for the free shares
        uint256 second = _requestAll(alice);
        address carol = makeAddr("carol");
        vm.deal(carol, 1001 ether);
        _deposit(carol, 1 ether);
        pool.exposed_setClBalanceGwei(339e9);
        vm.prank(carol);
        vm.expectRevert(IStakingPool.TicketsNotCovered.selector);
        pool.deposit{value: 1000 ether}();

        pool.exposed_setClBalanceGwei(0); // every validator left
        vm.deal(address(pool), pool.exposed_accountedBalance() + 339 ether);
        pool.exposed_setAccountedBalance(pool.exposed_accountedBalance() + 339 ether);
        pool.exposed_finalizeUpTo(first);
        assertGt(pool.convertToAssets(pool.getWithdrawalRequest(second).shares), 110 ether);
        pool.exposed_finalizeUpTo(second);
        _deposit(carol, 100 ether);
    }

    /// @dev Commission is part of the rewards also when almost all shares wait in the queue and a loss
    ///      took what the few free shares had: tickets do not pay for it.
    function test_commission_isPartOfTheRewardsWhileMostSharesWait() public {
        PoolDefaults memory d = _defaults();
        d.maxRewardAprBps = 200_000; // so one report can carry each step
        pool.exposed_setParams(d);
        _stake10();
        pool.exposed_setCommissionBps(1000);
        uint256 first = _requestAll(bob);
        _submitGain(8e9);
        _submitGain(8e9);
        address carol = makeAddr("carol");
        vm.deal(carol, 200 ether);
        _deposit(carol, 200 ether);
        _requestAll(carol);
        _requestAll(alice);
        _requestAll(recipient);
        int256 free = int256(pool.totalAssets()) - int256(pool.exposed_pendingWithdrawalAssets());
        _submitGain(-int64((free + 10 ether) / 1e9));
        assertFalse(pool.poolSummary().isReportHeld);
        uint256 short = pool.exposed_pendingWithdrawalAssets() - pool.totalAssets();
        uint256 income = short * 10 / 9 / 1e9 + 1000;
        _submitGain(int64(uint64(income)));
        assertEq(pool.poolSummary().unrecognisedAssets, 0);
        uint256 minted = pool.convertToAssets(pool.sharesOf(recipient));
        assertLe(minted, income * 1e9 / 10 + 1e9, "at most 10 % of the rewards");
        assertGt(pool.convertToAssets(pool.getWithdrawalRequest(first).shares), 395 ether);
    }

    /// @dev A large deposit raises the bound for that report, not the commission.
    function test_commission_onlyOnWhatTheStakeCanEarn() public {
        _stake10();
        pool.exposed_setCommissionBps(1000);
        _submitGain(0);
        address carol = makeAddr("carol");
        vm.deal(carol, 50_000 ether);
        _deposit(carol, 50_000 ether);
        _submitGain(20e9);
        assertEq(pool.poolSummary().unrecognisedAssets, 0, "within the bound of all assets");
        uint256 earned = uint256(320 ether) * 1500 * 1 days / (10_000 * 365 days);
        assertApproxEqRel(pool.convertToAssets(pool.sharesOf(recipient)), earned / 10, 1e15);
    }

    function _submitGain(int64 gwei_) internal {
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = uint64(int64(r.clBalanceGwei) + gwei_);
        _submit(r);
    }

    /// @dev Requests and finalizations, with a loss or a gain in between, never lower the price of
    ///      the other shares, and the pool can always pay what all shares are worth.
    function testFuzz_requestsAndFinalizationNeverLowerThePrice(uint256 part, uint256 clGwei, uint256 newDeposit)
        public
    {
        _stake10();
        uint256 aliceShares = pool.sharesOf(alice);
        vm.prank(alice);
        pool.requestWithdraw(bound(part, aliceShares / 100, aliceShares));
        pool.exposed_setClBalanceGwei(uint64(bound(clGwei, 0, 640e9)));
        _assertCovered();
        address carol = makeAddr("carol");
        vm.deal(carol, 10_000 ether);
        uint256 price = pool.convertToAssets(SHARES);
        newDeposit = bound(newDeposit, MIN_DEPOSIT, 10_000 ether);
        vm.prank(carol);
        try pool.deposit{value: newDeposit}() {}
        catch (bytes memory reason) {
            assertEq(bytes4(reason), IStakingPool.TicketsNotCovered.selector);
        }
        assertGe(pool.convertToAssets(SHARES), price, "deposit");

        price = pool.convertToAssets(SHARES);
        uint256 id = _requestAll(bob);
        assertGe(pool.convertToAssets(SHARES) + SHARES / 1e18, price, "request");
        _assertCovered();
        price = pool.convertToAssets(SHARES);
        pool.exposed_finalizeUpTo(id);
        assertGe(pool.convertToAssets(SHARES) + SHARES / 1e18, price, "finalization");
        _assertCovered();
    }

    /// @dev Free shares at the price plus every ticket at min(maxAssets, value) fit in totalAssets.
    function _assertCovered() internal view {
        uint256 free = pool.totalShares();
        uint256 owed;
        for (uint256 id = pool.lastFinalizedRequestId() + 1; id < pool.nextRequestId(); ++id) {
            IStakingPool.WithdrawalRequest memory r = pool.getWithdrawalRequest(id);
            uint256 value = pool.convertToAssets(r.shares);
            owed += value < r.maxAssets ? value : r.maxAssets;
            free -= r.shares;
        }
        assertLe(owed + pool.convertToAssets(free), pool.totalAssets(), "claims above the pool's value");
    }
}
