// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";

/// @dev A pool user that re-enters the pool from receive() and records how each attempt failed.
contract ReentrantClaimer {
    IStakingPool internal immutable POOL;
    uint256 public requestId;
    bytes public claimRevertData;
    bytes public depositRevertData;
    uint256 public received;

    constructor(IStakingPool pool) {
        POOL = pool;
    }

    function deposit() external payable returns (uint256) {
        return POOL.deposit{value: msg.value}();
    }

    function requestWithdraw(uint256 shares) external returns (uint256) {
        requestId = POOL.requestWithdraw(shares);
        return requestId;
    }

    function claim() external returns (uint256) {
        return POOL.claim(requestId);
    }

    receive() external payable {
        received += msg.value;
        try POOL.claim(requestId) {}
        catch (bytes memory reason) {
            claimRevertData = reason;
        }
        try POOL.deposit{value: msg.value}() {}
        catch (bytes memory reason) {
            depositRevertData = reason;
        }
    }
}
