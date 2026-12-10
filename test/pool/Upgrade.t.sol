// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {StakingPool} from "../../src/pool/StakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {SplitterMock} from "../mocks/SplitterMock.sol";
import {StakingPoolV2Mock} from "../mocks/StakingPoolV2Mock.sol";
import {SystemContracts} from "../utils/SystemContracts.sol";

/// @dev The real StakingPool behind a BeaconProxy, as the registry deploys it (this test
///      contract plays the registry). Checks initialisation, upgrades and the storage layout.
contract UpgradeTest is SystemContracts {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant EPOCH_SECONDS = 32 * SECONDS_PER_SLOT;
    bytes32 internal constant STORAGE_SLOT = 0xe1bce5058648656ad90f5c50221bcaaa99cea97653bbc030fd18a5d97b419c00;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal oracle = makeAddr("oracle");
    address internal guardian = makeAddr("guardian");
    address internal beaconOwner = makeAddr("beaconOwner");
    address internal alice = makeAddr("alice");
    address internal recipient;

    UpgradeableBeacon internal beacon;
    StakingPool internal implementation;
    StakingPool internal pool;

    function setUp() public {
        vm.warp(GENESIS_TIME + 30 days);
        _installDepositContract();
        recipient = address(new SplitterMock());
        implementation = new StakingPool(GENESIS_TIME, SECONDS_PER_SLOT);
        beacon = new UpgradeableBeacon(address(implementation), beaconOwner);
        pool = StakingPool(payable(_newPool(1 ether)));
        vm.deal(alice, 1000 ether);
    }

    function _params() internal view returns (IStakingPoolRegistry.PoolParams memory) {
        return IStakingPoolRegistry.PoolParams({
            name: "Upgrade pool",
            operator: operator,
            oracle: oracle,
            guardian: guardian,
            commissionRecipient: recipient,
            commissionBps: 1000,
            minDeposit: 1 ether
        });
    }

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

    function _newPool(uint256 seed) internal returns (address) {
        bytes memory init = abi.encodeCall(StakingPool.initialize, (_params(), _defaults(), owner));
        return address(new BeaconProxy{value: seed}(address(beacon), init));
    }

    function _currentSlot() internal view returns (uint64) {
        return uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
    }

    /// @dev Deposit, a validator through predeposit and confirmation, a finalized and a pending
    ///      withdrawal request.
    function _history() internal {
        vm.prank(alice);
        pool.deposit{value: 100 ether}();

        bytes[] memory pubkeys = new bytes[](1);
        bytes[] memory signatures = new bytes[](1);
        pubkeys[0] = abi.encodePacked(keccak256("key"), bytes16(0));
        signatures[0] = abi.encodePacked(keccak256("a"), keccak256("b"), keccak256("c"));
        uint256[] memory ids = new uint256[](1);
        vm.startPrank(operator);
        pool.addValidators(pubkeys, signatures);
        pool.predeposit(ids);
        vm.stopPrank();

        uint256 shares = pool.convertToShares(10 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);

        vm.warp(block.timestamp + 1 hours);
        IStakingPool.OracleReport memory r;
        r.refSlot = _currentSlot();
        r.clBalanceGwei = 1e9;
        r.clProcessedDepositsGwei = 1e9;
        r.confirmedValidatorIds = ids;
        r.finalizeUpToRequestId = 1;
        vm.prank(oracle);
        pool.submitReport(r);

        shares = pool.convertToShares(5 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);
    }

    function _snapshot() internal view returns (bytes memory) {
        return abi.encode(
            pool.poolSummary(),
            pool.positionOf(alice),
            pool.getWithdrawalRequest(1),
            pool.getWithdrawalRequest(2),
            pool.getValidator(0),
            pool.withdrawalCredentials(),
            pool.highWaterMark(),
            address(pool).balance
        );
    }

    function _word(uint256 offset) internal view returns (uint256) {
        return uint256(vm.load(address(pool), bytes32(uint256(STORAGE_SLOT) + offset)));
    }

    // ---------------------------------------------------------------------------------------
    // Initialisation
    // ---------------------------------------------------------------------------------------

    function test_initialize_seedsDeadSharesAndRoles() public view {
        assertEq(pool.registry(), address(this));
        assertEq(pool.owner(), owner);
        assertEq(pool.operator(), operator);
        assertEq(pool.name(), "Upgrade pool");
        assertEq(pool.totalAssets(), 1 ether);
        assertEq(pool.deadShares(), pool.totalShares());
        assertEq(pool.sharesOf(0x000000000000000000000000000000000000dEaD), pool.totalShares());
        assertEq(pool.commissionTimelock(), 7 days);
    }

    function test_initialize_onlyOnce() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        pool.initialize{value: 1 ether}(_params(), _defaults(), alice);
    }

    function test_implementation_cannotBeInitialized() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize{value: 1 ether}(_params(), _defaults(), owner);
    }

    function test_initialize_rejectsBadArguments() public {
        vm.expectRevert(IStakingPool.ZeroAmount.selector);
        _newPool(0);

        IStakingPoolRegistry.PoolParams memory p = _params();
        p.oracle = address(0);
        vm.expectRevert(IStakingPool.ZeroAddress.selector);
        new BeaconProxy{value: 1 ether}(
            address(beacon), abi.encodeCall(StakingPool.initialize, (p, _defaults(), owner))
        );

        p = _params();
        p.commissionBps = 2001;
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.CommissionAboveCap.selector, 2001, 2000));
        new BeaconProxy{value: 1 ether}(
            address(beacon), abi.encodeCall(StakingPool.initialize, (p, _defaults(), owner))
        );

        vm.expectRevert(IStakingPool.ZeroAddress.selector);
        new BeaconProxy{value: 1 ether}(
            address(beacon), abi.encodeCall(StakingPool.initialize, (_params(), _defaults(), address(0)))
        );
    }

    function test_initialize_capsDurationDefaults() public {
        uint64 tooLong = uint64(type(uint32).max) + 1;
        PoolDefaults[4] memory bad = [_defaults(), _defaults(), _defaults(), _defaults()];
        bad[0].commissionTimelock = tooLong;
        bad[1].lossConfirmSlots = tooLong;
        bad[2].minExitAge = tooLong;
        bad[3].exitRequestTimeout = tooLong;
        string[4] memory names = ["COMMISSION_TIMELOCK", "LOSS_CONFIRM_SLOTS", "MIN_EXIT_AGE", "EXIT_REQUEST_TIMEOUT"];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(IStakingPool.InvalidParameter.selector, keccak256(bytes(names[i])), tooLong)
            );
            new BeaconProxy{value: 1 ether}(
                address(beacon), abi.encodeCall(StakingPool.initialize, (_params(), bad[i], owner))
            );
        }
    }

    // ---------------------------------------------------------------------------------------
    // Upgrades (spec 2, plan Task 7)
    // ---------------------------------------------------------------------------------------

    function test_upgrade_keepsStateAndAddress() public {
        _history();
        address before = address(pool);
        bytes memory snapshot = _snapshot();

        StakingPoolV2Mock next = new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT);
        vm.prank(beaconOwner);
        beacon.upgradeTo(address(next));

        assertEq(address(pool), before);
        assertEq(StakingPoolV2Mock(payable(address(pool))).version(), 2);
        assertEq(keccak256(_snapshot()), keccak256(snapshot), "every view reads the same");

        // The pool still works on the new implementation and its linked libraries.
        uint256 assets = pool.getWithdrawalRequest(1).assets;
        uint256 balance = alice.balance;
        vm.prank(alice);
        pool.claim(1);
        assertEq(alice.balance, balance + assets);
    }

    function test_upgrade_onlyBeaconOwner() public {
        StakingPoolV2Mock next = new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT);
        vm.prank(owner);
        vm.expectRevert();
        beacon.upgradeTo(address(next));
    }

    /// @dev Pins the ERC-7201 layout: a new field inserted anywhere but the end of `Layout`
    ///      moves these offsets and fails this test, before and after an upgrade.
    function test_storageLayout_offsetsPinnedAcrossUpgrade() public {
        _history();
        _assertOffsets();
        StakingPoolV2Mock next = new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT);
        vm.prank(beaconOwner);
        beacon.upgradeTo(address(next));
        _assertOffsets();
    }

    function _assertOffsets() internal view {
        uint256 lowU16 = type(uint16).max;
        uint256 lowU32 = type(uint32).max;
        uint256 lowU64 = type(uint64).max;
        assertEq(_word(0), uint160(address(this)), "registry");
        assertEq(_word(1), uint160(owner), "owner");
        assertEq(_word(2), uint160(operator), "operator");
        assertEq(_word(3), uint160(oracle), "oracle");
        assertEq(_word(4), uint160(guardian), "guardian");
        assertEq(_word(5), uint160(recipient), "commissionRecipient");
        assertEq(_word(7), pool.totalShares(), "totalShares");
        assertEq(_word(8), pool.deadShares(), "deadShares");
        IStakingPool.PoolSummary memory s = pool.poolSummary();
        assertEq(_word(12), s.bufferedAssets + s.reservedAssets, "accountedBalance");
        assertEq(_word(13), s.reservedAssets, "reservedAssets");
        assertEq(_word(14) & lowU64, s.clBalanceGwei, "clBalanceGwei");
        assertEq(_word(16), pool.highWaterMark(), "highWaterMark");
        assertEq(_word(17) & lowU16, s.commissionBps, "commissionBps");
        assertEq(_word(18), s.minDeposit, "minDeposit");
        assertEq(_word(19) & lowU64, pool.commissionTimelock(), "params.commissionTimelock");
        assertEq(_word(27), pool.nextRequestId(), "nextRequestId");
        assertEq(_word(28), pool.lastFinalizedRequestId(), "lastFinalizedRequestId");
        assertEq(_word(31), s.pendingWithdrawalAssets, "pendingWithdrawalAssets");
        assertEq(_word(32), pool.validatorCount(), "validators.length");
        assertEq(_word(36) & lowU32, s.stakedValidators, "stakedValidators");
        assertEq((_word(36) >> 32) & lowU32, s.pendingValidators, "pendingValidators");
    }
}
