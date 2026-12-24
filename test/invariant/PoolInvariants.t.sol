// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {console} from "forge-std/console.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";
import {InflationHandler, PoolHandler} from "./PoolHandler.sol";

contract PoolInvariantsTest is PoolFixture {
    PoolHandler internal handler;

    function setUp() public override {
        super.setUp();
        address[] memory actors = new address[](3);
        actors[0] = alice;
        actors[1] = bob;
        actors[2] = makeAddr("carol");
        handler = new PoolHandler(pool, oracle, recipient, actors);
        targetContract(address(handler));
    }

    /// @dev Shows that runs reach applied reports, claims and commission mints.
    function afterInvariant() external view {
        console.log("applied reports", handler.appliedReports());
        console.log("cut rises", handler.cutRises());
        console.log("claims", handler.claims());
        console.log("commission mints", handler.commissionMints());
    }

    function invariant_assetsMatchTerms() public view {
        IStakingPool.PoolSummary memory s = pool.poolSummary();
        // The handler stakes by moving processed CL balance, so nothing is in flight.
        assertEq(pool.totalAssets() + s.unrecognisedAssets, s.bufferedAssets + uint256(s.clBalanceGwei) * 1e9);
        uint256 accounted = pool.exposed_accountedBalance();
        assertGe(address(pool).balance, accounted);
        assertGe(accounted, pool.exposed_reservedAssets());
    }

    /// @dev Whoever sends CMU, a report raises the value at most by the bound and is never held.
    function invariant_riseIsCutNeverHeld() public view {
        assertFalse(handler.ghostRiseAboveBound(), "rise above the bound recognised");
        assertFalse(handler.ghostRiseHeld(), "report held without a loss");
    }

    function invariant_sharesConserved() public view {
        uint256 sum = pool.sharesOf(DEAD) + pool.sharesOf(recipient);
        for (uint256 i; i < handler.actorCount(); ++i) {
            address actor = handler.actors(i);
            sum += pool.sharesOf(actor) + pool.exposed_escrowedShares(actor);
        }
        assertEq(pool.totalShares(), sum);
    }

    function invariant_reservedEqualsFinalizedUnclaimed() public view {
        uint256 sum;
        uint256 next = pool.nextRequestId();
        for (uint256 id = 1; id < next; ++id) {
            IStakingPool.WithdrawalRequest memory r = pool.getWithdrawalRequest(id);
            if (r.status == IStakingPool.WithdrawalStatus.Finalized) sum += r.assets;
        }
        assertEq(pool.exposed_reservedAssets(), sum);
    }

    function invariant_noOneWithdrawsMoreThanTheirShare() public view {
        assertFalse(handler.ghostClaimAboveTicket(), "claim above maxAssets or finalized value");
        assertLe(
            handler.ghostPaid(),
            handler.ghostDeposited() + handler.ghostRewardsOffered() + handler.ghostDonated() + SEED,
            "paid out more than ever came in"
        );
    }

    function invariant_commissionOnlyAboveHighWaterMark() public view {
        assertFalse(handler.ghostHighWaterMarkDropped(), "high-water mark decreased");
        assertFalse(handler.ghostCommissionBelowMark(), "commission minted below the mark");
        assertFalse(handler.ghostPriceAboveMark(), "a report left the price above the mark");
        assertEq(pool.highWaterMark(), handler.ghostMaxHighWaterMark());
    }
}

contract InflationInvariantsTest is PoolFixture {
    InflationHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new InflationHandler(pool, oracle, makeAddr("attacker"), makeAddr("victim"));
        targetContract(address(handler));
    }

    function invariant_inflationAttackFails() public view {
        assertLe(handler.attackerPaid(), handler.attackerDeposited() + handler.attackerDonated(), "attacker profited");
        assertFalse(handler.ghostVictimShortchanged(), "victim deposit lost more than one share");
    }
}
