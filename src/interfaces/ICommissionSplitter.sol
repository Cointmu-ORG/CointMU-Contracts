// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

/// @title ICommissionSplitter
/// @notice Commission recipient of every registry pool (decision D9). Pools mint commission as
///         shares to this contract and, in the same report, call `onCommissionMinted`. The
///         splitter then attributes those shares at once: `operatorShareBps()` (default
///         5000 = 50 %) to the pool's operator of that moment, the rest to the treasury of that
///         moment. Later changes of the operator, the ratio or the treasury never touch shares
///         already attributed. Shares are not transferable in v1 (D6), so each payee's shares
///         are redeemed through the pool's withdrawal queue, and the payee pulls the CMU with
///         `release`.
/// @dev Design spec: docs/staking-pool-spec.md, section 9.1. One splitter serves all pools. The
///      owner is the governance TimelockController, so the ratio and the treasury change only
///      after the timelock delay. Shares are pool shares; assets are in wei.
interface ICommissionSplitter {
    // ---------------------------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------------------------

    /// @notice Commission shares minted by `pool` in one report were attributed, with the
    ///         operator, ratio and treasury in effect at that report.
    /// @param operatorShares `shares × operatorShareBps / 10 000`, rounded down.
    /// @param treasuryShares The rest.
    event CommissionAttributed(
        address indexed pool,
        address indexed operator,
        address indexed treasury,
        uint16 operatorShareBps,
        uint256 operatorShares,
        uint256 treasuryShares
    );

    /// @notice `shares` attributed to `payee` in `pool` were queued for withdrawal.
    event CommissionRedeemRequested(
        address indexed pool, address indexed payee, uint256 indexed requestId, uint256 shares
    );

    /// @notice A finalized commission withdrawal was claimed from `pool` and its CMU credited
    ///         to `payee`, the payee the request was opened for.
    event CommissionRedeemed(address indexed pool, uint256 indexed requestId, address indexed payee, uint256 assets);

    /// @notice CMU credited to `payee` was paid out.
    event Released(address indexed payee, uint256 assets);

    /// @notice The operator's part of commission minted from now on changed. The treasury gets
    ///         the rest.
    event OperatorShareChanged(uint16 oldBps, uint16 newBps);

    /// @notice The treasury for commission minted from now on changed.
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
    // Pools
    // ---------------------------------------------------------------------------------------

    /// @notice Attributes `shares` just minted to this splitter by the calling pool:
    ///         `shares × operatorShareBps() / 10 000` (rounded down) to `operator`, the rest to
    ///         `treasury()`. Emits CommissionAttributed.
    /// @dev Called by a registry pool inside `submitReport` / `confirmHeldReport`, right after
    ///      it mints commission, with its current `operator()`; reverts with UnknownPool for any
    ///      other caller. Writes storage only and makes no call except `registry.isPool`, so it
    ///      cannot revert for a registry pool: a revert here would block the pool's reports.
    function onCommissionMinted(address operator, uint256 shares) external;

    // ---------------------------------------------------------------------------------------
    // Redemption: the payee starts it, anyone may finish it
    // ---------------------------------------------------------------------------------------

    /// @notice Queues all shares attributed to `payee` in `pool` for withdrawal
    ///         (`pool.requestWithdraw`) and records the request as `payee`'s. Only `payee` can
    ///         call: queued shares stop earning, so when to redeem is the payee's choice.
    /// @dev Reverts with UnknownPool for addresses that are not registry pools, and with the
    ///      pool's ZeroAmount error when no shares are attributed to `payee` there.
    /// @return requestId The pool's withdrawal request id, owned by the splitter.
    /// @return shares Shares queued.
    function requestRedeem(address pool, address payee) external returns (uint256 requestId, uint256 shares);

    /// @notice Claims a finalized commission withdrawal from `pool` (`pool.claim`) and credits
    ///         all of its CMU to the payee the request was opened for. Anyone can call.
    /// @dev Reverts with the pool's errors if the request is not the splitter's, not finalized
    ///      or already claimed.
    /// @return payee The payee credited.
    /// @return assets CMU credited, in wei.
    function claimRedeem(address pool, uint256 requestId) external returns (address payee, uint256 assets);

    /// @notice Pays `payee` everything credited to it. Anyone can call; CMU only goes to `payee`.
    /// @return assets CMU paid, in wei.
    function release(address payee) external returns (uint256 assets);

    // ---------------------------------------------------------------------------------------
    // Owner (TimelockController)
    // ---------------------------------------------------------------------------------------

    /// @notice Sets the operator's part of commission minted after this call, in basis points
    ///         (0 to 10 000). Shares attributed before are not changed. Owner only, so the
    ///         change waits for the timelock delay.
    function setOperatorShareBps(uint16 bps) external;

    /// @notice Sets the treasury for commission minted after this call. Shares attributed to
    ///         the old treasury stay its own. Owner only.
    function setTreasury(address newTreasury) external;

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    /// @notice The operator's part of newly minted commission, in basis points. Starts at 5000.
    function operatorShareBps() external view returns (uint16);

    /// @notice Receiver of the treasury's part of newly minted commission.
    function treasury() external view returns (address);

    /// @notice Shares of `pool` attributed to `payee` and not yet queued for redemption.
    function commissionShares(address pool, address payee) external view returns (uint256);

    /// @notice CMU credited to `payee` and not yet released, in wei.
    function releasable(address payee) external view returns (uint256);

    /// @notice The registry whose pools the splitter accepts.
    function registry() external view returns (address);

    /// @notice Owner (the governance timelock).
    function owner() external view returns (address);
}
