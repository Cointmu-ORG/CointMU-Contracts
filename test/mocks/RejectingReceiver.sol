// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";

/// @dev A pool user whose receive() always reverts.
contract RejectingReceiver {
    IStakingPool internal immutable POOL;

    constructor(IStakingPool pool) {
        POOL = pool;
    }

    function deposit() external payable returns (uint256) {
        return POOL.deposit{value: msg.value}();
    }

    function requestWithdraw(uint256 shares) external returns (uint256) {
        return POOL.requestWithdraw(shares);
    }

    function claim(uint256 requestId) external returns (uint256) {
        return POOL.claim(requestId);
    }

    receive() external payable {
        revert("RejectingReceiver: no CMU");
    }
}
