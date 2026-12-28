// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {StakingPool} from "../../src/pool/StakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {SplitterMock} from "../mocks/SplitterMock.sol";
import {WithdrawalRequestsMock} from "../mocks/WithdrawalRequestsMock.sol";
import {StakingPoolV2Mock} from "../mocks/StakingPoolV2Mock.sol";
import {SystemContracts} from "../utils/SystemContracts.sol";

/// @dev The real StakingPool behind a BeaconProxy, as the registry deploys it (this test
///      contract plays the registry). Checks initialisation, upgrades and the storage layout.
contract UpgradeTest is SystemContracts {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant EPOCH_SECONDS = 32 * SECONDS_PER_SLOT;
    address internal constant WITHDRAWAL_REQUESTS = 0x00000961Ef480Eb55e80D19ad83579A64c007002;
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

    // Values written by _history(), read back by _assertOffsets().
    uint64 internal firstRefSlot;
    uint64 internal firstReportTime;
    uint64 internal stakeTime;
    uint64 internal partialSlot;
    uint64 internal firstHeldRefSlot;
    uint64 internal heldRefSlot;
    uint256 internal heldLossGwei;
    bytes32 internal heldHash;
    uint64 internal commissionEta;

    function setUp() public {
        vm.warp(GENESIS_TIME + 30 days);
        _installDepositContract();
        recipient = address(new SplitterMock());
        implementation = new StakingPool(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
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

    /// @dev Puts a value in every field of the layout: a deposit; a validator through predeposit,
    ///      confirmation and stake; a removed key; a finalized and a pending withdrawal request; a partial
    ///      withdrawal; a held report; paused deposits; a pending commission increase.
    function _history() internal {
        vm.prank(alice);
        pool.deposit{value: 100 ether}();

        bytes[] memory pubkeys = new bytes[](2);
        bytes[] memory signatures = new bytes[](2);
        pubkeys[0] = abi.encodePacked(keccak256("key"), bytes16(0));
        pubkeys[1] = abi.encodePacked(keccak256("removed key"), bytes16(0));
        signatures[0] = abi.encodePacked(keccak256("a"), keccak256("b"), keccak256("c"));
        signatures[1] = signatures[0];
        uint256[] memory ids = new uint256[](1);
        vm.startPrank(operator);
        pool.addValidators(pubkeys, signatures);
        ids[0] = 1;
        pool.removeValidators(ids);
        ids[0] = 0;
        pool.predeposit(ids);
        vm.stopPrank();

        uint256 shares = pool.convertToShares(10 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);

        vm.warp(block.timestamp + 1 hours);
        IStakingPool.OracleReport memory r;
        r.refSlot = _currentSlot();
        r.clBalanceGwei = 1.5e9; // 0.5 CMU above the deposit: most of it stays unrecognised
        r.clProcessedDepositsGwei = 1e9;
        r.confirmedValidatorIds = ids;
        r.finalizeUpToRequestId = 1;
        vm.prank(oracle);
        pool.submitReport(r);
        (firstRefSlot, firstReportTime) = (r.refSlot, uint64(block.timestamp));

        shares = pool.convertToShares(5 ether);
        vm.prank(alice);
        pool.requestWithdraw(shares);

        vm.prank(operator);
        pool.stake(ids);
        stakeTime = uint64(block.timestamp);

        vm.etch(WITHDRAWAL_REQUESTS, address(new WithdrawalRequestsMock()).code);
        WithdrawalRequestsMock(payable(WITHDRAWAL_REQUESTS)).setFee(1);
        vm.deal(operator, 1 ether);
        vm.prank(operator);
        pool.requestPartialWithdrawal{value: 1}(0, 1, 1);
        partialSlot = _currentSlot();

        // A loss far above the bound: held (spec 5.5). One frame (7 200 slots)
        // after the first report, so it is a value report, not a continuation (spec 5.3).
        vm.warp(block.timestamp + 12 hours);
        IStakingPool.OracleReport memory big;
        big.refSlot = _currentSlot();
        big.clBalanceGwei = 20e9;
        big.clProcessedDepositsGwei = 32e9;
        // The report shows 20 CMU on the CL where the pool counted 1.5 plus 31 in flight, and the
        // unrecognised part covers some of the difference.
        heldLossGwei = Math.ceilDiv(12.5 ether - pool.poolSummary().unrecognisedAssets, 1e9);
        vm.prank(oracle);
        pool.submitReport(big);
        // Reported again one frame later: replaces the hold, and 12 hours count towards the 42 days.
        firstHeldRefSlot = big.refSlot;
        vm.warp(block.timestamp + 12 hours);
        big.refSlot = _currentSlot();
        vm.prank(oracle);
        pool.submitReport(big);
        (heldRefSlot, heldHash) = (big.refSlot, keccak256(abi.encode(big)));

        vm.prank(guardian);
        pool.pauseDeposits();
        vm.prank(guardian);
        pool.pauseReports();
        vm.prank(pool.owner());
        pool.pauseDeposits();
        vm.prank(operator);
        pool.proposeCommission(1500);
        commissionEta = uint64(block.timestamp) + 7 days;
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

    function test_initialize_capsVettedKeyLimit() public {
        PoolDefaults memory d = _defaults();
        d.vettedKeyLimit = 1501;
        vm.expectRevert(
            abi.encodeWithSelector(IStakingPool.InvalidParameter.selector, keccak256("VETTED_KEY_LIMIT"), 1501)
        );
        new BeaconProxy{value: 1 ether}(address(beacon), abi.encodeCall(StakingPool.initialize, (_params(), d, owner)));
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

        StakingPoolV2Mock next = new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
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
        StakingPoolV2Mock next = new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
        vm.prank(owner);
        vm.expectRevert();
        beacon.upgradeTo(address(next));
    }

    /// @dev Pins the ERC-7201 layout: a new field inserted anywhere but the end of `Layout`
    ///      moves these offsets and fails this test, before and after an upgrade.
    function test_storageLayout_offsetsPinnedAcrossUpgrade() public {
        _history();
        _assertOffsets();
        StakingPoolV2Mock next = new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
        vm.prank(beaconOwner);
        beacon.upgradeTo(address(next));
        _assertOffsets();
    }

    /// @dev Slot of `mapping[key]` declared at layout offset `offset`.
    function _mapSlot(bytes32 key, uint256 offset) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, uint256(STORAGE_SLOT) + offset));
    }

    function _at(bytes32 slot) internal view returns (uint256) {
        return uint256(vm.load(address(pool), slot));
    }

    function _assertOffsets() internal view {
        IStakingPool.PoolSummary memory s = pool.poolSummary();
        IStakingPool.WithdrawalRequest memory first = pool.getWithdrawalRequest(1);
        IStakingPool.WithdrawalRequest memory second = pool.getWithdrawalRequest(2);
        bytes32 aliceKey = bytes32(uint256(uint160(alice)));
        PoolDefaults memory d = _defaults();

        // Roles and identity.
        assertEq(_word(0), uint160(address(this)), "registry");
        assertEq(_word(1), uint160(owner), "owner");
        assertEq(_word(2), uint160(operator), "operator");
        assertEq(_word(3), uint160(oracle), "oracle");
        assertEq(_word(4), uint160(guardian), "guardian");
        assertEq(_word(5), uint160(recipient), "commissionRecipient");
        assertEq(_word(6), uint256(bytes32(bytes("Upgrade pool"))) | (12 * 2), "name (short string)");
        // Shares.
        assertEq(_word(7), pool.totalShares(), "totalShares");
        assertEq(_word(8), pool.deadShares(), "deadShares");
        assertEq(_at(_mapSlot(aliceKey, 9)), pool.sharesOf(alice), "shares[alice]");
        assertEq(_at(_mapSlot(aliceKey, 10)), second.shares, "escrowedShares[alice]");
        IStakingPool.Position memory p = pool.positionOf(alice);
        assertGt(p.fullValueFrom, 0);
        assertEq(
            _at(_mapSlot(aliceKey, 11)),
            p.costBasis | (uint256(p.fullValueFrom - 7 days) << 192),
            "costBasis[alice].assets | lastDepositAt"
        );
        // Accounting.
        assertEq(_word(12), s.bufferedAssets + s.reservedAssets, "accountedBalance");
        assertEq(_word(13), s.reservedAssets, "reservedAssets");
        assertEq(
            _word(14),
            uint256(s.clBalanceGwei) | (uint256(32e9) << 64) | (uint256(1e9) << 128) | (uint256(firstRefSlot) << 192),
            "clBalanceGwei | totalDepositedGwei | clProcessedDepositsGwei | lastRefSlot"
        );
        assertGt(s.unrecognisedAssets, 0);
        assertEq(
            _word(15),
            uint256(firstReportTime) | (s.unrecognisedAssets << 64),
            "lastReportTimestamp | unrecognisedAssets"
        );
        assertEq(_word(16), pool.highWaterMark(), "highWaterMark");
        // Commission.
        assertEq(
            _word(17),
            uint256(1000) | (uint256(1500) << 16) | (uint256(commissionEta) << 32),
            "commissionBps | pendingCommissionBps | pendingCommissionEta"
        );
        // Parameters and pauses.
        assertEq(_word(18), s.minDeposit, "minDeposit");
        (uint64 depositsPauseEnd, uint64 reportsPauseEnd) = pool.guardianPauseEnds();
        assertGt(depositsPauseEnd, 0);
        assertGt(reportsPauseEnd, 0);
        assertEq(
            _word(19),
            1 | (uint256(depositsPauseEnd) << 16) | (uint256(reportsPauseEnd) << 80),
            "depositsPaused | reportsPaused | guardianDepositsPauseEnd | guardianReportsPauseEnd"
        );
        // Held report.
        assertEq(_word(20), uint256(heldHash), "heldReportHash");
        assertEq(
            _word(21),
            uint256(heldRefSlot) | (uint256(firstHeldRefSlot) << 64) | (uint256(heldRefSlot) << 128)
                | (heldLossGwei << 192),
            "heldRefSlot | firstHeldRefSlot | lastValueRefSlot | firstHeldLossGwei"
        );
        assertEq(
            _word(22),
            uint256(firstHeldRefSlot) | (heldLossGwei << 64) | (uint256(12 hours) << 128),
            "lossSeriesRefSlot | lossSeriesLossGwei | lossReportedSeconds"
        );
        // Withdrawal queue.
        bytes32 firstRequest = _mapSlot(bytes32(uint256(1)), 23);
        assertEq(
            _at(firstRequest),
            uint160(alice) | (uint256(uint8(IStakingPool.WithdrawalStatus.Finalized)) << 160),
            "requests[1].owner | status"
        );
        assertEq(_at(bytes32(uint256(firstRequest) + 1)), first.shares, "requests[1].shares");
        assertEq(_at(_mapSlot(aliceKey, 24)), 2, "requestIdsOf[alice].length");
        assertEq(_word(25), pool.nextRequestId(), "nextRequestId");
        assertEq(_word(26), pool.lastFinalizedRequestId(), "lastFinalizedRequestId");
        assertEq(_word(27), first.maxAssets, "lastFinalizedCumulativeMaxAssets");
        assertEq(_word(28), first.maxAssets + second.maxAssets, "cumulativeMaxAssets");
        assertEq(_word(29), s.pendingWithdrawalAssets, "pendingWithdrawalAssets");
        // Validators.
        assertEq(_word(30), pool.validatorCount(), "validators.length");
        bytes32 validator0 = keccak256(abi.encode(uint256(STORAGE_SLOT) + 30));
        IStakingPool.Validator memory v = pool.getValidator(0);
        assertEq(_at(validator0), 48 * 2 + 1, "validators[0].pubkey (long bytes)");
        assertEq(
            _at(bytes32(uint256(validator0) + 1)),
            uint256(uint8(v.status)) | (uint256(v.depositedGwei) << 8) | (uint256(v.updatedAt) << 72),
            "validators[0].status | depositedGwei | updatedAt"
        );
        assertEq(_at(_mapSlot(bytes32(0), 31)), 96 * 2 + 1, "signatures[0] (long bytes)");
        assertEq(_at(_mapSlot(keccak256(v.pubkey), 32)), 1, "isPubkeyUsed[pubkey]");
        assertEq(
            _at(_mapSlot(bytes32(0), 33)),
            uint256(stakeTime) | (uint256(partialSlot) << 64),
            "exitClocks[0].stakedAt | lastPartialSlot"
        );
        assertEq(
            _word(34),
            uint256(s.stakedValidators) | (uint256(s.pendingValidators) << 32) | (uint256(s.exitingValidators) << 64),
            "stakedValidators | pendingValidators | exitingValidators"
        );
        assertEq(s.stakedValidators, 1, "one staked validator in the history");
        assertEq(_word(35), 1, "freeValidatorIds.length");
        assertEq(_at(keccak256(abi.encode(uint256(STORAGE_SLOT) + 35))), 1, "freeValidatorIds[0]");
        // Price of free shares.
        assertEq(_word(36), second.shares, "totalEscrowedShares");
        assertGt(_word(37), 0, "priceLimit");
        assertGt(_word(38), 0, "priceLimitBase");
        assertGt(_word(39), 0, "priceLimitRise");
        assertGt(_word(40), 0, "chargedUnrecognised");
        assertLe(_word(40), s.unrecognisedAssets, "chargedUnrecognised is a part of unrecognisedAssets");
        assertGt(_word(41), 0, "highTicketPrice");
        assertEq(_word(42), 2, "highTicketId");
        assertEq(_word(43), 0, "nextHighTicketPrice");
        assertGt(_word(44), 0, "stakeCap");
        assertGt(_word(45), 0, "priceStakeCap");
        // Parameters, last on purpose.
        assertEq(
            _word(46),
            uint256(d.commissionTimelock) | (uint256(d.forcedExitDelay) << 64) | (uint256(d.bufferTargetBps) << 128)
                | (uint256(d.vettedKeyLimit) << 144) | (uint256(d.maxRewardAprBps) << 176)
                | (uint256(d.maxLossBps) << 208),
            "params word 0"
        );
        assertEq(
            _word(47),
            uint256(d.maxReportGap) | (uint256(d.lossConfirmSlots) << 64) | (uint256(d.minExitAge) << 128)
                | (uint256(d.exitRequestTimeout) << 192),
            "params word 1"
        );
        assertEq(_word(48), 0, "nothing after params");
    }
}
