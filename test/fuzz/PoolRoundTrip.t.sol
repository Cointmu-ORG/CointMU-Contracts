// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolRoundTripFuzzTest is PoolFixture {
    /// @dev Rounding favours the pool: a deposit followed by a full withdrawal never returns more
    ///      than was put in, whatever the share price was before.
    function testFuzz_depositThenWithdraw_neverReturnsMore(uint256 amount, uint64 priorRewardsGwei, uint256 bobAmount)
        public
    {
        amount = bound(amount, MIN_DEPOSIT, 100_000 ether);
        bobAmount = bound(bobAmount, MIN_DEPOSIT, 100_000 ether);
        priorRewardsGwei = uint64(bound(priorRewardsGwei, 0, 10_000e9));
        _deposit(bob, bobAmount);
        pool.exposed_setClBalanceGwei(priorRewardsGwei);

        uint256 shares = _deposit(alice, amount);
        vm.prank(alice);
        uint256 requestId = pool.requestWithdraw(shares);
        pool.exposed_finalizeUpTo(requestId);

        uint256 before = alice.balance;
        vm.prank(alice);
        pool.claim(requestId);
        assertLe(alice.balance - before, amount);
    }
}
