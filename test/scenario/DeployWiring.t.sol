// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {DeployConfig, DeployStaking, Deployment} from "../../script/DeployStaking.sol";
import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {OracleCommittee} from "../../src/oracle/OracleCommittee.sol";
import {StakingPool} from "../../src/pool/StakingPool.sol";
import {StakingPoolRegistry} from "../../src/registry/StakingPoolRegistry.sol";
import {ScenarioBase} from "./Base.t.sol";

/// @dev One test per WiringMismatch reason of DeployStaking.checkWiring: each changes one wire of
///      a correct deployment and expects exactly that reason. Real contracts are re-wired through
///      the timelock where an owner can do it; owners fixed at construction get a second contract
///      with the wrong owner; the two splitter wires the registry's constructor cannot produce
///      are mocked.
contract DeployWiringTest is ScenarioBase {
    function checkWiringExternal(Deployment memory deployment, DeployConfig memory cfg) external view {
        DeployStaking.checkWiring(deployment, cfg);
    }

    function _expectMismatch(string memory reason, Deployment memory deployment, DeployConfig memory cfg) internal {
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, reason));
        this.checkWiringExternal(deployment, cfg);
    }

    function _asTimelock() internal {
        vm.prank(address(d.timelock));
    }

    function _registry(address owner, address beacon, uint256 seed) internal returns (StakingPoolRegistry) {
        return new StakingPoolRegistry(owner, beacon, seed, _defaults(), treasury);
    }

    function test_untouchedDeploymentPasses() public view {
        this.checkWiringExternal(d, _config());
    }

    // ---------------------------------------------------------------------------------------
    // Timelock delay, beacon, registry
    // ---------------------------------------------------------------------------------------

    function test_wrongTimelockDelay() public {
        _asTimelock();
        d.timelock.updateDelay(TIMELOCK_DELAY + 1);
        _expectMismatch("timelock delay", d, _config());
    }

    function test_wrongBeaconOwner() public {
        _asTimelock();
        d.beacon.transferOwnership(alice);
        _expectMismatch("beacon owner", d, _config());
    }

    function test_wrongBeaconImplementation() public {
        address other = address(new StakingPool(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT));
        _asTimelock();
        d.beacon.upgradeTo(other);
        _expectMismatch("beacon implementation", d, _config());
    }

    function test_wrongDepositContract() public {
        DeployConfig memory cfg = _config();
        cfg.depositContract = _createDepositContract();
        _expectMismatch("deposit contract", d, cfg);
    }

    function test_wrongRegistryOwner() public {
        Deployment memory bad = d;
        bad.registry = _registry(alice, address(d.beacon), SEED);
        _expectMismatch("registry owner", bad, _config());
    }

    function test_wrongRegistryBeacon() public {
        Deployment memory bad = d;
        address otherBeacon = address(new UpgradeableBeacon(d.implementation, address(d.timelock)));
        bad.registry = _registry(address(d.timelock), otherBeacon, SEED);
        _expectMismatch("registry beacon", bad, _config());
    }

    function test_wrongRegistrySeed() public {
        Deployment memory bad = d;
        bad.registry = _registry(address(d.timelock), address(d.beacon), SEED + 1);
        _expectMismatch("registry seed", bad, _config());
    }

    // ---------------------------------------------------------------------------------------
    // Splitter
    // ---------------------------------------------------------------------------------------

    function test_splitterNotTheRegistrys() public {
        Deployment memory bad = d;
        bad.splitter = _registry(address(d.timelock), address(d.beacon), SEED).commissionSplitter();
        _expectMismatch("splitter", bad, _config());
    }

    /// @dev The registry's constructor always binds its own splitter, so this wire is mocked.
    function test_splitterBoundToAnotherRegistry() public {
        vm.mockCall(d.splitter, abi.encodeCall(ICommissionSplitter.registry, ()), abi.encode(alice));
        _expectMismatch("splitter registry", d, _config());
    }

    /// @dev The splitter's owner is the registry's owner by construction, so this wire is mocked.
    function test_wrongSplitterOwner() public {
        vm.mockCall(d.splitter, abi.encodeCall(ICommissionSplitter.owner, ()), abi.encode(alice));
        _expectMismatch("splitter owner", d, _config());
    }

    function test_wrongSplitterTreasury() public {
        _asTimelock();
        ICommissionSplitter(d.splitter).setTreasury(alice);
        _expectMismatch("splitter treasury", d, _config());
    }

    // ---------------------------------------------------------------------------------------
    // Committee and pool oracle
    // ---------------------------------------------------------------------------------------

    function test_committeeBoundToAnotherRegistry() public {
        Deployment memory bad = d;
        bad.committee = address(new OracleCommittee(address(d.timelock), alice, members, QUORUM));
        bad.poolOracle = bad.committee;
        _expectMismatch("committee registry", bad, _config());
    }

    function test_wrongCommitteeOwner() public {
        Deployment memory bad = d;
        bad.committee = address(new OracleCommittee(alice, address(d.registry), members, QUORUM));
        bad.poolOracle = bad.committee;
        _expectMismatch("committee owner", bad, _config());
    }

    function test_wrongCommitteeQuorum() public {
        _asTimelock();
        OracleCommittee(d.committee).setMembers(members, QUORUM + 1);
        _expectMismatch("committee quorum", d, _config());
    }

    function test_wrongCommitteeMember() public {
        address[] memory changed = members;
        changed[4] = alice;
        _asTimelock();
        OracleCommittee(d.committee).setMembers(changed, QUORUM);
        _expectMismatch("committee members", d, _config());
    }

    function test_committeeMissingAMember() public {
        address[] memory fewer = new address[](members.length - 1);
        for (uint256 i; i < fewer.length; ++i) {
            fewer[i] = members[i];
        }
        _asTimelock();
        OracleCommittee(d.committee).setMembers(fewer, QUORUM);
        _expectMismatch("committee members", d, _config());
    }

    function test_poolOracleNotTheCommittee() public {
        Deployment memory bad = d;
        bad.poolOracle = alice;
        _expectMismatch("pool oracle", bad, _config());
    }

    function test_poolOracleNotTheConfiguredEoa() public {
        DeployConfig memory cfg = _config();
        cfg.committeeMembers = new address[](0);
        cfg.oracle = makeAddr("devnetOracle");
        Deployment memory devnet = DeployStaking.deploy(cfg);
        devnet.poolOracle = alice;
        _expectMismatch("pool oracle", devnet, cfg);
    }

    // ---------------------------------------------------------------------------------------
    // Timelock roles
    // ---------------------------------------------------------------------------------------

    function test_proposerMissingProposerRole() public {
        bytes32 role = d.timelock.PROPOSER_ROLE();
        _asTimelock();
        d.timelock.revokeRole(role, proposer);
        _expectMismatch("proposer role", d, _config());
    }

    function test_proposerMissingExecutorRole() public {
        bytes32 role = d.timelock.EXECUTOR_ROLE();
        _asTimelock();
        d.timelock.revokeRole(role, proposer);
        _expectMismatch("executor role", d, _config());
    }

    function test_guardianMissingCancellerRole() public {
        bytes32 role = d.timelock.CANCELLER_ROLE();
        _asTimelock();
        d.timelock.revokeRole(role, guardian);
        _expectMismatch("guardian canceller role", d, _config());
    }

    function test_guardianThatProposes() public {
        bytes32 role = d.timelock.PROPOSER_ROLE();
        _asTimelock();
        d.timelock.grantRole(role, guardian);
        _expectMismatch("guardian must not propose", d, _config());
    }

    function test_guardianThatExecutes() public {
        bytes32 role = d.timelock.EXECUTOR_ROLE();
        _asTimelock();
        d.timelock.grantRole(role, guardian);
        _expectMismatch("guardian must not execute", d, _config());
    }

    function test_timelockNotSelfAdministered() public {
        bytes32 role = d.timelock.DEFAULT_ADMIN_ROLE();
        _asTimelock();
        d.timelock.renounceRole(role, address(d.timelock));
        _expectMismatch("timelock self-admin", d, _config());
    }

    /// @dev `_config().deployer` is this contract, which deployed `d`. Each role on its own.
    function test_deployerStillHoldingARole() public {
        bytes32[4] memory roles = [
            d.timelock.DEFAULT_ADMIN_ROLE(),
            d.timelock.PROPOSER_ROLE(),
            d.timelock.EXECUTOR_ROLE(),
            d.timelock.CANCELLER_ROLE()
        ];
        for (uint256 i; i < roles.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            _asTimelock();
            d.timelock.grantRole(roles[i], address(this));
            _expectMismatch("deployer holds a timelock role", d, _config());
            vm.revertToState(snapshot);
        }
    }
}
