// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev Spec 4.2 and 5.5: large deposits that leave within days change neither the commission nor
///      the rewards of the holders who stay. Each value change goes through a report.
contract ShortDepositsTest is PoolFixture {
    uint32 internal constant HIGH_APR_BPS = 106_000;
    uint32 internal constant MAINNET_APR_BPS = 1500;
    uint256 internal constant VISIT = 1000 ether;
    address internal visitor = makeAddr("visitor");
    /// Value of the commission shares when they were minted, over all reports.
    uint256 internal charged;

    /// @dev Of 1000 CMU, 950 wait for validators to exit.
    function _setUpWaitingStake(uint32 aprBps, uint16 commissionBps) internal returns (uint256 id) {
        _setParams(aprBps, commissionBps);
        _deposit(alice, 950 ether);
        _deposit(bob, 49 ether);
        vm.warp(block.timestamp + 7 days);
        _report(0, 0, 0);
        _stake(30);
        id = _requestAll(alice);
        vm.deal(visitor, 8 * VISIT);
    }

    function _setParams(uint32 aprBps, uint16 commissionBps) internal {
        PoolDefaults memory d = _defaults();
        d.maxRewardAprBps = aprBps;
        d.vettedKeyLimit = 1500;
        pool.exposed_setParams(d);
        pool.exposed_setCommissionBps(commissionBps);
    }

    function _stake(uint256 count) internal {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(count, 1);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        for (uint256 i; i < count; ++i) {
            pool.exposed_setValidatorStatus(i, IStakingPool.ValidatorStatus.Staked);
        }
        pool.exposed_moveBufferToCl(count * 32 ether);
        pool.exposed_setStakedValidators(uint32(count));
    }

    function _requestAll(address account) internal returns (uint256 id) {
        uint256 shares = pool.sharesOf(account);
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    /// @dev One day later: `rewards` on the CL, `income` on the EL, tickets finalized up to `id`.
    function _report(uint256 rewards, uint256 income, uint256 id) internal {
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        vm.deal(address(pool), address(pool).balance + income);
        r.elReceivedWei = income;
        r.clBalanceGwei += uint64(rewards / 1 gwei);
        r.finalizeUpToRequestId = id;
        _submitAndCount(r);
    }

    function _submitAndCount(IStakingPool.OracleReport memory r) internal {
        uint256 owned = pool.sharesOf(recipient);
        _submit(r);
        charged += pool.convertToAssets(pool.sharesOf(recipient) - owned);
    }

    /// @dev Each day the visitor deposits, a report lands, and it requests everything back.
    function _visitDaily(uint256 visit, uint256 numDays, uint256 id, uint256 dailyRewards, uint256 firstIncome)
        internal
    {
        for (uint256 i; i < numDays; ++i) {
            _deposit(visitor, visit);
            _report(dailyRewards, i == 0 ? firstIncome : 0, id);
            if (i > 0) {
                vm.prank(visitor);
                pool.claim(id);
            }
            id = _requestAll(visitor);
        }
        uint256 cl = uint256(pool.exposed_clBalanceGwei()) * 1 gwei;
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        vm.deal(address(pool), address(pool).balance + cl);
        (r.elReceivedWei, r.clBalanceGwei, r.finalizeUpToRequestId) = (cl, 0, id);
        _submitAndCount(r);
    }

    function test_commission_onceOnValueThatLeaversGiveBack() public {
        uint256 id = _setUpWaitingStake(HIGH_APR_BPS, 1000);
        _visitDaily(2 * VISIT, 14, id, 0, 50 ether);
        uint256 commission = pool.convertToAssets(pool.sharesOf(recipient));
        assertGt(commission, 4 ether, "10 % of 50 CMU, less what still waits");
        assertLt(commission, 6 ether, "10 % of 50 CMU, plus growth of the shares");
    }

    /// @dev A deposit about as large as the stake: the first commission shares grow while the rest of
    ///      the 50 CMU waits to be recognised, but the charge itself stays 10 %.
    function test_commission_chargedOnceWhileValueWaits() public {
        uint256 id = _setUpWaitingStake(HIGH_APR_BPS, 1000);
        _visitDaily(VISIT, 14, id, 0, 50 ether);
        assertGt(charged, 4 ether, "10 % of 50 CMU, less what still waits");
        assertLe(charged, 5 ether, "10 % of 50 CMU");
        assertLt(pool.convertToAssets(pool.sharesOf(recipient)), 7.5 ether, "with growth of the shares");
    }

    function test_rewards_reachHoldersWhileLargeDepositsComeAndGo() public {
        uint256 id = _setUpWaitingStake(MAINNET_APR_BPS, 0);
        _visitDaily(VISIT, 28, id, 0.26 ether, 0);
        assertApproxEqAbs(pool.poolSummary().unrecognisedAssets, 0, 1e9);
        uint256 kept = pool.convertToAssets(pool.sharesOf(bob) + pool.deadShares());
        assertApproxEqAbs(kept, 50 ether + 28 * 0.26 ether, 1e9);
    }

    /// @dev One report brings the exits, their CMU and the rewards, and pays the ticket.
    function test_rewards_reachHoldersWhenTheStakeLeavesInTheSameReport() public {
        uint256 id = _setUpWaitingStake(MAINNET_APR_BPS, 0);
        uint256 rewards = 6 * 0.26 ether;
        uint256 cl = uint256(pool.exposed_clBalanceGwei()) * 1 gwei + rewards;
        _deposit(visitor, VISIT);
        IStakingPool.OracleReport memory r = _reportAfter(6 days);
        vm.deal(address(pool), address(pool).balance + cl);
        (r.elReceivedWei, r.clBalanceGwei, r.finalizeUpToRequestId) = (cl, 0, id);
        r.exitedValidatorIds = new uint256[](30);
        for (uint256 i; i < 30; ++i) {
            r.exitedValidatorIds[i] = i;
        }
        _submit(r);
        _requestAll(visitor);
        uint256 kept = pool.convertToAssets(pool.sharesOf(bob) + pool.deadShares());
        assertApproxEqAbs(kept, 50 ether + rewards, 1e9);
    }

    /// @dev Rewards that stay on the validators earn too, and pay the full commission.
    function test_commission_fullRateWhileValidatorsCompound() public {
        _setParams(HIGH_APR_BPS, 1000);
        _deposit(alice, 1023 ether);
        vm.warp(block.timestamp + 7 days);
        _report(0, 0, 0);
        _stake(32);
        uint256 owned;
        uint256 rewards;
        for (uint256 i; i < 60; ++i) {
            owned = pool.sharesOf(recipient);
            rewards = uint256(pool.exposed_clBalanceGwei()) * 1 gwei * 70_600 / (10_000 * 365);
            _report(rewards, 0, 0);
        }
        uint256 commission = pool.convertToAssets(pool.sharesOf(recipient) - owned);
        assertApproxEqRel(commission, rewards / 10, 0.01e18);
    }

    /// @dev A ticket that is already paid does not keep deposits closed.
    function test_deposit_isOpenAfterTheQueueWasEmptied() public {
        _setUpWaitingStake(MAINNET_APR_BPS, 0);
        _changeCl(0.3 ether, 0);
        _requestPart(bob);
        _requestPart(bob);
        _changeCl(-0.1 ether, 0);
        uint256 last = _requestPart(bob);
        vm.deal(address(pool), address(pool).balance + 960 ether);
        pool.exposed_setAccountedBalance(pool.exposed_accountedBalance() + 960 ether);
        pool.exposed_setClBalanceGwei(0);
        _changeCl(0, last);
        assertEq(pool.exposed_pendingWithdrawalAssets(), 0);
        pool.exposed_setAccountedBalance(pool.exposed_accountedBalance() - 0.1 ether);
        _requestPart(bob);
        _deposit(visitor, 1 ether);
    }

    function _requestPart(address account) internal returns (uint256 id) {
        vm.prank(account);
        id = pool.requestWithdraw(1e21);
    }

    function _changeCl(int256 change, uint256 id) internal {
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei = uint64(uint256(int256(uint256(r.clBalanceGwei)) + change / 1 gwei));
        r.finalizeUpToRequestId = id;
        _submit(r);
    }

    /// @dev Leavers give up more than the loss while the report is held.
    function test_confirmedReport_neverRaisesThePrice() public {
        _setParams(HIGH_APR_BPS, 1000);
        _deposit(alice, 49 ether);
        vm.warp(block.timestamp + 7 days);
        _report(0, 0, 0);
        vm.deal(visitor, VISIT);
        _deposit(visitor, VISIT);
        _stake(31);
        for (uint256 i; i < 5; ++i) {
            _report(28 ether, 0, 0);
        }
        IStakingPool.OracleReport memory r = _reportAfter(1 days);
        r.clBalanceGwei -= 62e9;
        _submit(r);
        assertTrue(pool.poolSummary().isReportHeld);
        _requestAll(visitor);
        uint256 price = pool.convertToAssets(1e30);
        uint256 waiting = pool.poolSummary().unrecognisedAssets;

        vm.prank(guardian);
        pool.confirmHeldReport(r);
        assertLe(pool.convertToAssets(1e30), price);
        assertApproxEqAbs(pool.poolSummary().unrecognisedAssets, waiting - 62 ether, 1e9, "the loss came off");
    }

    /// @dev Value that is not in the price yet earns nothing, so it does not raise the commission either.
    function test_commission_ignoresValueThatIsNotRecognised() public {
        _setParams(MAINNET_APR_BPS, 1000);
        _deposit(alice, 999 ether);
        vm.warp(block.timestamp + 7 days);
        _report(0, 0, 0);
        _stake(10);
        _report(500 ether, 0, 0);
        uint256 owned = pool.sharesOf(recipient);
        _report(0, 0, 0);
        uint256 stakeCanEarn = uint256(321 ether) * MAINNET_APR_BPS / (10_000 * 365);
        uint256 commission = pool.convertToAssets(pool.sharesOf(recipient) - owned);
        assertGt(commission, 0);
        assertLe(commission, stakeCanEarn / 10);
    }

    /// @dev An early leaver gives its rewards back. Leaving in many parts raises the price of the
    ///      others no more than leaving in one part.
    function test_price_sameWhetherAnEarlyLeaverGoesInOnePartOrMany() public {
        _setParams(MAINNET_APR_BPS, 0);
        _deposit(alice, 399 ether);
        vm.warp(block.timestamp + 7 days);
        _report(0, 0, 0);
        _stake(10);
        vm.deal(visitor, 4 * VISIT);
        _deposit(visitor, 4 * VISIT);
        _report(500 ether, 0, 0);
        uint256 snapshot = vm.snapshotState();
        _requestAll(visitor);
        uint256 inOnePart = pool.convertToAssets(pool.sharesOf(alice));
        vm.revertToState(snapshot);
        uint256 part = pool.sharesOf(visitor) / 10;
        for (uint256 i; i < 9; ++i) {
            vm.prank(visitor);
            pool.requestWithdraw(part);
        }
        _requestAll(visitor);
        assertLe(pool.convertToAssets(pool.sharesOf(alice)), inOnePart + 1e6);
    }

    /// @dev The ticket with the highest price is paid; the next one still shares a loss.
    function test_deposit_waitsForTheNextTicketAfterTheHighestIsPaid() public {
        _setParams(MAINNET_APR_BPS, 0);
        _deposit(alice, 499 ether);
        _deposit(bob, 500 ether);
        vm.warp(block.timestamp + 7 days);
        _report(0, 0, 0);
        _stake(10);
        uint256 first = _requestPart(alice);
        _changeCl(-10 ether, 0);
        _requestAll(bob);
        _changeCl(-20 ether, first);
        assertEq(pool.lastFinalizedRequestId(), first);
        vm.deal(visitor, VISIT);
        vm.prank(visitor);
        vm.expectRevert(IStakingPool.TicketsNotCovered.selector);
        pool.deposit{value: VISIT}();
    }
}
