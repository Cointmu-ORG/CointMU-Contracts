// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../interfaces/IStakingPoolRegistry.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {SharePrice} from "./SharePrice.sol";
import {CostBasis, PoolDefaults, StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title PoolShares
/// @notice Share math, totalAssets and deposits (spec 4, 5.2). Every conversion rounds down, in
///         favour of the pool (spec 4.2). There is no receive(): CMU sent without `deposit()`
///         reverts, while beacon withdrawals and fee-recipient payouts still arrive (they run no
///         code) and are recognised only through an oracle report.
abstract contract PoolShares is StakingPoolStorage, ReentrancyGuardTransient {
    using SafeCast for uint256;

    /// @inheritdoc IStakingPool
    function deposit() external payable nonReentrant returns (uint256 shares) {
        if (!SharePrice.coversTickets(_layout(), SharePrice.load(_layout()))) revert TicketsNotCovered();
        return _deposit();
    }

    /// @inheritdoc IStakingPool
    function totalAssets() external view returns (uint256) {
        return _totalAssets();
    }

    /// @inheritdoc IStakingPool
    function totalShares() external view returns (uint256) {
        return _layout().totalShares;
    }

    /// @inheritdoc IStakingPool
    function sharesOf(address account) external view returns (uint256) {
        return _layout().shares[account];
    }

    /// @inheritdoc IStakingPool
    function convertToAssets(uint256 shares) external view returns (uint256) {
        return _toAssets(shares);
    }

    /// @inheritdoc IStakingPool
    function convertToShares(uint256 assets) external view returns (uint256) {
        return _toShares(assets);
    }

    /// @inheritdoc IStakingPool
    function minDeposit() external view returns (uint256) {
        return _layout().minDeposit;
    }

    /// @inheritdoc IStakingPool
    function deadShares() external view returns (uint256) {
        return _layout().deadShares;
    }

    /// @inheritdoc IStakingPool
    function virtualShares() external pure returns (uint256) {
        return PoolConstants.VIRTUAL_SHARES;
    }

    /// @dev Stores the creation arguments and mints the seed (msg.value) as dead shares.
    ///      Argument checks live in the public initializer.
    function _initializePool(
        IStakingPoolRegistry.PoolParams calldata params,
        PoolDefaults calldata defaults,
        address owner_,
        address registry_
    ) internal {
        Layout storage l = _layout();
        l.registry = registry_;
        l.owner = owner_;
        l.operator = params.operator;
        l.oracle = params.oracle;
        l.guardian = params.guardian;
        l.commissionRecipient = params.commissionRecipient;
        l.name = params.name;
        l.commissionBps = params.commissionBps;
        l.minDeposit = params.minDeposit;
        l.params = defaults;
        l.nextRequestId = 1;
        l.lastReportTimestamp = uint64(block.timestamp);
        l.lastRefSlot = _currentSlot();

        uint256 shares = _toShares(msg.value);
        if (shares == 0) revert ZeroShares();
        _mint(PoolConstants.DEAD_SHARES_HOLDER, shares);
        l.deadShares = shares;
        l.accountedBalance = msg.value;
        l.highWaterMark = _sharePriceCeil();
        l.priceLimitBase = SharePrice.priceCeil(SharePrice.load(l));
        l.priceLimit = l.priceLimitBase;
        emit Deposited(PoolConstants.DEAD_SHARES_HOLDER, msg.value, shares);
    }

    /// @dev Beacon slot of the current block, from the immutable genesis time and slot length.
    function _currentSlot() internal view returns (uint64) {
        return _slotAt(block.timestamp);
    }

    function _slotAt(uint256 time) internal view returns (uint64) {
        return uint64((time - GENESIS_TIME) / SECONDS_PER_SLOT);
    }

    /// @dev Paused by the owner, or by the guardian for GUARDIAN_PAUSE_DURATION at most.
    function _areDepositsPaused() internal view returns (bool) {
        Layout storage l = _layout();
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        return l.depositsPaused || block.timestamp < l.guardianDepositsPauseEnd;
    }

    function _areReportsPaused() internal view returns (bool) {
        Layout storage l = _layout();
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        return l.reportsPaused || block.timestamp < l.guardianReportsPauseEnd;
    }

    /// @dev Mints shares to the caller for msg.value (spec 4).
    function _deposit() internal returns (uint256 shares) {
        Layout storage l = _layout();
        if (_areDepositsPaused()) revert DepositsPaused();
        if (l.heldReportHash != bytes32(0)) revert ReportIsHeld(l.heldRefSlot);
        // A rejected loss may still be real: no deposits at the old price until a value report applies.
        if (l.lossSeriesRefSlot != 0) revert LossUnresolved(l.lossSeriesRefSlot);
        if (msg.value < l.minDeposit) revert DepositTooSmall(msg.value, l.minDeposit);
        shares = _toShares(msg.value);
        if (shares == 0) revert ZeroShares();

        CostBasis storage basis = l.costBasis[msg.sender];
        // A deposit inside the window must not raise the limit to rewards earned since it began.
        uint256 value = _toAssets(l.shares[msg.sender]);
        if (_isInExitWindow(basis)) value = Math.min(value, basis.windowAssets);
        basis.windowAssets = value + msg.value;
        _mint(msg.sender, shares);
        l.accountedBalance += msg.value;
        basis.assets += msg.value.toUint192();
        basis.lastDepositAt = uint64(block.timestamp);
        emit Deposited(msg.sender, msg.value, shares);
    }

    function _isInExitWindow(CostBasis storage basis) internal view returns (bool) {
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        return block.timestamp < basis.lastDepositAt + PoolConstants.EARLY_EXIT_WINDOW;
    }

    function _mint(address to, uint256 shares) internal {
        Layout storage l = _layout();
        l.shares[to] += shares;
        l.totalShares += shares;
    }

    /// @dev Unstaked CMU not reserved for finalized tickets.
    function _bufferedAssets() internal view returns (uint256) {
        Layout storage l = _layout();
        return l.accountedBalance - l.reservedAssets;
    }

    function _totalAssets() internal view returns (uint256) {
        return SharePrice.totalAssets(_layout());
    }

    /// @dev assets / price, rounded down (SharePrice).
    function _toShares(uint256 assets) internal view returns (uint256) {
        return SharePrice.toShares(SharePrice.load(_layout()), assets);
    }

    /// @dev shares × price, rounded down (SharePrice).
    function _toAssets(uint256 shares) internal view returns (uint256) {
        return SharePrice.toAssets(SharePrice.load(_layout()), shares);
    }

    /// @dev Wei per 1e18 shares, with the same offsets as the share math, rounded up. The
    ///      high-water mark uses it, so a price only counts as above the mark when it truly is.
    function _sharePriceCeil() internal view returns (uint256) {
        (uint256 assets, uint256 shares) = SharePrice.quote(SharePrice.load(_layout()));
        return Math.mulDiv(assets, PoolConstants.PRICE_SCALE, shares, Math.Rounding.Ceil);
    }
}
