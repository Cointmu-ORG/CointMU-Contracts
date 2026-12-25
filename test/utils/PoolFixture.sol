// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {SplitterMock} from "../mocks/SplitterMock.sol";
import {PoolHarness} from "./PoolHarness.sol";
import {SystemContracts} from "./SystemContracts.sol";

/// @dev Deploys a PoolHarness with D13 defaults and a 1 CMU seed. Tests set state the later
///      tasks own through the harness's exposed_* functions.
abstract contract PoolFixture is SystemContracts {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant EPOCH_SECONDS = 32 * SECONDS_PER_SLOT;
    uint256 internal constant SEED = 1 ether;
    uint256 internal constant MIN_DEPOSIT = 1 ether;
    uint16 internal constant COMMISSION_BPS = 1000;
    uint256 internal constant VIRTUAL = 1e3;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal oracle = makeAddr("oracle");
    address internal guardian = makeAddr("guardian");
    address internal recipient;
    SplitterMock internal splitter;
    address internal registry = makeAddr("registry");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    PoolHarness internal pool;

    function setUp() public virtual {
        vm.warp(GENESIS_TIME + 30 days);
        _installDepositContract();
        splitter = new SplitterMock();
        recipient = address(splitter);
        pool = new PoolHarness(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
        pool.exposed_initializePool{value: SEED}(_params(), _defaults(), owner, registry);
        vm.deal(alice, 1_000_000 ether);
        vm.deal(bob, 1_000_000 ether);
    }

    function _params() internal view virtual returns (IStakingPoolRegistry.PoolParams memory) {
        return IStakingPoolRegistry.PoolParams({
            name: "Test pool",
            operator: operator,
            oracle: oracle,
            guardian: guardian,
            commissionRecipient: recipient,
            commissionBps: COMMISSION_BPS,
            minDeposit: MIN_DEPOSIT
        });
    }

    /// @dev D13 values; the exit timings follow plan A5 with 6 s slots.
    function _defaults() internal pure virtual returns (PoolDefaults memory) {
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

    function _currentSlot() internal view returns (uint64) {
        return uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
    }

    /// @dev A report at the current slot that changes nothing: same CL figures, no EL, no ids.
    function _baseReport() internal view returns (IStakingPool.OracleReport memory r) {
        r.refSlot = _currentSlot();
        r.clBalanceGwei = pool.exposed_clBalanceGwei();
        r.clProcessedDepositsGwei = pool.exposed_processedDepositsGwei();
    }

    function _submit(IStakingPool.OracleReport memory r) internal {
        vm.prank(oracle);
        pool.submitReport(r);
    }

    /// @dev Advances time and returns a base report at the new slot.
    function _reportAfter(uint256 secondsLater) internal returns (IStakingPool.OracleReport memory) {
        vm.warp(block.timestamp + secondsLater);
        return _baseReport();
    }

    /// @dev `count` distinct keys with well-formed lengths (48-byte pubkeys, 96-byte signatures).
    function _keys(uint256 count, uint256 salt)
        internal
        pure
        returns (bytes[] memory pubkeys, bytes[] memory signatures)
    {
        pubkeys = new bytes[](count);
        signatures = new bytes[](count);
        for (uint256 i; i < count; ++i) {
            bytes32 a = keccak256(abi.encode(salt, i));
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

    function _one(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _deposit(address account, uint256 amount) internal returns (uint256 shares) {
        vm.prank(account);
        shares = pool.deposit{value: amount}();
    }
}
