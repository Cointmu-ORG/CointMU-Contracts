// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DeployConfig, DeployStaking, Deployment} from "../../script/DeployStaking.sol";
import {IOracleCommittee} from "../../src/interfaces/IOracleCommittee.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {ScenarioBase} from "./Base.t.sol";

/// @dev What DeployStaking accepts on chain 1912 (spec 5.5). Each test changes one value of a config
///      that passes.
contract DeployMainnetConfigTest is ScenarioBase {
    uint256 internal constant MAINNET = 1912;
    uint256 internal constant NO_MAXIMUM = type(uint32).max;

    function setUp() public override {
        super.setUp();
        vm.chainId(MAINNET);
        vm.etch(proposer, hex"00");
        vm.etch(guardian, hex"00");
    }

    /// @dev External so expectRevert sees the library's revert one call deeper.
    function deployExternal(DeployConfig memory cfg) external returns (Deployment memory) {
        return DeployStaking.deploy(cfg);
    }

    function _mainnetConfig() internal view returns (DeployConfig memory cfg) {
        cfg = _config();
        (cfg.expectedStakeGwei, cfg.defaults.maxRewardAprBps) = (2048e9, 110_000);
        cfg.defaults.commissionTimelock = 14 days;
        cfg.defaults.maxReportGap = 1 days;
    }

    function _setCommittee(DeployConfig memory cfg, uint256 count, uint8 quorum) internal view {
        cfg.committeeMembers = new address[](count);
        for (uint256 i; i < count; ++i) {
            cfg.committeeMembers[i] = members[i];
        }
        cfg.committeeQuorum = quorum;
    }

    function _expectNotAllowed(
        DeployConfig memory cfg,
        string memory what,
        uint256 value,
        uint256 minimum,
        uint256 maximum
    ) internal {
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.ValueNotAllowed.selector, what, value, minimum, maximum));
        this.deployExternal(cfg);
    }

    function test_mainnet_specValuesPass() public {
        DeployConfig memory cfg = _mainnetConfig();
        this.deployExternal(cfg);
        _setCommittee(cfg, 3, 2);
        assertEq(IOracleCommittee(this.deployExternal(cfg).committee).quorum(), 2);
    }

    /// @dev The exit timings follow the slot length.
    function test_mainnet_exitTimingsAtTwelveSecondSlots() public {
        DeployConfig memory cfg = _mainnetConfig();
        cfg.secondsPerSlot = 12;
        cfg.defaults.maxRewardAprBps = 55_000; // half as many epochs a year
        _expectNotAllowed(cfg, "minExitAge", 52_224, 104_448, 104_448);
        (cfg.defaults.minExitAge, cfg.defaults.exitRequestTimeout) = (104_448, 88_320);
        this.deployExternal(cfg);
    }

    // ---------------------------------------------------------------------------------------
    // Oracle committee (D3)
    // ---------------------------------------------------------------------------------------

    function test_mainnet_singleAddressOracleRefused() public {
        DeployConfig memory cfg = _mainnetConfig();
        _setCommittee(cfg, 0, 0);
        cfg.oracle = bob;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.CommitteeTooSmall.selector, 0, 3));
        this.deployExternal(cfg);
    }

    function test_mainnet_committeeOfTwoRefused() public {
        DeployConfig memory cfg = _mainnetConfig();
        _setCommittee(cfg, 2, 2);
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.CommitteeTooSmall.selector, 2, 3));
        this.deployExternal(cfg);
    }

    /// @dev The committee's and the registry's constructors make these checks on every chain.
    function test_mainnet_constructorsRefuseBadMembersQuorumAndTreasury() public {
        DeployConfig memory cfg = _mainnetConfig();
        _setCommittee(cfg, 3, 1);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidQuorum.selector, 1, 3));
        this.deployExternal(cfg);

        _setCommittee(cfg, 3, 2);
        address[2] memory refused = [address(0), members[0]]; // zero, then a duplicate
        for (uint256 i; i < refused.length; ++i) {
            cfg.committeeMembers[2] = refused[i];
            vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidMember.selector, refused[i]));
            this.deployExternal(cfg);
        }

        cfg = _mainnetConfig();
        cfg.treasury = address(0);
        vm.expectRevert(IStakingPoolRegistry.ZeroAddress.selector);
        this.deployExternal(cfg);
    }

    // ---------------------------------------------------------------------------------------
    // Proposer and guardian (D4)
    // ---------------------------------------------------------------------------------------

    function _expectNotAContract(string memory what, address account) internal {
        DeployConfig memory cfg = _mainnetConfig();
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.NotAContract.selector, what, account));
        this.deployExternal(cfg);
    }

    function test_mainnet_proposerWithoutCodeRefused() public {
        vm.etch(proposer, "");
        _expectNotAContract("proposer", proposer);
    }

    function test_mainnet_guardianWithoutCodeRefused() public {
        vm.etch(guardian, "");
        _expectNotAContract("guardian", guardian);
    }

    /// @dev An EOA with an EIP-7702 delegation has code, but one key still controls it.
    function test_mainnet_delegatedAccountRefused() public {
        (address account, uint256 key) = makeAddrAndKey("delegatedAccount");
        vm.signAndAttachDelegation(address(d.timelock), key);
        vm.prank(alice);
        (bool isAttached,) = account.call("");
        assertTrue(isAttached);
        assertEq(account.code.length, 23);
        DeployConfig memory cfg = _mainnetConfig();
        cfg.proposer = account;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.NotAContract.selector, "proposer", account));
        this.deployExternal(cfg);
    }

    // ---------------------------------------------------------------------------------------
    // Genesis time
    // ---------------------------------------------------------------------------------------

    function _expectGenesisRefused(uint64 genesisTime) internal {
        DeployConfig memory cfg = _mainnetConfig();
        cfg.genesisTime = genesisTime;
        vm.expectRevert(abi.encodeWithSelector(DeployStaking.InvalidGenesisTime.selector, genesisTime, block.timestamp));
        this.deployExternal(cfg);
    }

    function test_mainnet_zeroGenesisTimeRefused() public {
        vm.warp(block.timestamp / SECONDS_PER_SLOT * SECONDS_PER_SLOT); // on the slot grid of zero
        _expectGenesisRefused(0);
    }

    function test_mainnet_futureGenesisTimeRefused() public {
        _expectGenesisRefused(uint64(block.timestamp + SECONDS_PER_SLOT));
    }

    function test_mainnet_genesisTimeOffTheSlotGridRefused() public {
        _expectGenesisRefused(GENESIS_TIME + 1);
    }

    // ---------------------------------------------------------------------------------------
    // Seed and pool defaults (D2, D13)
    // ---------------------------------------------------------------------------------------

    function test_mainnet_seedIsOneCmu() public {
        DeployConfig memory cfg = _mainnetConfig();
        uint256[2] memory refused = [uint256(1 ether - 1), 1 ether + 1];
        for (uint256 i; i < refused.length; ++i) {
            cfg.seedAssets = refused[i];
            _expectNotAllowed(cfg, "seedAssets", refused[i], 1 ether, 1 ether);
        }
    }

    function test_mainnet_commissionTimelockAtLeastFourteenDays() public {
        DeployConfig memory cfg = _mainnetConfig();
        cfg.defaults.commissionTimelock = 14 days - 1;
        _expectNotAllowed(cfg, "commissionTimelock", 14 days - 1, 14 days, NO_MAXIMUM);
    }

    function test_mainnet_forcedExitDelayIsThreeDays() public {
        DeployConfig memory cfg = _mainnetConfig();
        uint64[2] memory refused = [uint64(3 days - 1), 3 days + 1];
        for (uint256 i; i < refused.length; ++i) {
            cfg.defaults.forcedExitDelay = refused[i];
            _expectNotAllowed(cfg, "forcedExitDelay", refused[i], 3 days, 3 days);
        }
    }

    function test_mainnet_maxLossIsOneToFiveHundredBps() public {
        DeployConfig memory cfg = _mainnetConfig();
        uint16[2] memory refused = [0, 501];
        for (uint256 i; i < refused.length; ++i) {
            cfg.defaults.maxLossBps = refused[i];
            _expectNotAllowed(cfg, "maxLossBps", refused[i], 1, 500);
        }
    }

    function test_mainnet_maxReportGapIsOneDay() public {
        DeployConfig memory cfg = _mainnetConfig();
        uint64[2] memory refused = [uint64(1 days - 1), 1 days + 1];
        for (uint256 i; i < refused.length; ++i) {
            cfg.defaults.maxReportGap = refused[i];
            _expectNotAllowed(cfg, "maxReportGap", refused[i], 1 days, 1 days);
        }
    }

    function test_mainnet_timelockDelayIsNotLongerThanSevenDays() public {
        DeployConfig memory cfg = _mainnetConfig();
        cfg.timelockDelay = 7 days + 1;
        _expectNotAllowed(cfg, "timelockDelay", 7 days + 1, 7 days, 7 days);
    }

    /// @dev Limits that `createPool` would check only after the timelock.
    function test_mainnet_valuesNoPoolAcceptsRefused() public {
        DeployConfig memory cfg = _mainnetConfig();
        cfg.defaults.vettedKeyLimit = 1501;
        _expectNotAllowed(cfg, "vettedKeyLimit", 1501, 1, 1500);
        cfg = _mainnetConfig();
        cfg.defaults.bufferTargetBps = 10_001;
        _expectNotAllowed(cfg, "bufferTargetBps", 10_001, 0, 10_000);
        cfg = _mainnetConfig();
        (cfg.expectedStakeGwei, cfg.defaults.maxRewardAprBps) = (400e9, 200_001);
        _expectNotAllowed(cfg, "maxRewardAprBps", 200_001, 1, 200_000);
    }

    function test_mainnet_lossConfirmSlotsAtLeastTwoFrames() public {
        DeployConfig memory cfg = _mainnetConfig();
        cfg.defaults.lossConfirmSlots = 14_399;
        _expectNotAllowed(cfg, "lossConfirmSlots", 14_399, 14_400, NO_MAXIMUM);
    }

    function test_mainnet_minExitAgeMatchesTheBeaconDelay() public {
        DeployConfig memory cfg = _mainnetConfig();
        uint64[2] memory refused = [uint64(52_223), 52_225];
        for (uint256 i; i < refused.length; ++i) {
            cfg.defaults.minExitAge = refused[i];
            _expectNotAllowed(cfg, "minExitAge", refused[i], 52_224, 52_224);
        }
    }

    function test_mainnet_exitRequestTimeoutMatchesTheExitEpoch() public {
        DeployConfig memory cfg = _mainnetConfig();
        uint64[2] memory refused = [uint64(44_159), 44_161];
        for (uint256 i; i < refused.length; ++i) {
            cfg.defaults.exitRequestTimeout = refused[i];
            _expectNotAllowed(cfg, "exitRequestTimeout", refused[i], 44_160, 44_160);
        }
    }

    /// @dev The devnet keeps its short timings, one oracle address and EOA roles.
    function test_devnet_settingsStillPassElsewhere() public {
        vm.chainId(19_129);
        vm.etch(proposer, "");
        vm.etch(guardian, "");
        DeployConfig memory cfg = _config();
        _setCommittee(cfg, 0, 0);
        cfg.oracle = bob;
        cfg.timelockDelay = 1 hours;
        (cfg.defaults.commissionTimelock, cfg.defaults.forcedExitDelay) = (1 hours, 1 hours);
        assertEq(this.deployExternal(cfg).poolOracle, bob);
    }
}
