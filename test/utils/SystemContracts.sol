// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";

/// @dev Installs the real deposit contract (test/fixtures/README.md) at its canonical address.
abstract contract SystemContracts is Test {
    address internal constant DEPOSIT_CONTRACT = 0x00000000219ab540356cBB839Cbe05303d7705Fa;
    /// @dev branch[32], deposit_count and zero_hashes[32]: everything the constructor writes.
    uint256 internal constant DEPOSIT_CONTRACT_STORAGE_SLOTS = 65;

    /// @dev Deploys it the way chain 1912 did: a creation at an ordinary address.
    function _createDepositContract() internal returns (address deployed) {
        bytes memory creation = vm.parseBytes(vm.trim(vm.readFile("test/fixtures/deposit_contract.creation.hex")));
        assembly ("memory-safe") {
            deployed := create(0, add(creation, 0x20), mload(creation))
        }
        require(deployed != address(0), "deposit contract deployment failed");
    }

    function _installDepositContract() internal {
        address deployed = _createDepositContract();
        vm.etch(DEPOSIT_CONTRACT, deployed.code);
        for (uint256 slot; slot < DEPOSIT_CONTRACT_STORAGE_SLOTS; ++slot) {
            vm.store(DEPOSIT_CONTRACT, bytes32(slot), vm.load(deployed, bytes32(slot)));
        }
    }
}
