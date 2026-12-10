// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @dev EIP-7002 stand-in, etched at the canonical address. Empty calldata returns the fee; other
///      calldata is a request: it must pay at least the fee and is recorded. Like the real
///      contract it keeps any overpayment.
contract WithdrawalRequestsMock {
    uint256 public fee = 1;
    bool public isFailing;
    uint256 public requestCount;
    bytes public lastInput;
    uint256 public lastValue;

    function setFee(uint256 newFee) external {
        fee = newFee;
    }

    function setFailing(bool isFailing_) external {
        isFailing = isFailing_;
    }

    /// @dev No receive(): like the real contract, empty calldata must reach the fee read here
    ///      (solc warning 3628 is expected for this mock).
    fallback(bytes calldata input) external payable returns (bytes memory) {
        if (input.length == 0) return abi.encode(fee);
        require(!isFailing && input.length == 56 && msg.value >= fee, "request rejected");
        ++requestCount;
        lastInput = input;
        lastValue = msg.value;
        return "";
    }
}
