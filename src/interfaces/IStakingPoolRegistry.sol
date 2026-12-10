// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

/// @title IStakingPoolRegistry
/// @notice Factory and directory of CointMU staking pools. The app lists pools from here and
///         reads live figures (commission, stake, pause state) from each pool.
/// @dev Design spec: docs/staking-pool-spec.md. Every pool is a BeaconProxy that points to one
///      UpgradeableBeacon, so one timelocked upgrade covers all pools (decision D4).
interface IStakingPoolRegistry {
    // ---------------------------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------------------------

    /// @notice Listing status, set by the registry owner. Separate from a pool's own pause flags.
    enum PoolStatus {
        /// Unused zero value; returned for addresses that are not registry pools.
        None,
        /// Listed and open for deposits.
        Active,
        /// Listed, but the app hides the deposit button (the operator is winding down).
        Closed,
        /// Hidden from the default pool list. Users can still withdraw.
        Delisted
    }

    /// @notice Arguments for `createPool`.
    struct PoolParams {
        /// Display name, 1 to `maxNameLength()` bytes of UTF-8. Fixed for the pool's life in v1.
        string name;
        address operator;
        address oracle;
        address guardian;
        /// The commission splitter (ICommissionSplitter, D9). Must equal `commissionSplitter()`,
        /// else `createPool` reverts with InvalidCommissionRecipient.
        address commissionRecipient;
        /// Starting commission; must be <= the pool's immutable cap (2000 bps, D2). Default
        /// 1000 bps (10 %).
        uint16 commissionBps;
        /// Minimum deposit, in wei. 1 CMU (D1).
        uint256 minDeposit;
    }

    /// @notice One row of the pool list. Live fields are read from the pool at call time.
    struct PoolInfo {
        address pool;
        string name;
        address operator;
        uint16 commissionBps;
        uint256 totalAssets;
        uint256 totalShares;
        PoolStatus status;
        /// True if the pool's deposits are paused.
        bool isDepositsPaused;
        uint32 stakedValidators;
        uint64 createdAt;
    }

    // ---------------------------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------------------------

    /// @notice A pool was created, seeded with `seedAssets` (minted as dead shares) and listed
    ///         as Active.
    event PoolCreated(
        address indexed pool, address indexed operator, string name, uint16 commissionBps, uint256 seedAssets
    );

    /// @notice The registry owner changed a pool's listing status.
    event PoolStatusChanged(address indexed pool, PoolStatus oldStatus, PoolStatus newStatus);

    // ---------------------------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------------------------

    /// @notice The caller is not the registry owner.
    error Unauthorized(address caller);
    /// @notice A required address argument was zero.
    error ZeroAddress();
    /// @notice The address is not a pool created by this registry.
    error UnknownPool(address pool);
    /// @notice The name is empty or longer than `maxNameLength()` bytes.
    error InvalidName(uint256 length, uint256 maxLength);
    /// @notice The starting commission is above the pool's cap.
    error CommissionAboveCap(uint16 bps, uint16 cap);
    /// @notice The status change is not allowed (for example, to None).
    error InvalidStatus(PoolStatus status);
    /// @notice msg.value of `createPool` is not exactly `seedAssets()`. The constructor raises
    ///         `InvalidSeed(0, 0)` for a zero seed.
    error InvalidSeed(uint256 sent, uint256 required);
    /// @notice A pagination limit above `maxPageSize()`.
    error PageLimitTooLarge(uint256 limit, uint256 max);
    /// @notice `createPool` was given a commission recipient other than `commissionSplitter()`.
    error InvalidCommissionRecipient(address recipient, address expected);

    // ---------------------------------------------------------------------------------------
    // Owner
    // ---------------------------------------------------------------------------------------

    /// @notice Deploys a new pool (BeaconProxy), initialises it and seeds it with msg.value =
    ///         `seedAssets()`, all in one transaction, then lists it as Active. Owner only.
    /// @dev The seed is minted as dead shares to an unspendable address, so no one can ever be
    ///      the first depositor of an empty pool. Permissioned in v1 (decision D7).
    /// @return pool Address of the new pool; also the address in its withdrawal credentials.
    function createPool(PoolParams calldata params) external payable returns (address pool);

    /// @notice Changes a pool's listing status. Owner only.
    function setPoolStatus(address pool, PoolStatus status) external;

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    /// @notice Number of pools ever created (Delisted included).
    function poolCount() external view returns (uint256);

    /// @notice Pool address by creation index.
    function poolAt(uint256 index) external view returns (address);

    /// @notice Pool list rows by creation index, paginated. Includes every status; the app
    ///         filters out Delisted pools by default.
    function getPools(uint256 offset, uint256 limit) external view returns (PoolInfo[] memory pools, uint256 total);

    /// @notice One pool list row. Reverts with UnknownPool for foreign addresses.
    function getPool(address pool) external view returns (PoolInfo memory);

    /// @notice True if `pool` was created by this registry.
    function isPool(address pool) external view returns (bool);

    /// @notice Pools run by `operator`.
    function poolsOf(address operator) external view returns (address[] memory);

    /// @notice The UpgradeableBeacon every pool proxy points to.
    function beacon() external view returns (address);

    /// @notice The ICommissionSplitter every pool is created with as `commissionRecipient`
    ///         (D9). Deployed by the registry's constructor, so the two are bound for life.
    function commissionSplitter() external view returns (address);

    /// @notice Registry owner (the governance timelock).
    function owner() external view returns (address);

    /// @notice CMU each new pool is seeded with, in wei.
    function seedAssets() external view returns (uint256);

    /// @notice Largest `limit` accepted by `getPools`.
    function maxPageSize() external view returns (uint256);

    /// @notice Longest pool name, in bytes.
    function maxNameLength() external view returns (uint256);
}
