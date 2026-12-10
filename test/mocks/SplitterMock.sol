// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";

/// @dev Records every onCommissionMinted call, and the pool's high-water mark at that moment.
contract SplitterMock {
    uint256 public calls;
    address public lastPool;
    address public lastOperator;
    uint256 public lastShares;
    uint256 public lastSeenHighWaterMark;

    function onCommissionMinted(address operator, uint256 shares) external {
        lastSeenHighWaterMark = IStakingPool(msg.sender).highWaterMark();
        ++calls;
        lastPool = msg.sender;
        lastOperator = operator;
        lastShares = shares;
    }
}

/// @dev A commission recipient whose hook always reverts.
contract RevertingSplitter {
    error HookFailed();

    function onCommissionMinted(address, uint256) external pure {
        revert HookFailed();
    }
}
