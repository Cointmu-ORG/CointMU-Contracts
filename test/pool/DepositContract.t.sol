// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {StakingPool} from "../../src/pool/StakingPool.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";

/// @dev A pool on a chain that has the deposit contract at an ordinary address, as chain 1912 does.
contract DepositContractTest is PoolFixture {
    /// CointMU-Node mainnet/contracts/deposit-contract.json, `runtime_code_keccak`. Written out here
    /// so that a changed constant in the pool fails the test.
    bytes32 internal constant RUNTIME_CODE_KECCAK = 0x6c029a231254fadb724d63be769f75eedd66362df034a3e663252b49d062a666;

    address internal other;

    function setUp() public override {
        super.setUp();
        other = _createDepositContract();
        pool = new PoolHarness(GENESIS_TIME, SECONDS_PER_SLOT, other);
        pool.exposed_initializePool{value: SEED}(_params(), _defaults(), owner, registry);
    }

    function test_deployedCodeHasThePinnedHash() public view {
        assertNotEq(other, DEPOSIT_CONTRACT);
        assertEq(other.codehash, RUNTIME_CODE_KECCAK);
        assertEq(pool.depositContract(), other);
    }

    function test_predepositAndStakeGoToThatAddress() public {
        _deposit(alice, 100 ether);
        uint256[] memory ids = _addKey();
        vm.prank(operator);
        pool.predeposit(ids);
        assertEq(other.balance, 1 ether);

        vm.warp(block.timestamp + 1 days);
        IStakingPool.OracleReport memory report;
        report.refSlot = _currentSlot();
        report.clBalanceGwei = 1e9;
        report.clProcessedDepositsGwei = 1e9;
        report.confirmedValidatorIds = ids;
        vm.prank(oracle);
        pool.submitReport(report);
        vm.prank(operator);
        pool.stake(ids);

        assertEq(other.balance, 32 ether);
        assertEq(DEPOSIT_CONTRACT.balance, 0);
    }

    function test_constructorRefusesOtherCode() public {
        address creationCode = makeAddr("creation code as runtime code");
        vm.etch(creationCode, vm.parseBytes(vm.trim(vm.readFile("test/fixtures/deposit_contract.creation.hex"))));
        address[4] memory wrong = [address(0), makeAddr("no code"), address(splitter), creationCode];
        for (uint256 i; i < wrong.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(IStakingPool.InvalidDepositContract.selector, wrong[i]));
            new StakingPool(GENESIS_TIME, SECONDS_PER_SLOT, wrong[i]);
        }
    }

    function _addKey() private returns (uint256[] memory ids) {
        bytes[] memory pubkeys = new bytes[](1);
        bytes[] memory signatures = new bytes[](1);
        pubkeys[0] = new bytes(48);
        signatures[0] = new bytes(96);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        ids = new uint256[](1);
    }
}
