// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {StakingTimelock} from "../src/governance/StakingTimelock.sol";
import {ICommissionSplitter} from "../src/interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../src/interfaces/IStakingPool.sol";
import {OracleCommittee} from "../src/oracle/OracleCommittee.sol";
import {PoolConstants} from "../src/pool/PoolConstants.sol";
import {StakingPool} from "../src/pool/StakingPool.sol";
import {PoolDefaults} from "../src/pool/StakingPoolStorage.sol";
import {StakingPoolRegistry} from "../src/registry/StakingPoolRegistry.sol";

/// @notice Everything one deployment needs. No pool is created here: pools are created later by
///         the timelock through `registry.createPool` (D7).
struct DeployConfig {
    /// The account that sends the deployment transactions. It is the timelock's admin for the
    /// two calls that grant the guardian the canceller role and renounce the admin role.
    address deployer;
    uint64 genesisTime;
    uint64 secondsPerSlot;
    /// The chain's beacon deposit contract: DEPOSIT_CONTRACT_ADDRESS in its beacon config.
    address depositContract;
    /// Timelock delay in seconds (A4): devnet 19129 one hour, chain 1912 at least 7 days.
    uint256 timelockDelay;
    /// The 2-of-3 maintainers multisig: the timelock's proposer and executor (D4).
    address proposer;
    /// The 2-of-3 maintainers multisig: the timelock's canceller and every pool's guardian (D17).
    /// May equal `proposer` (D4); a different guardian must hold no other timelock role.
    address guardian;
    /// The team treasury: the splitter's first treasury (D9).
    address treasury;
    /// The pool oracle when there is no committee (devnet EOA, D3); zero when there is one.
    address oracle;
    /// The oracle committee's members (D3: 5 on mainnet); empty for a single-EOA oracle.
    address[] committeeMembers;
    uint8 committeeQuorum;
    /// CMU each pool is seeded with (D13: 1 CMU).
    uint256 seedAssets;
    /// Total effective stake expected on the network when pools start, in gwei.
    /// `defaults.maxRewardAprBps` must fit it (spec 5.5). Required on chain 1912; 0 skips the
    /// check elsewhere.
    uint256 expectedStakeGwei;
    PoolDefaults defaults;
}

/// @notice What one deployment produced. `committee` is zero for a single-EOA oracle (D3).
struct Deployment {
    StakingTimelock timelock;
    address implementation;
    UpgradeableBeacon beacon;
    StakingPoolRegistry registry;
    address splitter;
    address committee;
    /// The address new pools take as `oracle`: the committee, or `DeployConfig.oracle`.
    address poolOracle;
}

