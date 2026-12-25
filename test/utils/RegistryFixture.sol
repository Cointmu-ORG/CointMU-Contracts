// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {StakingPoolRegistry} from "../../src/registry/StakingPoolRegistry.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolHarness} from "./PoolHarness.sol";
import {SystemContracts} from "./SystemContracts.sol";

/// @dev A real registry, and the CommissionSplitter it deploys, over an UpgradeableBeacon. The
///      beacon points to a PoolHarness, so registry pools are real BeaconProxies that also offer
///      the harness's exposed_* setters.
abstract contract RegistryFixture is SystemContracts {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant EPOCH_SECONDS = 32 * SECONDS_PER_SLOT;
    uint256 internal constant SEED = 1 ether;
    uint16 internal constant COMMISSION_BPS = 1000;

    address internal owner = makeAddr("owner");
    address internal beaconOwner = makeAddr("beaconOwner");
    address internal operator = makeAddr("operator");
    address internal oracle = makeAddr("oracle");
    address internal guardian = makeAddr("guardian");
    address internal alice = makeAddr("alice");
    address internal treasury = makeAddr("treasury");
    /// @dev The registry's CommissionSplitter, the only recipient `createPool` accepts.
    address internal recipient;

    UpgradeableBeacon internal beacon;
    StakingPoolRegistry internal registry;

    function setUp() public virtual {
        vm.warp(GENESIS_TIME + 30 days);
        _installDepositContract();
        beacon = new UpgradeableBeacon(
            address(new PoolHarness(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT)), beaconOwner
        );
        registry = new StakingPoolRegistry(owner, address(beacon), SEED, _defaults(), treasury);
        recipient = registry.commissionSplitter();
        vm.deal(owner, 1000 ether);
        vm.deal(alice, 1_000_000 ether);
    }

    function _params() internal view virtual returns (IStakingPoolRegistry.PoolParams memory) {
        return IStakingPoolRegistry.PoolParams({
            name: "Registry pool",
            operator: operator,
            oracle: oracle,
            guardian: guardian,
            commissionRecipient: recipient,
            commissionBps: COMMISSION_BPS,
            minDeposit: 1 ether
        });
    }

    /// @dev D13 values; the exit timings follow plan A5 with 6 s slots.
    function _defaults() internal pure returns (PoolDefaults memory) {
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

    function _createPool(IStakingPoolRegistry.PoolParams memory params) internal returns (PoolHarness) {
        vm.prank(owner);
        return PoolHarness(payable(registry.createPool{value: SEED}(params)));
    }

    function _createPool() internal returns (PoolHarness) {
        return _createPool(_params());
    }

    function _currentSlot() internal view returns (uint64) {
        return uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
    }

    /// @dev A report `secondsLater` that changes nothing but adds `clRiseGwei` to the CL balance.
    function _submitRise(PoolHarness pool, uint256 secondsLater, uint64 clRiseGwei) internal {
        vm.warp(block.timestamp + secondsLater);
        IStakingPool.OracleReport memory r;
        r.refSlot = _currentSlot();
        r.clBalanceGwei = pool.exposed_clBalanceGwei() + clRiseGwei;
        r.clProcessedDepositsGwei = pool.exposed_processedDepositsGwei();
        vm.prank(oracle);
        pool.submitReport(r);
    }
}
