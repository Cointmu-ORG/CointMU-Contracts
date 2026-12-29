// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {ReportMath} from "./ReportMath.sol";
import {SharePrice} from "./SharePrice.sol";
import {StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title ReportChecks
/// @notice Structural checks and the rise and loss sanity bounds of oracle reports (spec 5.5).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL, so
///      `address(this)` and `msg.sender` are the pool's. It has no storage of its own: every
///      state change (a held report) goes through the pool's ERC-7201 `Layout`, passed by
///      reference.
library ReportChecks {
    using SafeCast for uint256;

    /// @notice Valuation of one report. `unrecognised` is the value above the rise bound, not
    ///         part of `post` or `rewards`.
    struct Assessment {
        uint256 pre;
        uint256 post;
        uint256 unrecognised;
        int256 rewards;
        /// Part of `rewards` that can pay commission, in wei.
        uint256 earned;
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
        // Less than the last report is valid: it corrects a report that counted deposits too early.
        if (r.clProcessedDepositsGwei > l.totalDepositedGwei) {
            revert IStakingPool.ReportOutOfBounds(
                PoolConstants.CHECK_PROCESSED_DEPOSITS, r.clProcessedDepositsGwei, l.totalDepositedGwei
            );
        }
        uint256 unaccounted = address(this).balance - l.accountedBalance;
        if (r.elReceivedWei > unaccounted) {
            revert IStakingPool.ReportOutOfBounds(PoolConstants.CHECK_EL_RECEIVED, r.elReceivedWei, unaccounted);
        }
    }

    /// @notice Rejects a report that describes a slot too far in the past, or one that is not after
    ///         the block that applied the last report (spec 5.5): that report's CMU would still be
    ///         in this one's `elReceivedWei`. Only `submitReport` calls it: a held report stays
    ///         confirmable however long it waits. `checkStructure` already ruled out a future
    ///         `refSlot`.
    /// @param landedSlot Slot of the block that applied the last report.
    function checkAge(uint64 refSlot, uint64 currentSlot, uint64 landedSlot) external pure {
        if (refSlot <= landedSlot) revert IStakingPool.StaleReport(refSlot, landedSlot);
        uint64 age = currentSlot - refSlot;
        if (age > PoolConstants.MAX_REPORT_AGE_SLOTS) {
            revert IStakingPool.ReportOutOfBounds(
                PoolConstants.CHECK_REF_SLOT_TOO_OLD, refSlot, currentSlot - PoolConstants.MAX_REPORT_AGE_SLOTS
            );
        }
    }

    /// @notice Applies the continuation rule, then the rise and loss bounds (spec 5.3, 5.5).
    ///         Less than one frame after the last value report, a report must be a
    ///         continuation: the stored CL figures and no elReceivedWei, so it moves only
    ///         validator statuses; while a report is held it reverts ReportIsHeld. Any other
    ///         report is a value report: a rise above the bound applies up to the bound and
    ///         the rest stays unrecognised until later reports; a loss above the bound is held
    ///         unless it confirms an earlier held loss of about the same size, or losses of that
    ///         size were reported for LOSS_SERIES_DURATION, or losses of any size were reported for
    ///         MAX_LOSS_UNRESOLVED.
    /// @dev Called only by submitReport. A held report also starts a new frame, so nothing but
    ///      the guardian, the owner or a fresh report one frame later resolves it.
    /// @return applies False when the report was held.
    /// @return bounded The assessment with the rise cut to the bound.
    function applyBounds(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        Assessment memory a,
        uint256 secondsPerSlot
    ) external returns (bool applies, Assessment memory bounded) {
        uint64 anchor = l.lastValueRefSlot;
        if (anchor != 0 && r.refSlot < anchor + PoolConstants.FRAME_SLOTS) {
            _checkContinuation(l, r, anchor);
            // The stored figures move no value, and what they left unrecognised stays so.
            (a.post, a.rewards, a.unrecognised) = (a.pre, 0, l.unrecognisedAssets);
            return (true, a);
        }
        // The stored CL figures date from the anchor once it applied (lastRefSlot >= anchor;
        // continuations only move lastRefSlot), else from lastRefSlot (anchor held or none).
        uint64 riseBase = anchor != 0 && l.lastRefSlot >= anchor ? anchor : l.lastRefSlot;
        l.lastValueRefSlot = r.refSlot;

        applies = true;
        uint256 elapsed = uint256(r.refSlot - riseBase) * secondsPerSlot;
        uint256 maxRise = SharePrice.maxRise(l, elapsed, r.elReceivedWei);
        if (a.rewards > 0) {
            _boundRise(a, maxRise);
            a.earned = Math.min(_takeUncharged(l, a), SharePrice.maxEarned(l, elapsed));
        }
        if (a.rewards < 0) applies = _boundLoss(l, r, a, anchor, secondsPerSlot);
        if (applies) {
            l.lossSeriesRefSlot = 0;
            l.chargedUnrecognised = Math.min(l.chargedUnrecognised, a.unrecognised);
            SharePrice.setLimit(l, maxRise, elapsed, r.elReceivedWei);
        }
        bounded = a;
    }

    /// @dev Part of the recognised rise that was never in the price before. It comes first; the rest
    ///      is value that early leavers gave back, and it leaves `chargedUnrecognised`.
    function _takeUncharged(StakingPoolStorage.Layout storage l, Assessment memory a)
        private
        returns (uint256 uncharged)
    {
        uint256 rewards = uint256(a.rewards);
        uncharged = Math.min(rewards, Math.saturatingSub(rewards + a.unrecognised, l.chargedUnrecognised));
        l.chargedUnrecognised = Math.saturatingSub(l.chargedUnrecognised, rewards - uncharged);
    }

    function _checkContinuation(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        uint64 anchor
    ) private view {
        if (l.heldReportHash != bytes32(0)) revert IStakingPool.ReportIsHeld(l.heldRefSlot);
        if (
            r.clBalanceGwei != l.clBalanceGwei || r.clProcessedDepositsGwei != l.clProcessedDepositsGwei
                || r.elReceivedWei != 0
        ) {
            revert IStakingPool.ReportOutOfBounds(
                PoolConstants.CHECK_SPLIT_CONTINUATION, r.refSlot, anchor + PoolConstants.FRAME_SLOTS
            );
        }
    }

    /// @dev A stranger can top up a validator or send CMU to the pool, so a rise above the bound
    ///      must not stop reports: it is spread over later ones instead.
    function _boundRise(Assessment memory a, uint256 limit) private pure {
        uint256 rise = uint256(a.rewards);
        if (rise <= limit) return;
        a.unrecognised = rise - limit;
        a.post -= a.unrecognised;
        a.rewards = limit.toInt256();
    }

    /// @param anchor refSlot of the previous value report, applied or held; 0 = none.
    function _boundLoss(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        Assessment memory a,
        uint64 anchor,
        uint256 secondsPerSlot
    ) private returns (bool applies) {
        uint256 loss = uint256(-a.rewards);
        uint256 limit = ReportMath.maxLoss(a.pre, l.params.maxLossBps);
        if (loss <= limit) return true;

        uint256 gap = uint256(r.refSlot - anchor) * secondsPerSlot;
        l.lossReportedSeconds = _reportedSeconds(l, gap);
        // Rejections clear the hold but not the series. A long silence ends it: time in which
        // nobody reported the loss, such as a pause, does not count.
        bool isInSeries = l.lossSeriesRefSlot != 0 && _isAboutAsLarge(loss, l.lossSeriesLossGwei, limit)
            && gap <= PoolConstants.LOSS_SERIES_MAX_GAP;
        if (gap > PoolConstants.LOSS_SERIES_MAX_GAP) l.firstHeldLossGwei = 0; // the window ends too
        bool isConfirmingLoss =
            _isInLossWindow(l, loss, limit) && r.refSlot >= l.firstHeldRefSlot + l.params.lossConfirmSlots;
        if (isConfirmingLoss || _isOverdue(l, r.refSlot, isInSeries, secondsPerSlot)) {
            emit IStakingPool.HeldReportConfirmed(r.refSlot, msg.sender);
            return true;
        }
        if (!isInSeries) (l.lossSeriesRefSlot, l.lossSeriesLossGwei) = (r.refSlot, _ceilGwei(loss));
        _hold(l, r, loss, limit);
        return false;
    }

    /// @dev Time for which the current oracle has reported losses since the last applied value
    ///      report. Silence adds MAX_COUNTED_LOSS_GAP at most, so the guardian gets a hold to
    ///      reject after it; it adds something, so reports far apart cannot block for ever.
    /// @param gap Seconds since the previous loss report. Ignored for the first one.
    function _reportedSeconds(StakingPoolStorage.Layout storage l, uint256 gap) private view returns (uint64) {
        // A new oracle clears lossSeriesLossGwei, which no open series has at 0.
        if (l.lossSeriesRefSlot == 0 || l.lossSeriesLossGwei == 0) return 0;
        return l.lossReportedSeconds + Math.min(gap, PoolConstants.MAX_COUNTED_LOSS_GAP).toUint64();
    }

    /// @dev True when the loss applies without a hold: its series, or the time for which losses
    ///      were reported, is long enough.
    function _isOverdue(StakingPoolStorage.Layout storage l, uint64 refSlot, bool isInSeries, uint256 secondsPerSlot)
        private
        view
        returns (bool)
    {
        if (l.lossSeriesRefSlot == 0) return false;
        if (l.lossReportedSeconds >= PoolConstants.MAX_LOSS_UNRESOLVED) return true;
        return
            isInSeries && uint256(refSlot - l.lossSeriesRefSlot) * secondsPerSlot >= PoolConstants.LOSS_SERIES_DURATION;
    }

    /// @dev The loss window keeps counting from the loss that opened it; a much larger loss opens
    ///      a new one.
    function _hold(
        StakingPoolStorage.Layout storage l,
        IStakingPool.OracleReport calldata r,
        uint256 loss,
        uint256 limit
    ) private {
        if (!_isInLossWindow(l, loss, limit)) {
            l.firstHeldRefSlot = r.refSlot;
            l.firstHeldLossGwei = _ceilGwei(loss);
        }
        bytes32 reportHash = keccak256(abi.encode(r));
        l.heldReportHash = reportHash;
        l.heldRefSlot = r.refSlot;
        emit IStakingPool.ReportHeld(r.refSlot, reportHash, PoolConstants.REASON_MAX_LOSS, loss, limit);
    }

    /// @dev True while a loss is held and `loss` exceeds the one that opened its window by at
    ///      most `limit` (MAX_LOSS_BPS of the pool). A larger loss needs a window of its own.
    function _isInLossWindow(StakingPoolStorage.Layout storage l, uint256 loss, uint256 limit)
        private
        view
        returns (bool)
    {
        return l.heldReportHash != bytes32(0) && _isAboutAsLarge(loss, l.firstHeldLossGwei, limit);
    }

    function _isAboutAsLarge(uint256 loss, uint64 earlierLossGwei, uint256 limit) private pure returns (bool) {
        return loss <= uint256(earlierLossGwei) * PoolConstants.WEI_PER_GWEI + limit;
    }

    function _ceilGwei(uint256 amount) private pure returns (uint64) {
        return Math.ceilDiv(amount, PoolConstants.WEI_PER_GWEI).toUint64();
    }
}