/// @title DeployStaking
/// @notice Deploy logic shared by the tests and the deploy script (plan Task 11). Order: timelock,
///         implementation, beacon, registry (which deploys its CommissionSplitter), committee.
///         After deploying it checks the whole wiring and reverts on any mismatch.
/// @dev UNAUDITED. Internal functions run in the caller's context: every `new` and call is made
///      by the caller (a test contract, or the broadcasting account of a script), which must be
///      `DeployConfig.deployer`.
library DeployStaking {
    uint256 internal constant MAINNET_CHAIN_ID = 1912;
    /// D4, A4: the mainnet timelock delay is 7 days. A longer one would outlast the 10-day loss
    /// series (spec 5.5), so a false loss could apply before the owner can replace the oracle.
    uint256 internal constant MAINNET_TIMELOCK_DELAY = 7 days;
    /// D3: chain 1912 starts with a 2-of-3 committee. OracleCommittee requires a majority quorum.
    uint256 internal constant MAINNET_MIN_COMMITTEE_MEMBERS = 3;
    /// D2: users can leave before a commission increase applies, and the owner has 7 days to
    /// schedule `cancelCommission`, which waits for the timelock itself.
    uint256 internal constant MAINNET_MIN_COMMISSION_TIMELOCK = MAINNET_TIMELOCK_DELAY + 7 days;
    // D13: the values pools start with on chain 1912.
    uint256 internal constant MAINNET_FORCED_EXIT_DELAY = 3 days;
    uint256 internal constant MAINNET_SEED_ASSETS = 1 ether;
    uint256 internal constant MAINNET_MAX_LOSS_BPS = 500;
    /// Two report frames, so one missed report costs almost nothing. The bound on chain 1912 starts high (spec 5.5).
    uint256 internal constant MAINNET_REPORT_GAP = 1 days;
    uint256 internal constant MAINNET_MIN_LOSS_CONFIRM_SLOTS = 2 * PoolConstants.FRAME_SLOTS;

    /// Plan A5: allowance for the activation of a validator after `stake()`.
    uint64 internal constant ACTIVATION_EPOCHS = 16;
    uint64 internal constant FRAME_EPOCHS = PoolConstants.FRAME_SLOTS / PoolConstants.SLOTS_PER_EPOCH;
    /// First bytes of the code of an EOA with an EIP-7702 delegation.
    bytes3 internal constant DELEGATION_PREFIX = 0xef0100;

    /// Beacon config BASE_REWARD_FACTOR, the same in every preset. Re-check it per network.
    uint256 internal constant BASE_REWARD_FACTOR = 64;
    /// The rise bound is 1 to 2 times the full rewards at the expected stake; aim for 1.5.
    uint256 internal constant MAX_REWARD_MARGIN = 2;

    error TimelockDelayTooShort(uint256 delay, uint256 minimum);
    /// The oracle must be set exactly one way: a committee, or a single address.
    error InvalidOracleConfig(address oracle, uint256 committeeMembers);
    error ZeroAddress(string what);
    /// Chain 1912 needs `expectedStakeGwei`: no default rise bound is right for every network.
    error ExpectedStakeMissing();
    /// `maxRewardAprBps` does not fit the rewards at `expectedStakeGwei`.
    error RewardBoundMismatch(uint256 maxRewardAprBps, uint256 minimum, uint256 maximum);
    /// Chain 1912 needs a committee: a single-address oracle is for the devnet only (D3).
    error CommitteeTooSmall(uint256 members, uint256 minimum);
    /// Chain 1912 needs a Safe here (D4); an EOA is for the devnet only.
    error NotAContract(string what, address account);
    /// The genesis time is zero, in the future, or does not put the chain's block time on a slot.
    error InvalidGenesisTime(uint64 genesisTime, uint256 blockTimestamp);
    /// The value named `what` is outside the range chain 1912 allows (spec D2, D13).
    error ValueNotAllowed(string what, uint256 value, uint256 minimum, uint256 maximum);
    /// A post-deploy check failed; `what` names it.
    error WiringMismatch(string what);

    function deploy(DeployConfig memory cfg) internal returns (Deployment memory d) {
        _checkConfig(cfg);

        address[] memory multisig = new address[](1);
        multisig[0] = cfg.proposer;
        d.timelock = new StakingTimelock(cfg.timelockDelay, multisig, multisig, cfg.deployer);
        d.timelock.grantRole(d.timelock.CANCELLER_ROLE(), cfg.guardian);
        d.timelock.renounceRole(d.timelock.DEFAULT_ADMIN_ROLE(), cfg.deployer);

        d.implementation = address(new StakingPool(cfg.genesisTime, cfg.secondsPerSlot, cfg.depositContract));
        d.beacon = new UpgradeableBeacon(d.implementation, address(d.timelock));
        d.registry =
            new StakingPoolRegistry(address(d.timelock), address(d.beacon), cfg.seedAssets, cfg.defaults, cfg.treasury);
        d.splitter = d.registry.commissionSplitter();
        if (cfg.committeeMembers.length > 0) {
            d.committee = address(
                new OracleCommittee(address(d.timelock), address(d.registry), cfg.committeeMembers, cfg.committeeQuorum)
            );
            d.poolOracle = d.committee;
        } else {
            d.poolOracle = cfg.oracle;
        }

        checkWiring(d, cfg);
    }

    /// @notice Reverts with WiringMismatch unless every contract points where `cfg` says and
    ///         the deployer holds no role or ownership anywhere.
    function checkWiring(Deployment memory d, DeployConfig memory cfg) internal view {
        address timelock = address(d.timelock);
        _require(d.timelock.getMinDelay() == cfg.timelockDelay, "timelock delay");
        _require(d.beacon.owner() == timelock, "beacon owner");
        _require(d.beacon.implementation() == d.implementation, "beacon implementation");
        _require(IStakingPool(d.implementation).depositContract() == cfg.depositContract, "deposit contract");
        _require(d.registry.owner() == timelock, "registry owner");
        _require(d.registry.beacon() == address(d.beacon), "registry beacon");
        _require(d.registry.seedAssets() == cfg.seedAssets, "registry seed");
        _require(d.splitter == d.registry.commissionSplitter() && d.splitter != address(0), "splitter");
        _require(ICommissionSplitter(d.splitter).registry() == address(d.registry), "splitter registry");
        _require(ICommissionSplitter(d.splitter).owner() == timelock, "splitter owner");
        _require(ICommissionSplitter(d.splitter).treasury() == cfg.treasury, "splitter treasury");
        if (d.committee != address(0)) {
            OracleCommittee committee = OracleCommittee(d.committee);
            _require(committee.registry() == address(d.registry), "committee registry");
            _require(committee.owner() == timelock, "committee owner");
            _require(committee.quorum() == cfg.committeeQuorum, "committee quorum");
            _require(
                keccak256(abi.encode(committee.members())) == keccak256(abi.encode(cfg.committeeMembers)),
                "committee members"
            );
            _require(d.poolOracle == d.committee, "pool oracle");
        } else {
            _require(d.poolOracle == cfg.oracle && cfg.oracle != address(0), "pool oracle");
        }
        _checkTimelockRoles(d.timelock, cfg);
    }

    function _checkTimelockRoles(StakingTimelock t, DeployConfig memory cfg) private view {
        _require(t.hasRole(t.PROPOSER_ROLE(), cfg.proposer), "proposer role");
        _require(t.hasRole(t.EXECUTOR_ROLE(), cfg.proposer), "executor role");
        _require(t.hasRole(t.CANCELLER_ROLE(), cfg.guardian), "guardian canceller role");
        if (cfg.guardian != cfg.proposer) {
            // spec D4/D17 allow one maintainers Safe for both; a separate guardian only cancels
            _require(!t.hasRole(t.PROPOSER_ROLE(), cfg.guardian), "guardian must not propose");
            _require(!t.hasRole(t.EXECUTOR_ROLE(), cfg.guardian), "guardian must not execute");
        }
        _require(t.hasRole(t.DEFAULT_ADMIN_ROLE(), address(t)), "timelock self-admin");
        _require(!_holdsAnyRole(t, cfg.deployer), "deployer holds a timelock role");
    }

    function _holdsAnyRole(StakingTimelock t, address account) private view returns (bool) {
        return t.hasRole(t.DEFAULT_ADMIN_ROLE(), account) || t.hasRole(t.PROPOSER_ROLE(), account)
            || t.hasRole(t.EXECUTOR_ROLE(), account) || t.hasRole(t.CANCELLER_ROLE(), account);
    }

    function _checkConfig(DeployConfig memory cfg) private view {
        if (block.chainid == MAINNET_CHAIN_ID && cfg.timelockDelay < MAINNET_TIMELOCK_DELAY) {
            revert TimelockDelayTooShort(cfg.timelockDelay, MAINNET_TIMELOCK_DELAY);
        }
        if (block.chainid == MAINNET_CHAIN_ID && cfg.timelockDelay > MAINNET_TIMELOCK_DELAY) {
            revert ValueNotAllowed("timelockDelay", cfg.timelockDelay, MAINNET_TIMELOCK_DELAY, MAINNET_TIMELOCK_DELAY);
        }
        _checkRewardBound(cfg);
        if (cfg.deployer == address(0)) revert ZeroAddress("deployer");
        if (cfg.proposer == address(0)) revert ZeroAddress("proposer");
        if (cfg.guardian == address(0)) revert ZeroAddress("guardian");
        bool hasCommittee = cfg.committeeMembers.length > 0;
        if (hasCommittee == (cfg.oracle != address(0))) {
            revert InvalidOracleConfig(cfg.oracle, cfg.committeeMembers.length);
        }
        if (block.chainid == MAINNET_CHAIN_ID) {
            _checkMainnetSetup(cfg);
            _checkMainnetDefaults(cfg.defaults, cfg.secondsPerSlot);
        }
    }

    /// @dev Chain 1912 refuses the devnet's setup (spec 5.5). The treasury and the members' addresses
    ///      are checked by the constructors of the registry and the committee.
    function _checkMainnetSetup(DeployConfig memory cfg) private view {
        if (cfg.committeeMembers.length < MAINNET_MIN_COMMITTEE_MEMBERS) {
            revert CommitteeTooSmall(cfg.committeeMembers.length, MAINNET_MIN_COMMITTEE_MEMBERS);
        }
        _checkIsContract("proposer", cfg.proposer);
        _checkIsContract("guardian", cfg.guardian);
        if (
            cfg.genesisTime == 0 || cfg.genesisTime > block.timestamp
                || (block.timestamp - cfg.genesisTime) % cfg.secondsPerSlot != 0
        ) revert InvalidGenesisTime(cfg.genesisTime, block.timestamp);
        _checkRange("seedAssets", cfg.seedAssets, MAINNET_SEED_ASSETS, MAINNET_SEED_ASSETS);
    }

    /// @dev The three exit timings must be exact: too short breaks a rule of section 7, and too long
    ///      keeps users from forcing an exit.
    function _checkMainnetDefaults(PoolDefaults memory p, uint64 secondsPerSlot) private pure {
        _checkRange(
            "commissionTimelock", p.commissionTimelock, MAINNET_MIN_COMMISSION_TIMELOCK, PoolConstants.MAX_DURATION
        );
        _checkRange("forcedExitDelay", p.forcedExitDelay, MAINNET_FORCED_EXIT_DELAY, MAINNET_FORCED_EXIT_DELAY);
        _checkRange("maxLossBps", p.maxLossBps, 1, MAINNET_MAX_LOSS_BPS);
        _checkRange("maxReportGap", p.maxReportGap, MAINNET_REPORT_GAP, MAINNET_REPORT_GAP);
        // Values every pool refuses: without this the first `createPool` finds them, 7 days later.
        _checkRange("vettedKeyLimit", p.vettedKeyLimit, 1, PoolConstants.MAX_VETTED_KEY_LIMIT);
        _checkRange("bufferTargetBps", p.bufferTargetBps, 0, PoolConstants.BPS);
        _checkRange("maxRewardAprBps", p.maxRewardAprBps, 1, PoolConstants.MAX_REWARD_APR_BPS_CAP);
        _checkRange("lossConfirmSlots", p.lossConfirmSlots, MAINNET_MIN_LOSS_CONFIRM_SLOTS, PoolConstants.MAX_DURATION);
        uint64 exitAge = minExitAge(secondsPerSlot);
        _checkRange("minExitAge", p.minExitAge, exitAge, exitAge);
        uint64 timeout = exitRequestTimeout(secondsPerSlot);
        _checkRange("exitRequestTimeout", p.exitRequestTimeout, timeout, timeout);
    }

    function _checkRange(string memory what, uint256 value, uint256 minimum, uint256 maximum) private pure {
        if (value < minimum || value > maximum) revert ValueNotAllowed(what, value, minimum, maximum);
    }

    function _checkIsContract(string memory what, address account) private view {
        bytes memory code = account.code;
        if (code.length == 0 || bytes3(code) == DELEGATION_PREFIX) revert NotAContract(what, account);
    }

    /// @notice MIN_EXIT_AGE in seconds (D13, plan A5): activation plus the 256 epochs a validator must
    ///         be active before it can exit.
    function minExitAge(uint64 secondsPerSlot) internal pure returns (uint64) {
        return (ACTIVATION_EPOCHS + PoolConstants.MIN_VALIDATOR_WITHDRAWABILITY_DELAY_EPOCHS)
            * PoolConstants.SLOTS_PER_EPOCH * secondsPerSlot;
    }

    /// @notice EXIT_REQUEST_TIMEOUT in seconds (D13, plan A5): the expected exit epoch plus one frame.
    function exitRequestTimeout(uint64 secondsPerSlot) internal pure returns (uint64) {
        return
            (PoolConstants.EXIT_EPOCH_LOOKAHEAD_EPOCHS + FRAME_EPOCHS) * PoolConstants.SLOTS_PER_EPOCH * secondsPerSlot;
    }

    /// @dev A bound below the real rewards leaves them unrecognised, and one far above them
    ///      weakens the limit on the oracle (spec 5.5).
    function _checkRewardBound(DeployConfig memory cfg) private view {
        if (cfg.expectedStakeGwei == 0) {
            if (block.chainid == MAINNET_CHAIN_ID) revert ExpectedStakeMissing();
            return;
        }
        uint256 full = fullRewardAprBps(cfg.expectedStakeGwei, cfg.secondsPerSlot);
        uint256 bound = cfg.defaults.maxRewardAprBps;
        if (bound < full || bound > full * MAX_REWARD_MARGIN) {
            revert RewardBoundMismatch(bound, full, full * MAX_REWARD_MARGIN);
        }
    }

    /// @notice Consensus rewards at full participation, in bps a year:
    ///         BASE_REWARD_FACTOR / sqrt(stake in gwei) per epoch.
    function fullRewardAprBps(uint256 stakeGwei, uint256 secondsPerSlot) internal pure returns (uint256) {
        uint256 epochSeconds = secondsPerSlot * PoolConstants.SLOTS_PER_EPOCH;
        return BASE_REWARD_FACTOR * PoolConstants.BPS * PoolConstants.YEAR_SECONDS / epochSeconds / Math.sqrt(stakeGwei);
    }

    function _require(bool condition, string memory what) private pure {
        if (!condition) revert WiringMismatch(what);
    }
}
