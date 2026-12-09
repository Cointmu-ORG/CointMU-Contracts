// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

contract PoolSharesTest is PoolFixture {
    function test_seed_mintsDeadSharesWithVirtualOffset() public view {
        // S = 0, A = 0 at seeding: shares = 1e18 * (0 + 1e3) / (0 + 1).
        assertEq(pool.deadShares(), SEED * VIRTUAL);
        assertEq(pool.sharesOf(DEAD), SEED * VIRTUAL);
        assertEq(pool.totalShares(), SEED * VIRTUAL);
        assertEq(pool.totalAssets(), SEED);
        assertEq(pool.virtualShares(), VIRTUAL);
        assertEq(pool.minDeposit(), MIN_DEPOSIT);
    }

    function test_deposit_mintsSharesRoundedDown() public {
        // Make A + 1 not divide evenly, so the floor matters.
        pool.exposed_setClBalanceGwei(7);
        uint256 supply = pool.totalShares();
        uint256 assetsBefore = pool.totalAssets();
        uint256 expected = (1 ether * (supply + VIRTUAL)) / (assetsBefore + 1);

        vm.expectEmit(true, false, false, true, address(pool));
        emit IStakingPool.Deposited(alice, 1 ether, expected);
        uint256 shares = _deposit(alice, 1 ether);

        assertEq(shares, expected);
        assertEq(pool.sharesOf(alice), expected);
        assertEq(pool.totalShares(), supply + expected);
        assertEq(pool.totalAssets(), assetsBefore + 1 ether);
        assertEq(pool.exposed_costBasis(alice), 1 ether);
        assertEq(pool.exposed_bufferedAssets(), SEED + 1 ether);
        assertLe(pool.convertToAssets(shares), 1 ether);
    }

    function test_deposit_revertsBelowMinDeposit() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.DepositTooSmall.selector, 1 ether - 1, 1 ether));
        pool.deposit{value: 1 ether - 1}();
    }

    function test_deposit_revertsWhenPaused() public {
        pool.exposed_setDepositsPaused(true);
        vm.prank(alice);
        vm.expectRevert(IStakingPool.DepositsPaused.selector);
        pool.deposit{value: 1 ether}();
    }

    function test_deposit_revertsOnZeroShares() public {
        pool.exposed_setMinDeposit(1);
        // Price above 1 wei per share: A + 1 > S + V once the CL holds 2000 CMU.
        pool.exposed_setClBalanceGwei(2000e9);
        vm.prank(alice);
        vm.expectRevert(IStakingPool.ZeroShares.selector);
        pool.deposit{value: 1}();
    }

    function test_receive_reverts() public {
        vm.prank(alice);
        (bool ok,) = address(pool).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_donation_doesNotMovePrice() public {
        _deposit(alice, 5 ether);
        uint256 assetsBefore = pool.totalAssets();
        uint256 valueBefore = pool.convertToAssets(1e21);

        vm.deal(address(pool), address(pool).balance + 10 ether);

        assertEq(pool.totalAssets(), assetsBefore);
        assertEq(pool.convertToAssets(1e21), valueBefore);
        assertEq(pool.convertToShares(1 ether), (1 ether * (pool.totalShares() + VIRTUAL)) / (assetsBefore + 1));
    }

    function test_totalAssets_sumsBufferClAndInFlight() public {
        pool.exposed_setClBalanceGwei(64e9);
        pool.exposed_setDepositedGwei(96e9, 64e9);
        // buffered 1 CMU + CL 64 CMU + in flight (96 - 64) CMU
        assertEq(pool.totalAssets(), 1 ether + 64 ether + 32 ether);
    }
}
