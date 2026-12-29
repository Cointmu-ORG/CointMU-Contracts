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
        cfg.defaults.commissionTimelock = 14 days;
        cfg.defaults.maxReportGap = 1 days;
        _setStakeAndBound(cfg, 2048e9, 110_000);
        _installSafes();
        Deployment memory mainnet = this.deployExternal(cfg);
        assertEq(mainnet.timelock.getMinDelay(), 7 days);
    }

    /// @dev Chain 1912 needs contract code at the proposer and the guardian.
    function _installSafes() internal {
        vm.etch(proposer, hex"00");
        vm.etch(guardian, hex"00");
    }

    function test_devnet_oneHourDelayAllowed() public {
        vm.chainId(19_129);
        DeployConfig memory cfg = _deployer();
        cfg.timelockDelay = 1 hours;
        assertEq(this.deployExternal(cfg).timelock.getMinDelay(), 1 hours);
    }

    function test_zeroDeployerReverts() public {
        DeployConfig memory cfg = _deployer();
        cfg.deployer = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ZeroAddress.selector, "deployer"));
        this.deployExternal(cfg);
    }

    function test_zeroProposerReverts() public {
        DeployConfig memory cfg = _deployer();
        cfg.proposer = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ZeroAddress.selector, "proposer"));
        this.deployExternal(cfg);
    }

    function test_zeroGuardianReverts() public {
        DeployConfig memory cfg = _deployer();
        cfg.guardian = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ZeroAddress.selector, "guardian"));
        this.deployExternal(cfg);
    }

    // ---------------------------------------------------------------------------------------
    // Rise bound against the expected stake (spec 5.5)
    // ---------------------------------------------------------------------------------------

    function _setStakeAndBound(DeployConfig memory cfg, uint256 stakeGwei, uint32 boundBps) internal pure {
        (cfg.expectedStakeGwei, cfg.defaults.maxRewardAprBps) = (stakeGwei, boundBps);
    }

    function test_mainnet_needsTheExpectedStake() public {
        vm.chainId(MAINNET);
        DeployConfig memory cfg = _deployer();
        vm.expectRevert(DeployStaking.ExpectedStakeMissing.selector);
        this.deployExternal(cfg);
    }

    function test_mainnet_defaultBoundRefusedOnASmallNetwork() public {
        vm.chainId(MAINNET);
        DeployConfig memory cfg = _deployer();
        _setStakeAndBound(cfg, 2048e9, 1500);
        uint256 full = DeployStaking.fullRewardAprBps(2048e9, SECONDS_PER_SLOT);
        assertApproxEqAbs(full, 73_455, 1, "about 735 % a year");
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.RewardBoundMismatch.selector, 1500, full, 2 * full));
        this.deployExternal(cfg);
    }

    function test_rewardBound_rangeIsOneToTwoTimesFullRewards() public {
        uint32 full = uint32(DeployStaking.fullRewardAprBps(2048e9, SECONDS_PER_SLOT));
        DeployConfig memory cfg = _deployer();
        uint32[2] memory allowed = [full, 2 * full];
        uint32[2] memory refused = [full - 1, 2 * full + 1];
        for (uint256 i; i < 2; ++i) {
            _setStakeAndBound(cfg, 2048e9, allowed[i]);
            this.deployExternal(cfg);
            _setStakeAndBound(cfg, 2048e9, refused[i]);
            vm.expectRevert(
                abi.encodeWithSelector(DeployStaking.RewardBoundMismatch.selector, refused[i], full, 2 * full)
            );
            this.deployExternal(cfg);
        }
    }
}
