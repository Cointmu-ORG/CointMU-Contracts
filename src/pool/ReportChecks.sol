// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {ReportMath} from "./ReportMath.sol";
import {StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title ReportChecks
/// @notice Structural checks and the rise and loss sanity bounds of oracle reports (spec 5.5).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL, so
///      `address(this)` and `msg.sender` are the pool's. It has no storage of its own: every
///      state change (a held report) goes through the pool's ERC-7201 `Layout`, passed by
///      reference.
library ReportChecks {
    using SafeCast for uint256;

    /// @notice Valuation of one report. `el` is the recognised part of `elReceivedWei`.
    struct Assessment {
        uint256 pre;
        uint256 post;
        uint256 el;
        uint256 deferred;
        int256 rewards;
    }

    /// @notice Structural checks: a failure reverts and changes nothing. The pool checks the
    ///         validator lists afterwards.
    function checkStructure(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        uint64 currentSlot
    ) external view {
        if (r.refSlot <= l.lastRefSlot) {
            revert IStakingPool.StaleReport(r.refSlot, l.lastRefSlot);
        }
        if (r.refSlot > currentSlot) {
            revert IStakingPool.ReportOutOfBounds(PoolConstants.CHECK_REF_SLOT_IN_FUTURE, r.refSlot, currentSlot);
        }
        if (r.clProcessedDepositsGwei < l.clProcessedDepositsGwei || r.clProcessedDepositsGwei > l.totalDepositedGwei) {
            revert IStakingPool.ReportOutOfBounds(
                PoolConstants.CHECK_PROCESSED_DEPOSITS, r.clProcessedDepositsGwei, l.totalDepositedGwei
            );
        }
        uint256 unaccounted = address(this).balance - l.accountedBalance;
        if (r.elReceivedWei > unaccounted) {
            revert IStakingPool.ReportOutOfBounds(PoolConstants.CHECK_EL_RECEIVED, r.elReceivedWei, unaccounted);
        }
    }

    /// @notice Applies the rise and loss bounds. A rise above the bound is deferred from
    ///         `elReceivedWei` if it can be, else the report is held; a loss above the bound is
    ///         held unless it confirms an earlier held loss.
    /// @return applies False when the report was held.
    /// @return bounded The assessment after any deferral.
    function applyBounds(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        Assessment memory a,
        uint256 secondsPerSlot
    ) external returns (bool applies, Assessment memory bounded) {
        if (a.rewards > 0) applies = _boundRise(l, r, a, secondsPerSlot);
        else if (a.rewards < 0) applies = _boundLoss(l, r, a);
        else applies = true;
        bounded = a;
    }

    function _boundRise(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        Assessment memory a,
        uint256 secondsPerSlot
    ) private returns (bool applies) {
        uint256 elapsed = uint256(r.refSlot - l.lastRefSlot) * secondsPerSlot;
        uint256 limit = ReportMath.maxRise(a.pre, l.params.maxRewardAprBps, elapsed, l.params.maxReportGap);
        uint256 rise = uint256(a.rewards);
        if (rise <= limit) return true;

        uint256 excess = rise - limit;
        if (excess > a.el) {
            _hold(l, r, PoolConstants.REASON_MAX_RISE, rise, limit);
            return false;
        }
        a.el -= excess;
        a.deferred = excess;
        a.post -= excess;
        a.rewards = limit.toInt256();
        return true;
    }

    function _boundLoss(StakingPoolStorage.Layout storage l, IStakingPool.OracleReport calldata r, Assessment memory a)
        private
        returns (bool applies)
    {
        uint256 loss = uint256(-a.rewards);
        uint256 limit = ReportMath.maxLoss(a.pre, l.params.maxLossBps);
        if (loss <= limit) return true;

        bool isConfirmingLoss = l.heldReportHash != bytes32(0) && l.heldReason == PoolConstants.REASON_MAX_LOSS
            && r.refSlot >= l.firstHeldRefSlot + l.params.lossConfirmSlots;
        if (isConfirmingLoss) {
            emit IStakingPool.HeldReportConfirmed(r.refSlot, msg.sender);
            return true;
        }
        _hold(l, r, PoolConstants.REASON_MAX_LOSS, loss, limit);
        return false;
    }

    function _hold(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        bytes32 reason,
        uint256 value,
        uint256 limit
    ) private {
        // A loss window keeps counting from the first held loss; anything else starts a new one.
        bool isLossWindowOpen = l.heldReportHash != bytes32(0) && l.heldReason == PoolConstants.REASON_MAX_LOSS
            && reason == PoolConstants.REASON_MAX_LOSS;
        if (!isLossWindowOpen) l.firstHeldRefSlot = r.refSlot;
        bytes32 reportHash = keccak256(abi.encode(r));
        l.heldReportHash = reportHash;
        l.heldRefSlot = r.refSlot;
        l.heldReason = reason;
        emit IStakingPool.ReportHeld(r.refSlot, reportHash, reason, value, limit);
    }
}
