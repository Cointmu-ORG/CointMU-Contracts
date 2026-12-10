// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../interfaces/IStakingPoolRegistry.sol";
import {StakingPool} from "../pool/StakingPool.sol";
import {PoolDefaults} from "../pool/StakingPoolStorage.sol";
import {CommissionSplitter} from "../splitter/CommissionSplitter.sol";

/// @title StakingPoolRegistry
/// @notice Factory and directory of CointMU staking pools (spec section 11). Every pool is a
///         BeaconProxy over one UpgradeableBeacon (D4), created and seeded by the owner (D7).
/// @dev UNAUDITED. The pool checks the roles, the commission cap and the defaults in
///      `initialize`; its errors (ZeroAddress, CommissionAboveCap) have the same selectors as
///      this registry's, so they reach the caller unchanged. The registry checks the rest.
///      The registry deploys its CommissionSplitter in the constructor and refuses any other
///      commission recipient, so every pool it creates pays the splitter (D9).
contract StakingPoolRegistry is IStakingPoolRegistry {
    uint256 internal constant MAX_NAME_LENGTH = 64;
    uint256 internal constant MAX_PAGE_SIZE = 100;

    struct Listing {
        PoolStatus status;
        uint64 createdAt;
    }

    address public immutable owner;
    address public immutable beacon;
    uint256 public immutable seedAssets;
    address public immutable commissionSplitter;

    /// @dev Owner parameters every new pool starts with (D13); the pool validates them.
    PoolDefaults internal _defaults;
    address[] internal _pools;
    mapping(address pool => Listing) internal _listings;

    /// @param owner_ The governance timelock (D4); also the owner of every pool (plan A8).
    /// @param beacon_ The UpgradeableBeacon of the StakingPool implementation.
    /// @param seedAssets_ CMU each pool is seeded with, minted as dead shares (D13: 1 CMU).
    /// @param defaults Owner parameters for new pools.
    /// @param treasury The splitter's first treasury (the team treasury Safe).
    constructor(address owner_, address beacon_, uint256 seedAssets_, PoolDefaults memory defaults, address treasury) {
        if (owner_ == address(0) || beacon_ == address(0) || treasury == address(0)) revert ZeroAddress();
        if (seedAssets_ == 0) revert InvalidSeed(0, 0);
        owner = owner_;
        beacon = beacon_;
        seedAssets = seedAssets_;
        _defaults = defaults;
        // The registry deploys its own splitter: both addresses are immutable and bound to each
        // other from the first block, with no setter and no address prediction.
        commissionSplitter = address(new CommissionSplitter(owner_, address(this), treasury));
    }

    // ---------------------------------------------------------------------------------------
    // Owner
    // ---------------------------------------------------------------------------------------

    /// @inheritdoc IStakingPoolRegistry
    function createPool(PoolParams calldata params) external payable returns (address pool) {
        _onlyOwner();
        if (msg.value != seedAssets) revert InvalidSeed(msg.value, seedAssets);
        uint256 nameLength = bytes(params.name).length;
        if (nameLength == 0 || nameLength > MAX_NAME_LENGTH) revert InvalidName(nameLength, MAX_NAME_LENGTH);
        if (params.commissionRecipient != commissionSplitter) {
            revert InvalidCommissionRecipient(params.commissionRecipient, commissionSplitter);
        }

        pool = address(
            new BeaconProxy{value: msg.value}(
                beacon, abi.encodeCall(StakingPool.initialize, (params, _defaults, owner))
            )
        );
        _pools.push(pool);
        _listings[pool] = Listing({status: PoolStatus.Active, createdAt: uint64(block.timestamp)});
        emit PoolCreated(pool, params.operator, params.name, params.commissionBps, msg.value);
    }

    /// @inheritdoc IStakingPoolRegistry
    function setPoolStatus(address pool, PoolStatus status) external {
        _onlyOwner();
        Listing storage listing = _listed(pool);
        if (status == PoolStatus.None) revert InvalidStatus(status);
        emit PoolStatusChanged(pool, listing.status, status);
        listing.status = status;
    }

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    /// @inheritdoc IStakingPoolRegistry
    function poolCount() external view returns (uint256) {
        return _pools.length;
    }

    /// @inheritdoc IStakingPoolRegistry
    function poolAt(uint256 index) external view returns (address) {
        return _pools[index];
    }

    /// @inheritdoc IStakingPoolRegistry
    function getPools(uint256 offset, uint256 limit) external view returns (PoolInfo[] memory pools, uint256 total) {
        if (limit > MAX_PAGE_SIZE) revert PageLimitTooLarge(limit, MAX_PAGE_SIZE);
        total = _pools.length;
        uint256 rows = offset < total ? total - offset : 0;
        pools = new PoolInfo[](rows < limit ? rows : limit);
        for (uint256 i; i < pools.length; ++i) {
            pools[i] = _info(_pools[offset + i]);
        }
    }

    /// @inheritdoc IStakingPoolRegistry
    function getPool(address pool) external view returns (PoolInfo memory) {
        _listed(pool);
        return _info(pool);
    }

    /// @inheritdoc IStakingPoolRegistry
    function isPool(address pool) external view returns (bool) {
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        return _listings[pool].status != PoolStatus.None;
    }

    /// @inheritdoc IStakingPoolRegistry
    /// @dev Reads each pool's live operator, so the gas grows with the pool count (pools are
    ///      created by the owner only, D7). Meant for off-chain calls.
    function poolsOf(address operator) external view returns (address[] memory pools) {
        uint256 count = _pools.length;
        pools = new address[](count);
        uint256 found;
        for (uint256 i; i < count; ++i) {
            // slither-disable-next-line calls-loop (triaged in docs/static-analysis.md)
            if (IStakingPool(_pools[i]).operator() == operator) pools[found++] = _pools[i];
        }
        // Shrink the array to the matches; `found` never exceeds the allocated length.
        assembly ("memory-safe") {
            mstore(pools, found)
        }
    }

    /// @inheritdoc IStakingPoolRegistry
    function maxPageSize() external pure returns (uint256) {
        return MAX_PAGE_SIZE;
    }

    /// @inheritdoc IStakingPoolRegistry
    function maxNameLength() external pure returns (uint256) {
        return MAX_NAME_LENGTH;
    }

    // ---------------------------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------------------------

    function _onlyOwner() internal view {
        if (msg.sender != owner) revert Unauthorized(msg.sender);
    }

    function _listed(address pool) internal view returns (Listing storage listing) {
        listing = _listings[pool];
        if (listing.status == PoolStatus.None) revert UnknownPool(pool);
    }

    function _info(address pool) internal view returns (PoolInfo memory info) {
        // slither-disable-next-line calls-loop (triaged in docs/static-analysis.md)
        IStakingPool.PoolSummary memory s = IStakingPool(pool).poolSummary();
        Listing storage listing = _listings[pool];
        info = PoolInfo({
            pool: pool,
            name: s.name,
            operator: s.operator,
            commissionBps: s.commissionBps,
            totalAssets: s.totalAssets,
            totalShares: s.totalShares,
            status: listing.status,
            isDepositsPaused: s.depositsPaused,
            stakedValidators: s.stakedValidators,
            createdAt: listing.createdAt
        });
    }
}
