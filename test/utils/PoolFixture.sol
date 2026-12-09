// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolHarness} from "./PoolHarness.sol";

/// @dev Deploys a PoolHarness with D13 defaults and a 1 CMU seed. Tests set state the later
///      tasks own through the harness's exposed_* functions.
abstract contract PoolFixture is Test {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant EPOCH_SECONDS = 32 * SECONDS_PER_SLOT;
    uint256 internal constant SEED = 1 ether;
    uint256 internal constant MIN_DEPOSIT = 1 ether;
    uint16 internal constant COMMISSION_BPS = 1000;
    uint256 internal constant VIRTUAL = 1e3;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal oracle = makeAddr("oracle");
    address internal guardian = makeAddr("guardian");
    address internal recipient = makeAddr("recipient");
    address internal registry = makeAddr("registry");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    PoolHarness internal pool;

    function setUp() public virtual {
        vm.warp(GENESIS_TIME + 30 days);
        pool = new PoolHarness(GENESIS_TIME, SECONDS_PER_SLOT);
        pool.exposed_initializePool{value: SEED}(_params(), _defaults(), owner, registry);
        vm.deal(alice, 1_000_000 ether);
        vm.deal(bob, 1_000_000 ether);
    }

    function _params() internal view virtual returns (IStakingPoolRegistry.PoolParams memory) {
        return IStakingPoolRegistry.PoolParams({
            name: "Test pool",
            operator: operator,
            oracle: oracle,
            guardian: guardian,
            commissionRecipient: recipient,
            commissionBps: COMMISSION_BPS,
            minDeposit: MIN_DEPOSIT
        });
    }

    /// @dev D13 values; the exit timings follow plan A5 with 6 s slots.
    function _defaults() internal pure virtual returns (PoolDefaults memory) {
        return PoolDefaults({
            commissionTimelock: 7 days,
            forcedExitDelay: 3 days,
            bufferTargetBps: 500,
            vettedKeyLimit: 16,
            maxRewardAprBps: 1500,
            maxLossBps: 500,
            maxReportGap: 7 days,
            lossConfirmSlots: 14_400,
            minExitAge: (256 + 16) * EPOCH_SECONDS,
            exitRequestTimeout: (5 + 225) * EPOCH_SECONDS
        });
    }

    function _deposit(address account, uint256 amount) internal returns (uint256 shares) {
        vm.prank(account);
        shares = pool.deposit{value: amount}();
    }
}
