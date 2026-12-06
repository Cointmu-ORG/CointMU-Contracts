// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.31;

/// @title ICommissionSplitter
/// @notice Commission recipient of every registry pool (decision D9). Pools mint commission as
///         shares to this contract. Shares are not transferable in v1 (D6), so the splitter
///         redeems them through each pool's withdrawal queue and splits the CMU it is paid
///         between the pool's operator and the team treasury, by `operatorShareBps()`
///         (default 5000 = 50 %). Payees pull their CMU with `release`.
/// @dev Design spec: docs/staking-pool-spec.md, section 9.1. One splitter serves all pools. The
///      owner is the governance TimelockController, so the ratio and the treasury change only
///      after the timelock delay. The operator payee is `pool.operator()` at split time. Amounts
///      are in wei.
interface ICommissionSplitter {
    // ---------------------------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------------------------

    /// @notice The splitter's commission shares in `pool` were queued for withdrawal.
    event CommissionRedeemRequested(address indexed pool, uint256 indexed requestId, uint256 shares);

    /// @notice A finalized commission withdrawal was claimed from `pool` and split.
    /// @param operator The pool's operator at split time; credited `operatorAssets`.
    event CommissionSplit(
        address indexed pool,
        uint256 indexed requestId,
        address indexed operator,
        uint256 operatorAssets,
        uint256 treasuryAssets
    );

    /// @notice CMU credited to `payee` was paid out.
    event Released(address indexed payee, uint256 assets);

    /// @notice The operator's part of each split changed. The treasury gets the rest.
    event OperatorShareChanged(uint16 oldBps, uint16 newBps);

    /// @notice The treasury address changed.
    event TreasuryChanged(address indexed oldTreasury, address indexed newTreasury);

    // ---------------------------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------------------------

    /// @notice The caller is not the owner.
    error Unauthorized(address caller);
    /// @notice A required address argument was zero.
    error ZeroAddress();
    /// @notice The address is not a pool of the registry.
    error UnknownPool(address pool);
    /// @notice A share above 10 000 bps.
    error InvalidShareBps(uint16 bps, uint16 max);
    /// @notice Nothing is credited to `payee`.
    error NothingToRelease(address payee);
    /// @notice Sending CMU to a payee failed.
    error TransferFailed(address recipient, uint256 amount);

    // ---------------------------------------------------------------------------------------
    // Anyone
    // ---------------------------------------------------------------------------------------

    /// @notice Queues all of the splitter's free shares in `pool` for withdrawal
    ///         (`pool.requestWithdraw`). Anyone can call.
    /// @dev Reverts with UnknownPool for addresses that are not registry pools, and with the
    ///      pool's ZeroAmount error when the splitter holds no free shares there.
    /// @return requestId The pool's withdrawal request id, owned by the splitter.
    /// @return shares Shares queued.
    function requestRedeem(address pool) external returns (uint256 requestId, uint256 shares);

    /// @notice Claims a finalized commission withdrawal from `pool` (`pool.claim`) and credits
    ///         the CMU: `assets × operatorShareBps() / 10 000` (rounded down) to
    ///         `pool.operator()`, the rest to `treasury()`. Anyone can call.
    /// @dev Reverts with the pool's errors if the request is not the splitter's or not finalized.
    function claimAndSplit(address pool, uint256 requestId)
        external
        returns (uint256 operatorAssets, uint256 treasuryAssets);

    /// @notice Pays `payee` everything credited to it. Anyone can call; CMU only goes to `payee`.
    /// @return assets CMU paid, in wei.
    function release(address payee) external returns (uint256 assets);

    // ---------------------------------------------------------------------------------------
    // Owner (TimelockController)
    // ---------------------------------------------------------------------------------------

    /// @notice Sets the operator's part of each future split, in basis points (0 to 10 000).
    ///         Owner only, so the change waits for the timelock delay.
    function setOperatorShareBps(uint16 bps) external;

    /// @notice Sets the treasury that receives the rest of each future split. Owner only.
    function setTreasury(address treasury) external;

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    /// @notice The operator's part of each split, in basis points. Starts at 5000.
    function operatorShareBps() external view returns (uint16);

    /// @notice Receiver of the treasury's part of each split.
    function treasury() external view returns (address);

    /// @notice CMU credited to `payee` and not yet released, in wei.
    function releasable(address payee) external view returns (uint256);

    /// @notice The registry whose pools the splitter accepts.
    function registry() external view returns (address);

    /// @notice Owner (the governance timelock).
    function owner() external view returns (address);
}
