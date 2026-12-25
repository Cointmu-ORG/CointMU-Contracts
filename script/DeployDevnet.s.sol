// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Script} from "forge-std/Script.sol";
import {PoolConstants} from "../src/pool/PoolConstants.sol";
import {PoolDefaults} from "../src/pool/StakingPoolStorage.sol";
import {DeployConfig, DeployStaking, Deployment} from "./DeployStaking.sol";

/// @notice What the devnet deploy reads from the environment (docs/deploy-devnet.md).
struct DevnetInputs {
    /// DEVNET_GENESIS_TIME: the devnet's beacon genesis time, in seconds.
    uint64 genesisTime;
    /// DEVNET_SECONDS_PER_SLOT: must be 6.
    uint64 secondsPerSlot;
    /// DEVNET_MULTISIG: the 2-of-3 maintainers Safe, the timelock's proposer, executor and
    /// canceller, and every pool's guardian (D4, D17). May be an EOA on the devnet only; a
    /// non-devnet script must require contract code here (a 2-of-3 Safe, D4).
    address multisig;
    /// DEVNET_TREASURY: the splitter's first treasury (D9).
    address treasury;
    /// DEVNET_ORACLE: the devnet's single EOA oracle (D3); no committee is deployed.
    address oracle;
}

/// @title DeployDevnet
/// @notice Deploys the staking pool system to the CointMU PoS devnet (chain 19129) only:
///         timelock (1 h), implementation, beacon, registry with its splitter, no committee.
///         No pool is created: the first pool goes through the timelock afterwards.
/// @dev UNAUDITED. Do not run before the maintainers ACC (docs/deploy-devnet.md). The deployer
///      key comes from `forge script --account <keystore name>`, never from a file in the repo.
contract DeployDevnet is Script {
    uint256 public constant DEVNET_CHAIN_ID = 19_129;
    /// The devnet's beacon genesis time (MIN_GENESIS_TIME 1797407788 + GENESIS_DELAY 60), since the
    /// 2026-12-16 re-genesis. A pool built with another clock would compute every slot wrong.
    uint64 public constant DEVNET_GENESIS_TIME = 1_797_407_848;
    uint64 public constant SECONDS_PER_SLOT = 6;
    /// The devnet's deposit contract, in its genesis at the address Ethereum mainnet uses.
    address public constant DEPOSIT_CONTRACT = 0x00000000219ab540356cBB839Cbe05303d7705Fa;
    /// A4: one hour on the devnet.
    uint256 public constant TIMELOCK_DELAY = 1 hours;
    /// D13: every pool is seeded with 1 CMU.
    uint256 public constant SEED_ASSETS = 1 ether;
    uint64 internal constant EPOCH_SECONDS = PoolConstants.SLOTS_PER_EPOCH * SECONDS_PER_SLOT;
    uint64 internal constant FRAME_EPOCHS = PoolConstants.FRAME_SLOTS / PoolConstants.SLOTS_PER_EPOCH;
    /// Plan A5: MIN_EXIT_AGE is activation (~16 epochs) plus the 256-epoch withdrawability delay.
    uint64 internal constant ACTIVATION_EPOCHS = 16;

    error WrongChain(uint256 chainId);
    error ZeroGenesisTime();
    error GenesisTimeInFuture(uint64 genesisTime, uint256 blockTimestamp);
    error GenesisTimeMismatch(uint64 genesisTime, uint64 pinned);
    /// The chain's block time is not genesisTime + slot × SECONDS_PER_SLOT: the chain runs on
    /// another genesis time than the input (e.g. the devnet was re-genesised).
    error ChainClockOffSlotGrid(uint64 genesisTime, uint256 blockTimestamp);
    error WrongSecondsPerSlot(uint64 secondsPerSlot, uint64 expected);
    /// No code at a system contract the pool calls (deposit contract, EIP-7002 requests).
    error MissingSystemContract(address account);
    /// The environment variable `variable` holds an address not in its EIP-55 checksummed form.
    error InvalidAddressChecksum(string variable);

    /// @notice Entry point of `forge script`: reads the inputs, then deploys from the broadcasting
    ///         account.
    function run() external returns (Deployment memory) {
        DevnetInputs memory inputs = DevnetInputs({
            genesisTime: SafeCast.toUint64(vm.envUint("DEVNET_GENESIS_TIME")),
            secondsPerSlot: SafeCast.toUint64(vm.envUint("DEVNET_SECONDS_PER_SLOT")),
            multisig: envChecksummedAddress("DEVNET_MULTISIG"),
            treasury: envChecksummedAddress("DEVNET_TREASURY"),
            oracle: envChecksummedAddress("DEVNET_ORACLE")
        });
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        Deployment memory d = deploy(inputs, deployer);
        vm.stopBroadcast();
        return d;
    }

    /// @notice Reads the address in environment variable `name` and requires its EIP-55
    ///         checksummed form: `vm.envAddress` alone ignores the case, so one mistyped
    ///         character could name another account. All-lowercase and all-uppercase carry no
    ///         checksum and are refused too (docs/deploy-devnet.md).
    function envChecksummedAddress(string memory name) public view returns (address account) {
        account = vm.envAddress(name);
        if (keccak256(bytes(vm.envString(name))) != keccak256(bytes(vm.toString(account)))) {
            revert InvalidAddressChecksum(name);
        }
    }

    /// @notice Checks the chain, the inputs and the system contracts, then deploys through
    ///         DeployStaking, which checks the whole wiring afterwards.
    /// @param deployer The account that sends the deployment calls: the broadcaster in `run`,
    ///        this contract in a dry run without a broadcast.
    function deploy(DevnetInputs memory inputs, address deployer) public returns (Deployment memory) {
        if (block.chainid != DEVNET_CHAIN_ID) revert WrongChain(block.chainid);
        _checkInputs(inputs);
        _checkSystemContracts();
        return DeployStaking.deploy(_config(inputs, deployer));
    }

    function _checkInputs(DevnetInputs memory inputs) internal view {
        if (inputs.genesisTime == 0) revert ZeroGenesisTime();
        if (inputs.genesisTime > block.timestamp) revert GenesisTimeInFuture(inputs.genesisTime, block.timestamp);
        if (inputs.genesisTime != DEVNET_GENESIS_TIME) {
            revert GenesisTimeMismatch(inputs.genesisTime, DEVNET_GENESIS_TIME);
        }
        if (inputs.secondsPerSlot != SECONDS_PER_SLOT) {
            revert WrongSecondsPerSlot(inputs.secondsPerSlot, SECONDS_PER_SLOT);
        }
        // The inputs are checked against pinned values only; this ties them to the chain itself.
        if ((block.timestamp - inputs.genesisTime) % SECONDS_PER_SLOT != 0) {
            revert ChainClockOffSlotGrid(inputs.genesisTime, block.timestamp);
        }
        if (inputs.multisig == address(0)) revert DeployStaking.ZeroAddress("multisig");
        if (inputs.treasury == address(0)) revert DeployStaking.ZeroAddress("treasury");
        if (inputs.oracle == address(0)) revert DeployStaking.ZeroAddress("oracle");
    }

    function _checkSystemContracts() internal view {
        if (DEPOSIT_CONTRACT.code.length == 0) {
            revert MissingSystemContract(DEPOSIT_CONTRACT);
        }
        if (PoolConstants.WITHDRAWAL_REQUESTS.code.length == 0) {
            revert MissingSystemContract(PoolConstants.WITHDRAWAL_REQUESTS);
        }
    }

    function _config(DevnetInputs memory inputs, address deployer) internal pure returns (DeployConfig memory cfg) {
        cfg.deployer = deployer;
        cfg.genesisTime = inputs.genesisTime;
        cfg.secondsPerSlot = inputs.secondsPerSlot;
        cfg.depositContract = DEPOSIT_CONTRACT;
        cfg.timelockDelay = TIMELOCK_DELAY;
        cfg.proposer = inputs.multisig;
        cfg.guardian = inputs.multisig;
        cfg.treasury = inputs.treasury;
        cfg.oracle = inputs.oracle;
        cfg.seedAssets = SEED_ASSETS;
        cfg.expectedStakeGwei = EXPECTED_STAKE_GWEI;
        cfg.defaults = _devnetDefaults();
    }

    /// @dev 1.5 times the consensus rewards measured with 64 validators: 706 % a year over 18 h
    ///      without an outage, 2026-12-23 (spec 5.5). Lower it as the stake grows.
    uint32 internal constant MAX_REWARD_APR_BPS = 106_000;
    /// @dev Effective stake of the 64 genesis validators, 2026-12-24.
    uint256 internal constant EXPECTED_STAKE_GWEI = 2062e9;

    /// @notice D13 values with the devnet's one-hour commission timelock (D2) and forced exit
    ///         delay; vetted key limit 16 (A10); exit timings per plan A5 with 6 s slots.
    function _devnetDefaults() internal pure returns (PoolDefaults memory) {
        return PoolDefaults({
            commissionTimelock: 1 hours,
            forcedExitDelay: 1 hours,
            bufferTargetBps: 500,
            vettedKeyLimit: 16,
            maxRewardAprBps: MAX_REWARD_APR_BPS,
            maxLossBps: 500,
            maxReportGap: 7 days,
            lossConfirmSlots: 2 * PoolConstants.FRAME_SLOTS,
            minExitAge: (PoolConstants.MIN_VALIDATOR_WITHDRAWABILITY_DELAY_EPOCHS + ACTIVATION_EPOCHS) * EPOCH_SECONDS,
            exitRequestTimeout: (PoolConstants.EXIT_EPOCH_LOOKAHEAD_EPOCHS + FRAME_EPOCHS) * EPOCH_SECONDS
        });
    }
}
