// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DeployConfig, DeployStaking, Deployment} from "../../script/DeployStaking.sol";
import {IOracleCommittee} from "../../src/interfaces/IOracleCommittee.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {WithdrawalRequestsMock} from "../mocks/WithdrawalRequestsMock.sol";
import {SystemContracts} from "../utils/SystemContracts.sol";

/// @dev Full system from DeployStaking: timelock (7 days), real StakingPool implementation,
///      beacon, registry with its splitter, and a 3-of-5 committee as the oracle. Pools are
///      created through the timelock. `_stakedPool` leaves a pool with two staked validators:
///      64 CMU on the CL and 37 CMU buffered.
abstract contract ScenarioBase is SystemContracts {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant EPOCH_SECONDS = 32 * SECONDS_PER_SLOT;
    uint256 internal constant TIMELOCK_DELAY = 7 days;
    uint256 internal constant SEED = 1 ether;
    uint256 internal constant EXIT_FEE = 1;
    address internal constant WITHDRAWAL_REQUESTS = 0x00000961Ef480Eb55e80D19ad83579A64c007002;
    /// @dev One oracle frame (spec 5.3) in seconds: value reports are at least this far apart.
    uint256 internal constant FRAME_SECONDS = 7200 * SECONDS_PER_SLOT;
    uint8 internal constant QUORUM = 3;

    address internal proposer = makeAddr("proposerSafe");
    address internal guardian = makeAddr("guardianSafe");
    address internal treasury = makeAddr("treasurySafe");
    address internal operator = makeAddr("operator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address[] internal members;

    Deployment internal d;
    IStakingPool internal pool;
    /// @dev Deposits the beacon chain has processed, per pool: every deposit, in these tests.
    mapping(address pool => uint64) internal processedGwei;
    uint256 internal salt;

    function setUp() public virtual {
        vm.warp(GENESIS_TIME + 30 days);
        _installDepositContract();
        vm.etch(WITHDRAWAL_REQUESTS, address(new WithdrawalRequestsMock()).code);
        WithdrawalRequestsMock(payable(WITHDRAWAL_REQUESTS)).setFee(EXIT_FEE);
        for (uint256 i; i < 5; ++i) {
            members.push(makeAddr(string.concat("member", vm.toString(i))));
        }
        d = DeployStaking.deploy(_config());
        vm.deal(proposer, 100 ether);
        vm.deal(alice, 10_000 ether);
        vm.deal(bob, 10_000 ether);
        pool = _createPool("Scenario pool", operator);
    }

    function _config() internal view returns (DeployConfig memory cfg) {
        cfg.deployer = address(this);
        cfg.genesisTime = GENESIS_TIME;
        cfg.secondsPerSlot = SECONDS_PER_SLOT;
        cfg.depositContract = DEPOSIT_CONTRACT;
        cfg.timelockDelay = TIMELOCK_DELAY;
        cfg.proposer = proposer;
        cfg.guardian = guardian;
        cfg.treasury = treasury;
        cfg.committeeMembers = members;
        cfg.committeeQuorum = QUORUM;
        cfg.seedAssets = SEED;
        cfg.defaults = _defaults();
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

    // ---------------------------------------------------------------------------------------
    // Governance through the timelock
    // ---------------------------------------------------------------------------------------

    function _schedule(address target, uint256 value, bytes memory data) internal returns (bytes32 id) {
        bytes32 opSalt = bytes32(++salt);
        id = d.timelock.hashOperation(target, value, data, bytes32(0), opSalt);
        vm.prank(proposer);
        d.timelock.schedule(target, value, data, bytes32(0), opSalt, TIMELOCK_DELAY);
    }

    function _execute(address target, uint256 value, bytes memory data) internal {
        vm.prank(proposer);
        d.timelock.execute{value: value}(target, value, data, bytes32(0), bytes32(salt));
    }

    /// @dev Schedules, waits the full delay and executes one call as the timelock.
    function _governance(address target, uint256 value, bytes memory data) internal {
        _schedule(target, value, data);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        _execute(target, value, data);
    }

    function _createPool(string memory name, address poolOperator) internal returns (IStakingPool created) {
        IStakingPoolRegistry.PoolParams memory params = IStakingPoolRegistry.PoolParams({
            name: name,
            operator: poolOperator,
            oracle: d.poolOracle,
            guardian: guardian,
            commissionRecipient: d.splitter,
            commissionBps: 1000,
            minDeposit: 1 ether
        });
        uint256 before = d.registry.poolCount();
        _governance(address(d.registry), SEED, abi.encodeCall(d.registry.createPool, (params)));
        created = IStakingPool(d.registry.poolAt(before));
    }

    // ---------------------------------------------------------------------------------------
    // Oracle reports through the committee
    // ---------------------------------------------------------------------------------------

    function _currentSlot() internal view returns (uint64) {
        return uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
    }

    /// @dev A report at the current slot with the pool's stored CL figures (a continuation shape).
    function _report(IStakingPool p) internal view returns (IStakingPool.OracleReport memory r) {
        r.refSlot = _currentSlot();
        r.clBalanceGwei = p.poolSummary().clBalanceGwei;
        r.clProcessedDepositsGwei = processedGwei[address(p)];
    }

    /// @dev The quorum of members votes for `r`; the last vote forwards it.
    function _submit(IStakingPool p, IStakingPool.OracleReport memory r) internal {
        for (uint256 i; i < QUORUM; ++i) {
            vm.prank(members[i]);
            IOracleCommittee(d.committee).submitReport(address(p), r);
        }
    }

    /// @dev One day later (a new frame), a report with CL balance `clGwei` that finalizes
    ///      tickets up to `finalizeUpTo`.
    function _valueReport(IStakingPool p, uint64 clGwei, uint256 finalizeUpTo)
        internal
        returns (IStakingPool.OracleReport memory r)
    {
        vm.warp(block.timestamp + 1 days);
        r = _report(p);
        r.clBalanceGwei = clGwei;
        r.finalizeUpToRequestId = finalizeUpTo;
        _submit(p, r);
    }

    /// @dev Rise bound of one report after `elapsed` seconds (spec 5.5).
    function _maxRise(IStakingPool p, uint256 elapsed) internal view returns (uint256) {
        return (p.totalAssets() * 1500 * elapsed) / (10_000 * 365 days);
    }

    // ---------------------------------------------------------------------------------------
    // Pool setup
    // ---------------------------------------------------------------------------------------

    function _keys(uint256 count, uint256 keySalt)
        internal
        pure
        returns (bytes[] memory pubkeys, bytes[] memory signatures)
    {
        pubkeys = new bytes[](count);
        signatures = new bytes[](count);
        for (uint256 i; i < count; ++i) {
            bytes32 a = keccak256(abi.encode(keySalt, i));
            pubkeys[i] = abi.encodePacked(a, bytes16(keccak256(abi.encode(a))));
            signatures[i] = abi.encodePacked(a, keccak256(abi.encode(a, 1)), keccak256(abi.encode(a, 2)));
        }
    }

    function _ids(uint256 first, uint256 count) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            ids[i] = first + i;
        }
    }

    /// @dev 100 CMU from alice, two validators pre-deposited, confirmed and staked, and a report
    ///      that sees their 64 CMU on the CL. totalAssets ends at 101 CMU: 64 CL, 37 buffered.
    function _stakedPool(IStakingPool p, address poolOperator) internal {
        vm.prank(alice);
        p.deposit{value: 100 ether}();
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(2, uint160(address(p)));
        uint256[] memory ids = _ids(0, 2);
        vm.startPrank(poolOperator);
        p.addValidators(pubkeys, signatures);
        p.predeposit(ids);
        vm.stopPrank();
        processedGwei[address(p)] += 2e9;

        IStakingPool.OracleReport memory r = _report(p);
        vm.warp(block.timestamp + 1 days);
        r.refSlot = _currentSlot();
        r.clBalanceGwei = 2e9;
        r.confirmedValidatorIds = ids;
        _submit(p, r);

        vm.prank(poolOperator);
        p.stake(ids);
        processedGwei[address(p)] += 62e9;
        _valueReport(p, 64e9, 0);
    }
}
