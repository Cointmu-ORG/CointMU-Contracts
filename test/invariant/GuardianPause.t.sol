// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {PoolFixture} from "../utils/PoolFixture.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {HandlerBase} from "./PoolHandler.sol";

/// @dev A guardian that pauses whenever it can, and an owner that sometimes unpauses. Steps in
///      time are shorter than a cooldown, so two paused observations in a row are one pause.
contract GuardianHandler is HandlerBase {
    address internal immutable guardian;
    address internal immutable owner;

    uint256 public pausedSince;
    uint256 public lastSeenPaused;
    uint256 public longestPause;
    uint256 public shortestBreak = type(uint256).max;
    uint256 public pauses;

    constructor(PoolHarness pool_, address oracle_, address guardian_, address owner_) HandlerBase(pool_, oracle_) {
        (guardian, owner) = (guardian_, owner_);
    }

    function pause() external {
        vm.prank(guardian);
        try pool.pauseReports() {
            if (pauses++ != 0 && block.timestamp - lastSeenPaused < shortestBreak) {
                shortestBreak = block.timestamp - lastSeenPaused;
            }
            pausedSince = block.timestamp;
        } catch {}
        _observe();
    }

    function ownerUnpause(uint256 seed) external {
        if (seed % 8 != 0) return;
        vm.prank(owner);
        pool.unpauseReports();
    }

    function wait_(uint256 secondsLater) external {
        vm.warp(block.timestamp + bound(secondsLater, 1, 5 days));
        _observe();
    }

    function _observe() internal {
        if (!pool.reportsPaused()) return;
        lastSeenPaused = block.timestamp;
        if (block.timestamp - pausedSince > longestPause) longestPause = block.timestamp - pausedSince;
    }
}

/// @notice The guardian alone can never stop reports for longer than its pause, nor chain pauses
///         (spec 12.1).
contract GuardianPauseInvariants is PoolFixture {
    GuardianHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new GuardianHandler(pool, oracle, guardian, owner);
        targetContract(address(handler));
    }

    function invariant_guardianPauseIsBounded() public view {
        assertLt(handler.longestPause(), 14 days);
        assertGe(handler.shortestBreak(), 14 days);
    }

    function test_handlerPausesTwice() public {
        handler.pause();
        vm.warp(block.timestamp + 28 days);
        handler.pause();
        assertEq(handler.pauses(), 2);
    }
}
