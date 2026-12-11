// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DeployDevnet, DevnetInputs} from "../../script/DeployDevnet.s.sol";
import {DeployStaking, Deployment} from "../../script/DeployStaking.sol";
import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {PoolConstants} from "../../src/pool/PoolConstants.sol";
import {WithdrawalRequestsMock} from "../mocks/WithdrawalRequestsMock.sol";
import {SystemContracts} from "../utils/SystemContracts.sol";

/// @dev Dry runs of the devnet deploy script on a local chain with id 19129. Nothing here talks
///      to the devnet: the system contracts are etched locally.
contract DeployDevnetTest is SystemContracts {
    uint256 internal constant DEVNET_CHAIN_ID = 19_129;
    uint256 internal constant MAINNET_CHAIN_ID = 1912;
    /// @dev The devnet's beacon genesis time: MIN_GENESIS_TIME 1796392372 + GENESIS_DELAY 60.
    uint64 internal constant DEVNET_GENESIS_TIME = 1_796_392_432;
    address internal constant WITHDRAWAL_REQUESTS = 0x00000961Ef480Eb55e80D19ad83579A64c007002;
    uint256 internal constant SEED = 1 ether;

    // Devnet beacon config (CointMU-Node devnet/chain-config/config.yaml: PRESET_BASE mainnet,
    // SLOT_DURATION_MS 6000, MIN_VALIDATOR_WITHDRAWABILITY_DELAY 256) and the D13 oracle frame.
    uint64 internal constant BEACON_SLOTS_PER_EPOCH = 32;
    uint64 internal constant BEACON_MIN_VALIDATOR_WITHDRAWABILITY_DELAY = 256;
    uint64 internal constant ORACLE_FRAME_EPOCHS = 225;
    uint64 internal constant ORACLE_FRAME_SLOTS = 7200;

    address internal multisig = makeAddr("multisigSafe");
    address internal treasury = makeAddr("treasurySafe");
    address internal oracle = makeAddr("devnetOracle");
    address internal operator = makeAddr("operator");

    DeployDevnet internal script;

    function setUp() public {
        vm.chainId(DEVNET_CHAIN_ID);
        vm.warp(DEVNET_GENESIS_TIME + 7 days);
        _installDepositContract();
        vm.etch(WITHDRAWAL_REQUESTS, address(new WithdrawalRequestsMock()).code);
        script = new DeployDevnet();
    }

    function _inputs() internal view returns (DevnetInputs memory) {
        return DevnetInputs({
            genesisTime: DEVNET_GENESIS_TIME, secondsPerSlot: 6, multisig: multisig, treasury: treasury, oracle: oracle
        });
    }

    /// @dev Without a broadcast the script contract itself sends every deployment call.
    function _dryRun(DevnetInputs memory inputs) internal returns (Deployment memory) {
        return script.deploy(inputs, address(script));
    }

    // ---------------------------------------------------------------------------------------
    // Chain and inputs
    // ---------------------------------------------------------------------------------------

    function test_refusesOtherChains() public {
        vm.chainId(MAINNET_CHAIN_ID);
        vm.expectRevert(abi.encodeWithSelector(DeployDevnet.WrongChain.selector, MAINNET_CHAIN_ID));
        _dryRun(_inputs());

        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(DeployDevnet.WrongChain.selector, 1));
        _dryRun(_inputs());
    }

    function test_refusesZeroGenesisTime() public {
        DevnetInputs memory inputs = _inputs();
        inputs.genesisTime = 0;
        vm.expectRevert(DeployDevnet.ZeroGenesisTime.selector);
        _dryRun(inputs);
    }

    function test_refusesGenesisTimeInFuture() public {
        DevnetInputs memory inputs = _inputs();
        inputs.genesisTime = uint64(block.timestamp + 1);
        vm.expectRevert(
            abi.encodeWithSelector(DeployDevnet.GenesisTimeInFuture.selector, inputs.genesisTime, block.timestamp)
        );
        _dryRun(inputs);
    }

    function test_refusesGenesisTimeOtherThanTheDevnets() public {
        DevnetInputs memory inputs = _inputs();
        inputs.genesisTime = DEVNET_GENESIS_TIME - 6;
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDevnet.GenesisTimeMismatch.selector, DEVNET_GENESIS_TIME - 6, DEVNET_GENESIS_TIME
            )
        );
        _dryRun(inputs);
    }

    /// @dev Every block of the chain has timestamp genesis + slot × 6. A chain whose head is off
    ///      that grid has another genesis time (e.g. the devnet was re-genesised), whatever the
    ///      input says.
    function test_refusesChainClockOffTheSlotGrid() public {
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDevnet.ChainClockOffSlotGrid.selector, DEVNET_GENESIS_TIME, vm.getBlockTimestamp()
            )
        );
        _dryRun(_inputs());
    }

    function test_refusesSlotTimeOtherThanSixSeconds() public {
        DevnetInputs memory inputs = _inputs();
        inputs.secondsPerSlot = 12;
        vm.expectRevert(abi.encodeWithSelector(DeployDevnet.WrongSecondsPerSlot.selector, 12, 6));
        _dryRun(inputs);
    }

    function test_refusesZeroAddresses() public {
        DevnetInputs memory inputs = _inputs();
        inputs.multisig = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ZeroAddress.selector, "multisig"));
        _dryRun(inputs);

        inputs = _inputs();
        inputs.treasury = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ZeroAddress.selector, "treasury"));
        _dryRun(inputs);

        inputs = _inputs();
        inputs.oracle = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ZeroAddress.selector, "oracle"));
        _dryRun(inputs);
    }

    // ---------------------------------------------------------------------------------------
    // Preflight: system contracts
    // ---------------------------------------------------------------------------------------

    function test_refusesMissingDepositContract() public {
        vm.etch(PoolConstants.DEPOSIT_CONTRACT, "");
        vm.expectRevert(
            abi.encodeWithSelector(DeployDevnet.MissingSystemContract.selector, PoolConstants.DEPOSIT_CONTRACT)
        );
        _dryRun(_inputs());
    }

    function test_refusesMissingWithdrawalRequestContract() public {
        vm.etch(WITHDRAWAL_REQUESTS, "");
        vm.expectRevert(abi.encodeWithSelector(DeployDevnet.MissingSystemContract.selector, WITHDRAWAL_REQUESTS));
        _dryRun(_inputs());
    }

    // ---------------------------------------------------------------------------------------
    // Dry run
    // ---------------------------------------------------------------------------------------

    function test_dryRunOnLocalChain19129() public {
        Deployment memory d = _dryRun(_inputs());
        address timelock = address(d.timelock);

        assertEq(d.beacon.owner(), timelock, "beacon owner");
        assertEq(d.beacon.implementation(), d.implementation, "beacon implementation");
        assertEq(d.registry.owner(), timelock, "registry owner");
        assertEq(d.registry.beacon(), address(d.beacon), "registry beacon");
        assertEq(d.registry.seedAssets(), SEED, "seed");
        assertEq(d.splitter, d.registry.commissionSplitter(), "splitter from the registry");
        assertEq(ICommissionSplitter(d.splitter).registry(), address(d.registry), "splitter bound");
        assertEq(ICommissionSplitter(d.splitter).treasury(), treasury, "treasury");
        assertEq(d.committee, address(0), "no committee with an EOA oracle (D3)");
        assertEq(d.poolOracle, oracle, "pool oracle");
        assertEq(d.timelock.getMinDelay(), 1 hours, "timelock delay (A4)");
    }

    function test_dryRun_rolesAfterDeploy() public {
        Deployment memory d = _dryRun(_inputs());
        bytes32[4] memory roles = [
            d.timelock.DEFAULT_ADMIN_ROLE(),
            d.timelock.PROPOSER_ROLE(),
            d.timelock.EXECUTOR_ROLE(),
            d.timelock.CANCELLER_ROLE()
        ];
        for (uint256 i; i < roles.length; ++i) {
            assertFalse(d.timelock.hasRole(roles[i], address(script)), "deployer role");
        }
        assertTrue(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), multisig), "multisig proposes");
        assertTrue(d.timelock.hasRole(d.timelock.EXECUTOR_ROLE(), multisig), "multisig executes");
        assertTrue(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), multisig), "guardian cancels");
    }

    /// @dev The post-deploy steps of docs/deploy-devnet.md: the first pool through the timelock.
    function test_firstPoolThroughTimelockAfterOneHour() public {
        Deployment memory d = _dryRun(_inputs());
        IStakingPoolRegistry.PoolParams memory params = IStakingPoolRegistry.PoolParams({
            name: "Devnet pool 1",
            operator: operator,
            oracle: d.poolOracle,
            guardian: multisig,
            commissionRecipient: d.splitter,
            commissionBps: 1000,
            minDeposit: 1 ether
        });
        bytes memory data = abi.encodeCall(d.registry.createPool, (params));
        vm.deal(multisig, SEED);

        vm.prank(multisig);
        d.timelock.schedule(address(d.registry), SEED, data, bytes32(0), bytes32(0), 1 hours);
        uint256 ready = vm.getBlockTimestamp() + 1 hours;
        vm.warp(ready - 1);
        vm.prank(multisig);
        vm.expectRevert(); // OZ TimelockUnexpectedOperationState: not ready one second early
        d.timelock.execute{value: SEED}(address(d.registry), SEED, data, bytes32(0), bytes32(0));

        vm.warp(ready);
        vm.prank(multisig);
        d.timelock.execute{value: SEED}(address(d.registry), SEED, data, bytes32(0), bytes32(0));

        assertEq(d.registry.poolCount(), 1);
        IStakingPool pool = IStakingPool(d.registry.poolAt(0));
        assertEq(pool.owner(), address(d.timelock), "pool owner");
        assertEq(pool.oracle(), oracle, "pool oracle");
        assertEq(pool.commissionRecipient(), d.splitter, "commission to the splitter");
        assertEq(pool.totalAssets(), SEED, "seeded with 1 CMU");
        assertEq(pool.commissionTimelock(), 1 hours, "devnet commission timelock (D2)");
        assertEq(pool.forcedExitDelay(), 1 hours, "devnet forced exit delay (D13)");
    }

    /// @dev The real entry point: inputs from the environment, sent through a broadcast. The only
    ///      test here that sets environment variables, so parallel tests never race on them.
    function test_run_readsInputsFromEnvironment() public {
        vm.setEnv("DEVNET_GENESIS_TIME", vm.toString(uint256(DEVNET_GENESIS_TIME)));
        vm.setEnv("DEVNET_SECONDS_PER_SLOT", "6");
        vm.setEnv("DEVNET_MULTISIG", vm.toString(multisig));
        vm.setEnv("DEVNET_TREASURY", vm.toString(treasury));
        vm.setEnv("DEVNET_ORACLE", vm.toString(oracle));

        Deployment memory d = script.run();

        assertEq(d.poolOracle, oracle, "oracle from the environment");
        assertEq(ICommissionSplitter(d.splitter).treasury(), treasury, "treasury from the environment");
        assertTrue(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), multisig), "multisig from the environment");
        assertEq(d.timelock.getMinDelay(), 1 hours);
    }

    // ---------------------------------------------------------------------------------------
    // Pool constants vs the devnet beacon config
    // ---------------------------------------------------------------------------------------

    /// @dev Re-check these against chain 1912's beacon config before any 1912 deploy.
    function test_poolConstantsMatchDevnetBeaconConfig() public pure {
        assertEq(PoolConstants.SLOTS_PER_EPOCH, BEACON_SLOTS_PER_EPOCH, "SLOTS_PER_EPOCH");
        assertEq(
            PoolConstants.MIN_VALIDATOR_WITHDRAWABILITY_DELAY_EPOCHS,
            BEACON_MIN_VALIDATOR_WITHDRAWABILITY_DELAY,
            "MIN_VALIDATOR_WITHDRAWABILITY_DELAY"
        );
        assertEq(PoolConstants.FRAME_SLOTS, ORACLE_FRAME_EPOCHS * BEACON_SLOTS_PER_EPOCH, "FRAME_SLOTS");
        assertEq(PoolConstants.FRAME_SLOTS, ORACLE_FRAME_SLOTS, "FRAME_SLOTS = 7 200");
    }
}
