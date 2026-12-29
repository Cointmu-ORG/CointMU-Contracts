// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolGovernance} from "./PoolGovernance.sol";
import {CostBasis} from "./StakingPoolStorage.sol";

/// @title PoolViews
/// @notice One-call views for the app screens and the role, flag and commission getters.
abstract contract PoolViews is PoolGovernance {
    /// @inheritdoc IStakingPool
    function poolSummary() external view returns (PoolSummary memory s) {
        Layout storage l = _layout();
        s.name = l.name;
        s.operator = l.operator;
        s.commissionBps = l.commissionBps;
        s.pendingCommissionBps = l.pendingCommissionBps;
        s.pendingCommissionEta = l.pendingCommissionEta;
        s.totalAssets = _totalAssets();
        s.totalShares = l.totalShares;
        s.minDeposit = l.minDeposit;
        s.bufferedAssets = _bufferedAssets();
        s.reservedAssets = l.reservedAssets;
        s.pendingWithdrawalAssets = l.pendingWithdrawalAssets;
        s.clBalanceGwei = l.clBalanceGwei;
        s.stakedValidators = l.stakedValidators;
        s.pendingValidators = l.pendingValidators;
        s.exitingValidators = l.exitingValidators;
        s.lastReportRefSlot = l.lastRefSlot;
        s.lastReportTimestamp = l.lastReportTimestamp;
        s.depositsPaused = _areDepositsPaused();
        s.reportsPaused = _areReportsPaused();
        s.isReportHeld = l.heldReportHash != bytes32(0);
        s.unrecognisedAssets = l.unrecognisedAssets;
        s.isLossUnresolved = l.lossSeriesRefSlot != 0;
    }

    /// @inheritdoc IStakingPool
    /// @dev `claimableAssets` walks the account's own request list: an account with very many
    ///      requests only makes its own view slower.
    function positionOf(address account) external view returns (Position memory p) {
        Layout storage l = _layout();
        p.shares = l.shares[account];
        p.assets = _toAssets(p.shares);
        CostBasis storage basis = l.costBasis[account];
        p.costBasis = basis.assets;
        if (basis.lastDepositAt != 0) p.fullValueFrom = basis.lastDepositAt + PoolConstants.EARLY_EXIT_WINDOW;
        p.withdrawableAssets = p.assets;
        if (_isInExitWindow(basis)) {
            p.withdrawableAssets = Math.min(p.assets, Math.min(p.costBasis, basis.windowAssets));
        }
        p.pendingWithdrawalShares = l.escrowedShares[account];
        uint256[] storage ids = l.requestIdsOf[account];
        for (uint256 i; i < ids.length; ++i) {
            WithdrawalRequest storage r = l.requests[ids[i]];
            if (r.status == WithdrawalStatus.Finalized) p.claimableAssets += r.assets;
        }
    }

    /// @inheritdoc IStakingPool
    function name() external view returns (string memory) {
        return _layout().name;
    }

    /// @inheritdoc IStakingPool
    function commissionBps() external view returns (uint16) {
        return _layout().commissionBps;
    }

    /// @inheritdoc IStakingPool
    function maxCommissionBps() external pure returns (uint16) {
        return PoolConstants.MAX_COMMISSION_BPS;
    }

    /// @inheritdoc IStakingPool
    function commissionTimelock() external view returns (uint64) {
        return _layout().params.commissionTimelock;
    }

    /// @inheritdoc IStakingPool
    function pendingCommission() external view returns (uint16 bps, uint64 eta) {
        Layout storage l = _layout();
        return (l.pendingCommissionBps, l.pendingCommissionEta);
    }

    /// @inheritdoc IStakingPool
    function commissionRecipient() external view returns (address) {
        return _layout().commissionRecipient;
    }

    /// @inheritdoc IStakingPool
    function owner() external view returns (address) {
        return _layout().owner;
    }

    /// @inheritdoc IStakingPool
    function operator() external view returns (address) {
        return _layout().operator;
    }

    /// @inheritdoc IStakingPool
    function oracle() external view returns (address) {
        return _layout().oracle;
    }

    /// @inheritdoc IStakingPool
    function guardian() external view returns (address) {
        return _layout().guardian;
    }

    /// @inheritdoc IStakingPool
    function guardianPauseEnds() external view returns (uint64 depositsPauseEnd, uint64 reportsPauseEnd) {
        Layout storage l = _layout();
        return (l.guardianDepositsPauseEnd, l.guardianReportsPauseEnd);
    }

    /// @inheritdoc IStakingPool
    function depositsPaused() external view returns (bool) {
        return _areDepositsPaused();
    }

    /// @inheritdoc IStakingPool
    function reportsPaused() external view returns (bool) {
        return _areReportsPaused();
    }

    /// @inheritdoc IStakingPool
    function registry() external view returns (address) {
        return _layout().registry;
    }
}
