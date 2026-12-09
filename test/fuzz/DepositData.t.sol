// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DepositData, IDepositContract} from "../../src/pool/DepositData.sol";
import {SystemContracts} from "../utils/SystemContracts.sol";

contract DepositDataFuzzTest is SystemContracts {
    uint256 internal constant DEVNET_RUNTIME_SIZE = 6358; // spec section 17

    function setUp() public {
        _installDepositContract();
    }

    function test_fixture_matchesDevnetRuntimeSize() public view {
        assertEq(DEPOSIT_CONTRACT.code.length, DEVNET_RUNTIME_SIZE);
    }

    function test_credentials_are0x02PlusAddress() public pure {
        address pool = address(0x1234567890AbcdEF1234567890aBcdef12345678);
        assertEq(
            DepositData.credentials(pool), bytes32(0x0200000000000000000000001234567890abcdef1234567890abcdef12345678)
        );
    }

    function testFuzz_dataRoot_acceptedByRealDepositContract(
        bytes32 keyHead,
        bytes16 keyTail,
        bytes32 sig0,
        bytes32 sig1,
        bytes32 sig2,
        address pool,
        uint64 amountGwei
    ) public {
        amountGwei = uint64(bound(amountGwei, 1e9, 2048e9));
        bytes memory pubkey = abi.encodePacked(keyHead, keyTail);
        bytes memory signature = abi.encodePacked(sig0, sig1, sig2);
        bytes32 credentials = DepositData.credentials(pool);
        bytes32 root = DepositData.dataRoot(pubkey, credentials, signature, amountGwei);

        uint256 value = uint256(amountGwei) * 1e9;
        vm.deal(address(this), value);
        IDepositContract(DEPOSIT_CONTRACT).deposit{value: value}(pubkey, abi.encodePacked(credentials), signature, root);
        assertEq(DEPOSIT_CONTRACT.balance, value);
    }

    function testFuzz_dataRoot_wrongRootRejected(bytes32 keyHead, uint64 amountGwei, bytes32 noise) public {
        amountGwei = uint64(bound(amountGwei, 1e9, 2048e9));
        bytes memory pubkey = abi.encodePacked(keyHead, bytes16(0));
        bytes memory signature = abi.encodePacked(keyHead, keyHead, keyHead);
        bytes32 credentials = DepositData.credentials(address(this));
        bytes32 root = DepositData.dataRoot(pubkey, credentials, signature, amountGwei);
        vm.assume(noise != bytes32(0));

        uint256 value = uint256(amountGwei) * 1e9;
        vm.deal(address(this), value);
        vm.expectRevert();
        IDepositContract(DEPOSIT_CONTRACT).deposit{value: value}(
            pubkey, abi.encodePacked(credentials), signature, root ^ noise
        );
    }
}
