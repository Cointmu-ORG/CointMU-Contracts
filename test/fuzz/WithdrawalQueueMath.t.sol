// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev WithdrawalQueue repeats PoolShares' share-to-assets formula (the pool's own copy is
///      `_toAssets`, reached through `convertToAssets`). This pins the two copies together.
contract WithdrawalQueueMathTest is PoolFixture {
    uint256 internal constant MAX_AMOUNT = 100_000 ether;
    uint256 internal constant MAX_GAIN_BPS = 15_000;
    /// @dev Least value of a partial request (spec 6.1).
    uint256 internal constant MIN_WITHDRAWAL = 0.1 ether;

    address internal provider = makeAddr("liquidityProvider");

    function _request(address account, uint256 shares) internal returns (uint256 id) {
        vm.prank(account);
        id = pool.requestWithdraw(shares);
    }

    /// @dev Moves `bps` of the buffer to the CL (whole gwei), then sets the CL to `clBps` of it.
    function _stakeAndRevalue(uint256 bps, uint256 clBps) internal {
        uint256 staked = (pool.exposed_bufferedAssets() * bps / 10_000) / 1 gwei * 1 gwei;
        pool.exposed_moveBufferToCl(staked);
        pool.exposed_setClBalanceGwei(uint64(staked / 1 gwei * clBps / 10_000));
    }

    function _expected(uint256 id) internal view returns (uint256) {
        uint256 shares = pool.getWithdrawalRequest(id).shares;
        return Math.min(pool.getWithdrawalRequest(id).maxAssets, pool.convertToAssets(shares));
    }

    /// @notice A ticket's assets equal min(maxAssets, PoolShares._toAssets(shares)) in the state
    ///         just before it is finalized, whether it is finalized alone or after another ticket
    ///         in the same call (the library keeps its own running totalAssets).
    function testFuzz_finalizedAssetsMatchPoolShareMath(
        uint256 aliceIn,
        uint256 bobIn,
        uint256 alicePart,
        uint256 bobPart,
        uint256 gainBps,
        uint256 lossBps
    ) public {
        uint256 aliceShares = _deposit(alice, bound(aliceIn, MIN_DEPOSIT, MAX_AMOUNT));
        uint256 bobShares = _deposit(bob, bound(bobIn, MIN_DEPOSIT, MAX_AMOUNT));
        vm.warp(block.timestamp + 7 days); // past the early-exit window, so maxAssets is the share value
        // a price above 1 before the requests, so the share math rounds
        _stakeAndRevalue(5000, bound(gainBps, 10_000, MAX_GAIN_BPS));
        uint256 minShares = pool.convertToShares(MIN_WITHDRAWAL) + VIRTUAL;
        uint256 first = _request(alice, bound(alicePart, minShares, aliceShares));
        uint256 second = _request(bob, bound(bobPart, minShares, bobShares));
        // a loss after the requests, so the tickets take the value now, not maxAssets
        uint64 cl = uint64(uint256(pool.poolSummary().clBalanceGwei) * bound(lossBps, 0, 10_000) / 10_000);
        pool.exposed_setClBalanceGwei(cl);
        uint256 liquidity = pool.getWithdrawalRequest(first).maxAssets + pool.getWithdrawalRequest(second).maxAssets;
        vm.deal(provider, liquidity + MIN_DEPOSIT);
        _deposit(provider, liquidity + MIN_DEPOSIT);
        uint256 snapshot = vm.snapshotState();

        uint256 expectedFirst = _expected(first);
        pool.exposed_finalizeUpTo(first);
        uint256 expectedSecond = _expected(second);
        pool.exposed_finalizeUpTo(second);
        assertEq(pool.getWithdrawalRequest(first).assets, expectedFirst, "first ticket, alone");
        assertEq(pool.getWithdrawalRequest(second).assets, expectedSecond, "second ticket, alone");
        uint256 totalAfter = pool.totalAssets();

        vm.revertToState(snapshot);
        pool.exposed_finalizeUpTo(second);
        assertEq(pool.getWithdrawalRequest(first).assets, expectedFirst, "first ticket, one call");
        assertEq(pool.getWithdrawalRequest(second).assets, expectedSecond, "second ticket, one call");
        assertEq(pool.totalAssets(), totalAfter, "totalAssets after both");
    }
}
