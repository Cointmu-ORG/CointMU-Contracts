// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @dev Records every onCommissionMinted call.
contract SplitterMock {
    uint256 public calls;
    address public lastPool;
    address public lastOperator;
    uint256 public lastShares;

    function onCommissionMinted(address operator, uint256 shares) external {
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
