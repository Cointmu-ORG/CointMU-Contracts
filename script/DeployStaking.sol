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
    /// D4, A4: the mainnet timelock delay is at least 7 days.
    uint256 internal constant MAINNET_MIN_TIMELOCK_DELAY = 7 days;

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
        if (block.chainid == MAINNET_CHAIN_ID && cfg.timelockDelay < MAINNET_MIN_TIMELOCK_DELAY) {
            revert TimelockDelayTooShort(cfg.timelockDelay, MAINNET_MIN_TIMELOCK_DELAY);
        }
        _checkRewardBound(cfg);
        if (cfg.deployer == address(0)) revert ZeroAddress("deployer");
        if (cfg.proposer == address(0)) revert ZeroAddress("proposer");
        if (cfg.guardian == address(0)) revert ZeroAddress("guardian");
        bool hasCommittee = cfg.committeeMembers.length > 0;
        if (hasCommittee == (cfg.oracle != address(0))) {
            revert InvalidOracleConfig(cfg.oracle, cfg.committeeMembers.length);
        }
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
