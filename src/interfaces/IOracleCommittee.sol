// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {IStakingPool} from "./IStakingPool.sol";

/// @title IOracleCommittee
/// @notice N-of-M oracle committee (spec 5.4, D3): each member votes for a report; the vote that
///         reaches the quorum forwards it to the pool, which applies its own checks and bounds.
///         The committee is the pool's `oracle()`.
/// @dev Design spec: docs/staking-pool-spec.md. One vote per member per (pool, refSlot) and
///      member set. `reportHash` is `keccak256(abi.encode(report))`, the hash the pool uses for
///      held reports, so a held report can be matched with the votes that sent it.
interface IOracleCommittee {
    // ---------------------------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------------------------

    /// @notice A member voted; `votes` is the report's count after this vote.
    event ReportVoted(
        address indexed pool, uint64 indexed refSlot, address indexed member, bytes32 reportHash, uint256 votes
    );
    /// @notice The report reached the quorum and was sent to the pool in this transaction.
    event ReportForwarded(address indexed pool, uint64 indexed refSlot, bytes32 reportHash);
    /// @notice A new member set; votes cast under earlier sets no longer count.
    event MembersSet(address[] members, uint8 quorum, uint64 membersVersion);

    // ---------------------------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------------------------

    /// @notice The caller is not a current member (submitReport) or not the owner (setMembers).
    error Unauthorized(address caller);
    /// @notice The owner or the registry is the zero address.
    error ZeroAddress();
    /// @notice The pool is not a pool of `registry()`.
    error UnknownPool(address pool);
    /// @notice The member already voted for this pool and refSlot under the current member set.
    error AlreadyVoted(address member, address pool, uint64 refSlot);
    /// @notice The quorum must be a strict majority of the members and at most their count.
    error InvalidQuorum(uint8 quorum, uint256 memberCount);
    /// @notice A member is the zero address or appears twice.
    error InvalidMember(address member);
    /// @notice More members than `maxMembers()`.
    error TooManyMembers(uint256 count, uint256 max);

    // ---------------------------------------------------------------------------------------
    // Members
    // ---------------------------------------------------------------------------------------

    /// @notice Votes for `report` on `pool`. The vote that reaches `quorum()` calls
    ///         `IStakingPool(pool).submitReport(report)`; if the pool reverts, the vote reverts
    ///         too and is not spent, so another member can retry or vote for another report.
    ///         Votes beyond the quorum are counted and forward nothing.
    function submitReport(address pool, IStakingPool.OracleReport calldata report) external;

    // ---------------------------------------------------------------------------------------
    // Owner (the governance timelock, D4)
    // ---------------------------------------------------------------------------------------

    /// @notice Replaces the member set. `newQuorum` must be > members / 2 and <= members; at most
    ///         `maxMembers()` members, none zero or repeated. Bumps `membersVersion()`, which
    ///         voids every open vote.
    /// @dev Pools do not notice: losses reported by earlier members still count (spec 5.4). To
    ///      replace dishonest members, batch this with `setRole("ORACLE", committee)` on each pool.
    function setMembers(address[] calldata newMembers, uint8 newQuorum) external;

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    function members() external view returns (address[] memory);

    function quorum() external view returns (uint8);

    /// @notice Starts at 1 and grows with every `setMembers`.
    function membersVersion() external view returns (uint64);

    /// @notice Votes for `reportHash` on `pool` under the current member set.
    function votes(address pool, bytes32 reportHash) external view returns (uint256);

    /// @notice True if `member` voted for `pool` at `refSlot` under the current member set.
    function hasVoted(address pool, uint64 refSlot, address member) external view returns (bool);

    /// @notice The StakingPoolRegistry whose pools this committee reports for.
    function registry() external view returns (address);

    function owner() external view returns (address);

    /// @notice Largest member set: 16 (plan A9).
    function maxMembers() external pure returns (uint256);
}
