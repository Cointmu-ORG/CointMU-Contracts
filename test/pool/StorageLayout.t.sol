// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {PoolFixture} from "../utils/PoolFixture.sol";

contract StorageLayoutTest is PoolFixture {
    function test_storageSlot_matchesErc7201Formula() public view {
        bytes32 expected =
            keccak256(abi.encode(uint256(keccak256("cointmu.storage.StakingPool")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(pool.exposed_storageSlot(), expected);
    }
}
