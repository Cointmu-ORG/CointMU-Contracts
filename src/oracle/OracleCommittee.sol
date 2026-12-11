// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IOracleCommittee} from "../interfaces/IOracleCommittee.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../interfaces/IStakingPoolRegistry.sol";

/// @title OracleCommittee
/// @notice N-of-M oracle for the pools of one registry (spec 5.4, D3: 3-of-5 in v1). Members
///         vote per (pool, refSlot); the vote that reaches the quorum forwards the report to the
///         pool, which applies its own checks and bounds.
/// @dev UNAUDITED. Owner and registry are immutable (plan A8). Votes are keyed by
///      `membersVersion`, so a new member set voids every open vote without clearing storage.
///      A pool revert reverts the forwarding vote, so a malformed report is never "held" here
///      either (spec 5.3).
contract OracleCommittee is IOracleCommittee {
    uint256 internal constant MAX_MEMBERS = 16;

    address public immutable owner;
    address public immutable registry;

    address[] internal _members;
    uint8 public quorum;
    uint64 public membersVersion;
    /// @dev A member of the current set maps to `membersVersion`; any other address does not.
    mapping(address account => uint64 version) internal _memberVersion;
    mapping(bytes32 tallyKey => uint256 count) internal _votes;
    mapping(bytes32 ballotKey => mapping(address member => bool)) internal _hasVoted;

    /// @param owner_ The governance timelock (D4).
    /// @param registry_ The StakingPoolRegistry whose pools this committee reports for.
    /// @param members_ The first member set.
    /// @param quorum_ Votes needed to forward a report: > members / 2.
    constructor(address owner_, address registry_, address[] memory members_, uint8 quorum_) {
        if (owner_ == address(0) || registry_ == address(0)) revert ZeroAddress();
        owner = owner_;
        registry = registry_;
        _setMembers(members_, quorum_);
    }

    /// @inheritdoc IOracleCommittee
    function submitReport(address pool, IStakingPool.OracleReport calldata report) external {
        uint64 version = membersVersion;
        if (_memberVersion[msg.sender] != version) revert Unauthorized(msg.sender);
        if (!IStakingPoolRegistry(registry).isPool(pool)) revert UnknownPool(pool);
        mapping(address => bool) storage ballot = _hasVoted[_ballotKey(pool, report.refSlot, version)];
        if (ballot[msg.sender]) revert AlreadyVoted(msg.sender, pool, report.refSlot);
        ballot[msg.sender] = true;

        bytes32 reportHash = keccak256(abi.encode(report));
        uint256 count = ++_votes[_tallyKey(pool, reportHash, version)];
        emit ReportVoted(pool, report.refSlot, msg.sender, reportHash, count);
        if (count == quorum) {
            emit ReportForwarded(pool, report.refSlot, reportHash);
            // A registry pool; a revert there reverts this vote, which is then not spent.
            IStakingPool(pool).submitReport(report);
        }
    }

    /// @inheritdoc IOracleCommittee
    function setMembers(address[] calldata newMembers, uint8 newQuorum) external {
        if (msg.sender != owner) revert Unauthorized(msg.sender);
        _setMembers(newMembers, newQuorum);
    }

    /// @inheritdoc IOracleCommittee
    function members() external view returns (address[] memory) {
        return _members;
    }

    /// @inheritdoc IOracleCommittee
    function votes(address pool, bytes32 reportHash) external view returns (uint256) {
        return _votes[_tallyKey(pool, reportHash, membersVersion)];
    }

    /// @inheritdoc IOracleCommittee
    function hasVoted(address pool, uint64 refSlot, address member) external view returns (bool) {
        return _hasVoted[_ballotKey(pool, refSlot, membersVersion)][member];
    }

    /// @inheritdoc IOracleCommittee
    function maxMembers() external pure returns (uint256) {
        return MAX_MEMBERS;
    }

    function _setMembers(address[] memory members_, uint8 quorum_) internal {
        uint256 count = members_.length;
        if (count > MAX_MEMBERS) revert TooManyMembers(count, MAX_MEMBERS);
        if (quorum_ <= count / 2 || quorum_ > count) revert InvalidQuorum(quorum_, count);
        uint64 version = membersVersion + 1;
        for (uint256 i; i < count; ++i) {
            address member = members_[i];
            if (member == address(0) || _memberVersion[member] == version) revert InvalidMember(member);
            _memberVersion[member] = version;
        }
        _members = members_;
        quorum = quorum_;
        membersVersion = version;
        emit MembersSet(members_, quorum_, version);
    }

    function _ballotKey(address pool, uint64 refSlot, uint64 version) internal pure returns (bytes32) {
        return keccak256(abi.encode(pool, refSlot, version));
    }

    function _tallyKey(address pool, bytes32 reportHash, uint64 version) internal pure returns (bytes32) {
        return keccak256(abi.encode(pool, reportHash, version));
    }
}
