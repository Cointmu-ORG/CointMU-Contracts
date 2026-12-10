// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @notice The beacon-chain deposit contract (spec 17).
interface IDepositContract {
    function deposit(
        bytes calldata pubkey,
        bytes calldata withdrawalCredentials,
        bytes calldata signature,
        bytes32 depositDataRoot
    ) external payable;
}

/// @title DepositData
/// @notice Builds the pool's 0x02 withdrawal credentials and the SSZ `deposit_data_root` on-chain,
///         so the operator can supply neither (spec 10.1).
library DepositData {
    uint256 private constant CREDENTIALS_PREFIX = uint256(0x02) << 248;

    /// @notice 0x02 ++ 11 zero bytes ++ `pool` (D5).
    function credentials(address pool) internal pure returns (bytes32) {
        return bytes32(CREDENTIALS_PREFIX | uint256(uint160(pool)));
    }

    /// @notice hash_tree_root of DepositData(pubkey, credentials, amount, signature), as the
    ///         deposit contract computes it. `pubkey` is 48 bytes, `signature` 96 bytes.
    function dataRoot(bytes memory pubkey, bytes32 withdrawalCredentials, bytes memory signature, uint64 amountGwei)
        internal
        pure
        returns (bytes32)
    {
        bytes32 pubkeyRoot = sha256(abi.encodePacked(pubkey, bytes16(0)));
        (bytes32 sig0, bytes32 sig1, bytes32 sig2) = _words(signature);
        bytes32 signatureRoot =
            sha256(abi.encodePacked(sha256(abi.encodePacked(sig0, sig1)), sha256(abi.encodePacked(sig2, bytes32(0)))));
        return sha256(
            abi.encodePacked(
                sha256(abi.encodePacked(pubkeyRoot, withdrawalCredentials)),
                sha256(abi.encodePacked(_toLittleEndian64(amountGwei), bytes24(0), signatureRoot))
            )
        );
    }

    /// @dev The three 32-byte words of a 96-byte signature.
    function _words(bytes memory signature) private pure returns (bytes32 w0, bytes32 w1, bytes32 w2) {
        assembly ("memory-safe") {
            w0 := mload(add(signature, 0x20))
            w1 := mload(add(signature, 0x40))
            w2 := mload(add(signature, 0x60))
        }
    }

    function _toLittleEndian64(uint64 value) private pure returns (bytes8) {
        uint64 reversed = 0;
        for (uint256 i; i < 8; ++i) {
            reversed = (reversed << 8) | (value & 0xff);
            value >>= 8;
        }
        return bytes8(reversed);
    }
}
