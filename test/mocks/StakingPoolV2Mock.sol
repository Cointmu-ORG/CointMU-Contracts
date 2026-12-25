// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {StakingPool} from "../../src/pool/StakingPool.sol";

/// @dev A next implementation for the upgrade test: same layout, one new function.
contract StakingPoolV2Mock is StakingPool {
    constructor(uint64 genesisTime, uint64 secondsPerSlot, address depositContract_)
        StakingPool(genesisTime, secondsPerSlot, depositContract_)
    {}

    function version() external pure returns (uint256) {
        return 2;
    }
}
