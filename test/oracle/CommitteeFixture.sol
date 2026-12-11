// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {OracleCommittee} from "../../src/oracle/OracleCommittee.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {RegistryFixture} from "../utils/RegistryFixture.sol";

/// @dev A 3-of-5 committee as the oracle of one registry pool (a BeaconProxy over PoolHarness).
abstract contract CommitteeFixture is RegistryFixture {
    uint8 internal constant QUORUM = 3;
    uint256 internal constant MEMBER_COUNT = 5;

    OracleCommittee internal committee;
    PoolHarness internal pool;
    address[] internal members;

    function setUp() public virtual override {
        super.setUp();
        for (uint256 i; i < MEMBER_COUNT; ++i) {
            members.push(makeAddr(string.concat("member", vm.toString(i))));
        }
        committee = new OracleCommittee(owner, address(registry), members, QUORUM);
        pool = _createPool();
        vm.prank(alice);
        pool.deposit{value: 100 ether}();
        pool.exposed_moveBufferToCl(96 ether);
        vm.warp(block.timestamp + 1 days);
    }

    function _params() internal view virtual override returns (IStakingPoolRegistry.PoolParams memory p) {
        p = super._params();
        p.oracle = address(committee);
    }

    /// @dev A report at the current slot that changes nothing.
    function _report() internal view returns (IStakingPool.OracleReport memory r) {
        r.refSlot = _currentSlot();
        r.clBalanceGwei = pool.exposed_clBalanceGwei();
        r.clProcessedDepositsGwei = pool.exposed_processedDepositsGwei();
    }

    function _vote(uint256 member, IStakingPool.OracleReport memory r) internal {
        vm.prank(members[member]);
        committee.submitReport(address(pool), r);
    }

    function _votes(uint256 first, uint256 count, IStakingPool.OracleReport memory r) internal {
        for (uint256 i = first; i < first + count; ++i) {
            _vote(i, r);
        }
    }

    /// @dev A deep copy: assigning a memory struct only copies the reference.
    function _copy(IStakingPool.OracleReport memory r) internal pure returns (IStakingPool.OracleReport memory) {
        return abi.decode(abi.encode(r), (IStakingPool.OracleReport));
    }

    function _hash(IStakingPool.OracleReport memory r) internal pure returns (bytes32) {
        return keccak256(abi.encode(r));
    }
}
