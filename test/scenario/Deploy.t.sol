// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DeployConfig, DeployStaking, Deployment} from "../../script/DeployStaking.sol";
import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {OracleCommittee} from "../../src/oracle/OracleCommittee.sol";
import {ScenarioBase} from "./Base.t.sol";

contract DeployTest is ScenarioBase {
    uint256 internal constant MAINNET = 1912;

    /// @dev External so expectRevert sees the library's revert one call deeper.
    function deployExternal(DeployConfig memory cfg) external returns (Deployment memory) {
        return DeployStaking.deploy(cfg);
    }

    function checkWiringExternal(Deployment memory deployment, DeployConfig memory cfg) external view {
        DeployStaking.checkWiring(deployment, cfg);
    }

    function _deployer() internal view returns (DeployConfig memory cfg) {
        cfg = _config();
        cfg.deployer = address(this); // deployExternal is called by this contract on itself
    }

    function test_wiring_matchesConfig() public view {
        assertEq(d.beacon.owner(), address(d.timelock), "beacon owner");
        assertEq(d.registry.owner(), address(d.timelock), "registry owner");
        assertEq(d.registry.beacon(), address(d.beacon), "registry beacon");
        assertEq(d.splitter, d.registry.commissionSplitter(), "splitter from the registry");
        assertEq(ICommissionSplitter(d.splitter).registry(), address(d.registry), "splitter bound");
        assertEq(ICommissionSplitter(d.splitter).treasury(), treasury, "treasury");
        assertEq(OracleCommittee(d.committee).registry(), address(d.registry), "committee bound");
        assertEq(OracleCommittee(d.committee).owner(), address(d.timelock), "committee owner");
        assertEq(d.poolOracle, d.committee, "pools report through the committee");
        assertEq(d.timelock.getMinDelay(), TIMELOCK_DELAY);
        assertEq(pool.oracle(), d.committee);
        assertEq(pool.owner(), address(d.timelock));
        assertEq(pool.commissionRecipient(), d.splitter);
    }

    function test_deployerHoldsNoRole() public view {
        bytes32[4] memory roles = [
            d.timelock.DEFAULT_ADMIN_ROLE(),
            d.timelock.PROPOSER_ROLE(),
            d.timelock.EXECUTOR_ROLE(),
            d.timelock.CANCELLER_ROLE()
        ];
        for (uint256 i; i < roles.length; ++i) {
            assertFalse(d.timelock.hasRole(roles[i], address(this)), "deployer role");
        }
        assertTrue(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), guardian));
        assertFalse(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), guardian));
        assertFalse(d.timelock.hasRole(d.timelock.EXECUTOR_ROLE(), guardian));
        assertTrue(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), proposer));
        assertTrue(d.timelock.hasRole(d.timelock.EXECUTOR_ROLE(), proposer));
    }

    function test_singleEoaOracle_hasNoCommittee() public {
        DeployConfig memory cfg = _deployer();
        cfg.committeeMembers = new address[](0);
        cfg.oracle = makeAddr("devnetOracle");
        Deployment memory devnet = this.deployExternal(cfg);
        assertEq(devnet.committee, address(0));
        assertEq(devnet.poolOracle, cfg.oracle);
    }

    function test_oracleConfig_exactlyOneWay() public {
        DeployConfig memory cfg = _deployer();
        cfg.oracle = makeAddr("devnetOracle"); // and committee members
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.InvalidOracleConfig.selector, cfg.oracle, 5));
        this.deployExternal(cfg);

        cfg.oracle = address(0);
        cfg.committeeMembers = new address[](0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.InvalidOracleConfig.selector, address(0), 0));
        this.deployExternal(cfg);
    }

    /// @dev Spec D4/D17: proposer, executor and guardian may all be the one maintainers Safe.
    function test_guardianMayBeTheProposerSafe() public {
        DeployConfig memory cfg = _deployer();
        cfg.guardian = cfg.proposer;
        Deployment memory sameSafe = this.deployExternal(cfg);
        assertTrue(sameSafe.timelock.hasRole(sameSafe.timelock.CANCELLER_ROLE(), cfg.proposer));
    }

    function test_checkWiring_catchesGuardianThatProposes() public {
        DeployConfig memory cfg = _config();
        cfg.guardian = makeAddr("otherGuardian");
        bytes32 canceller = d.timelock.CANCELLER_ROLE();
        bytes32 proposerRole = d.timelock.PROPOSER_ROLE();
        vm.startPrank(address(d.timelock));
        d.timelock.grantRole(canceller, cfg.guardian);
        d.timelock.grantRole(proposerRole, cfg.guardian);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "guardian must not propose"));
        this.checkWiringExternal(d, cfg);
    }

    function test_mainnet_timelockDelayBelowSevenDaysReverts() public {
        vm.chainId(MAINNET);
        DeployConfig memory cfg = _deployer();
        cfg.timelockDelay = 7 days - 1;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.TimelockDelayTooShort.selector, 7 days - 1, 7 days));
        this.deployExternal(cfg);
    }

    function test_mainnet_timelockDelayOfSevenDaysPasses() public {
        vm.chainId(MAINNET);
        DeployConfig memory cfg = _deployer();
        cfg.timelockDelay = 7 days;
        Deployment memory mainnet = this.deployExternal(cfg);
        assertEq(mainnet.timelock.getMinDelay(), 7 days);
    }

    function test_devnet_oneHourDelayAllowed() public {
        vm.chainId(19_129);
        DeployConfig memory cfg = _deployer();
        cfg.timelockDelay = 1 hours;
        assertEq(this.deployExternal(cfg).timelock.getMinDelay(), 1 hours);
    }

    function test_checkWiring_catchesMismatches() public {
        DeployConfig memory cfg = _config();
        Deployment memory bad = d;
        bad.poolOracle = alice;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "pool oracle"));
        this.checkWiringExternal(bad, cfg);

        bad = d;
        bad.committee = address(new OracleCommittee(address(d.timelock), alice, members, QUORUM));
        bad.poolOracle = bad.committee;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "committee registry"));
        this.checkWiringExternal(bad, cfg);

        cfg.treasury = alice;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "splitter treasury"));
        this.checkWiringExternal(d, cfg);
    }

    function test_checkWiring_catchesCommitteeQuorumMismatch() public {
        DeployConfig memory cfg = _config();
        cfg.committeeQuorum = QUORUM + 1;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "committee quorum"));
        this.checkWiringExternal(d, cfg);
    }

    function test_checkWiring_catchesCommitteeMembersMismatch() public {
        DeployConfig memory cfg = _config();
        cfg.committeeMembers[4] = alice;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "committee members"));
        this.checkWiringExternal(d, cfg);

        cfg = _config();
        address[] memory fewer = new address[](4);
        for (uint256 i; i < fewer.length; ++i) {
            fewer[i] = members[i];
        }
        cfg.committeeMembers = fewer;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "committee members"));
        this.checkWiringExternal(d, cfg);
    }

    function test_checkWiring_catchesDeployerRole() public {
        DeployConfig memory cfg = _config();
        cfg.deployer = proposer; // an account that holds timelock roles
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.WiringMismatch.selector, "deployer holds a timelock role"));
        this.checkWiringExternal(d, cfg);
    }
}
