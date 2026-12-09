// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ICommissionSplitter} from "../interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolWithdrawals} from "./PoolWithdrawals.sol";
import {ReportMath} from "./ReportMath.sol";

/// @title PoolReports
/// @notice Oracle reports (spec 5): structural checks, rise and loss bounds, held reports,
///         high-water-mark commission (D14) attributed through the splitter (D9), and
///         finalization of the withdrawal queue.
abstract contract PoolReports is PoolWithdrawals {
    using SafeCast for uint256;

    /// @dev Valuation of one report. `el` is the recognised part of `elReceivedWei`.
    struct Assessment {
        uint256 pre;
        uint256 post;
        uint256 el;
        uint256 deferred;
        int256 rewards;
    }

    /// @inheritdoc IStakingPool
    function submitReport(OracleReport calldata report) external nonReentrant {
        Layout storage l = _layout();
        if (msg.sender != l.oracle) revert Unauthorized(msg.sender);
        if (l.reportsPaused) revert ReportsPaused();
        if (l.heldReportHash != bytes32(0) && report.refSlot <= l.heldRefSlot) {
            revert StaleReport(report.refSlot, l.heldRefSlot);
        }
        _checkReport(report);

        Assessment memory a = _assess(report);
        if (a.rewards > 0 && !_boundRise(report, a)) return;
        if (a.rewards < 0 && !_boundLoss(report, a)) return;
        _applyReport(report, a);
    }

    /// @inheritdoc IStakingPool
    function confirmHeldReport(OracleReport calldata report) external nonReentrant {
        _onlyGuardianOrOwner();
        bytes32 held = _layout().heldReportHash;
        if (held == bytes32(0)) revert NoHeldReport();
        bytes32 given = keccak256(abi.encode(report));
        if (given != held) revert HeldReportMismatch(held, given);
        _checkReport(report);

        emit HeldReportConfirmed(report.refSlot, msg.sender);
        _applyReport(report, _assess(report));
    }

    /// @inheritdoc IStakingPool
    function rejectHeldReport() external nonReentrant {
        _onlyGuardianOrOwner();
        Layout storage l = _layout();
        if (l.heldReportHash == bytes32(0)) revert NoHeldReport();
        uint64 refSlot = l.heldRefSlot;
        _clearHold();
        emit HeldReportRejected(refSlot, msg.sender);
    }

    /// @inheritdoc IStakingPool
    function heldReport()
        external
        view
        returns (bytes32 reportHash, uint64 refSlot, uint64 firstHeldRefSlot, bytes32 reason)
    {
        Layout storage l = _layout();
        return (l.heldReportHash, l.heldRefSlot, l.firstHeldRefSlot, l.heldReason);
    }

    /// @inheritdoc IStakingPool
    function highWaterMark() external view returns (uint256) {
        return _layout().highWaterMark;
    }

    /// @dev Rejects a validator list update that breaks the status rules (spec 5.5). View, so a
    ///      malformed report is rejected before any hold decision.
    function _checkValidatorUpdates(OracleReport calldata report) internal view virtual;

    /// @dev Applies the validator status changes of an applied report.
    function _applyValidatorUpdates(OracleReport calldata report) internal virtual;

    function _onlyGuardianOrOwner() internal view {
        Layout storage l = _layout();
        if (msg.sender != l.guardian && msg.sender != l.owner) revert Unauthorized(msg.sender);
    }

    /// @dev Structural checks (spec 5.5): a failure reverts and changes nothing.
    function _checkReport(OracleReport calldata r) internal view {
        Layout storage l = _layout();
        if (r.refSlot <= l.lastRefSlot) revert StaleReport(r.refSlot, l.lastRefSlot);
        uint64 slot = _currentSlot();
        if (r.refSlot > slot) revert ReportOutOfBounds(PoolConstants.CHECK_REF_SLOT_IN_FUTURE, r.refSlot, slot);
        if (r.clProcessedDepositsGwei < l.clProcessedDepositsGwei || r.clProcessedDepositsGwei > l.totalDepositedGwei) {
            revert ReportOutOfBounds(
                PoolConstants.CHECK_PROCESSED_DEPOSITS, r.clProcessedDepositsGwei, l.totalDepositedGwei
            );
        }
        uint256 unaccounted = address(this).balance - l.accountedBalance;
        if (r.elReceivedWei > unaccounted) {
            revert ReportOutOfBounds(PoolConstants.CHECK_EL_RECEIVED, r.elReceivedWei, unaccounted);
        }
        _checkValidatorUpdates(r);
    }

    function _assess(OracleReport calldata r) internal view returns (Assessment memory a) {
        Layout storage l = _layout();
        uint256 inFlight = uint256(l.totalDepositedGwei - r.clProcessedDepositsGwei) * PoolConstants.WEI_PER_GWEI;
        a.pre = _totalAssets();
        a.el = r.elReceivedWei;
        a.post = _bufferedAssets() + a.el + uint256(r.clBalanceGwei) * PoolConstants.WEI_PER_GWEI + inFlight;
        a.rewards = a.post.toInt256() - a.pre.toInt256();
    }

    /// @dev Rise bound: defers the excess from `elReceivedWei` if it can, else holds.
    /// @return applies False when the report was held.
    function _boundRise(OracleReport calldata r, Assessment memory a) internal returns (bool applies) {
        Layout storage l = _layout();
        uint256 elapsed = uint256(r.refSlot - l.lastRefSlot) * SECONDS_PER_SLOT;
        uint256 limit = ReportMath.maxRise(a.pre, l.params.maxRewardAprBps, elapsed, l.params.maxReportGap);
        uint256 rise = uint256(a.rewards);
        if (rise <= limit) return true;

        uint256 excess = rise - limit;
        if (excess > a.el) {
            _hold(r, PoolConstants.REASON_MAX_RISE, rise, limit);
            return false;
        }
        a.el -= excess;
        a.deferred = excess;
        a.post -= excess;
        a.rewards = limit.toInt256();
        return true;
    }

    /// @dev Loss bound: holds, unless a held loss is confirmed by this later report.
    /// @return applies False when the report was held.
    function _boundLoss(OracleReport calldata r, Assessment memory a) internal returns (bool applies) {
        Layout storage l = _layout();
        uint256 loss = uint256(-a.rewards);
        uint256 limit = ReportMath.maxLoss(a.pre, l.params.maxLossBps);
        if (loss <= limit) return true;

        bool isConfirmingLoss = l.heldReportHash != bytes32(0) && l.heldReason == PoolConstants.REASON_MAX_LOSS
            && r.refSlot >= l.firstHeldRefSlot + l.params.lossConfirmSlots;
        if (isConfirmingLoss) {
            emit HeldReportConfirmed(r.refSlot, msg.sender);
            return true;
        }
        _hold(r, PoolConstants.REASON_MAX_LOSS, loss, limit);
        return false;
    }

    function _hold(OracleReport calldata r, bytes32 reason, uint256 value, uint256 limit) internal {
        Layout storage l = _layout();
        // A loss window keeps counting from the first held loss; anything else starts a new one.
        bool isLossWindowOpen = l.heldReportHash != bytes32(0) && l.heldReason == PoolConstants.REASON_MAX_LOSS
            && reason == PoolConstants.REASON_MAX_LOSS;
        if (!isLossWindowOpen) l.firstHeldRefSlot = r.refSlot;
        bytes32 reportHash = keccak256(abi.encode(r));
        l.heldReportHash = reportHash;
        l.heldRefSlot = r.refSlot;
        l.heldReason = reason;
        emit ReportHeld(r.refSlot, reportHash, reason, value, limit);
    }

    function _clearHold() internal {
        Layout storage l = _layout();
        l.heldReportHash = bytes32(0);
        l.heldRefSlot = 0;
        l.firstHeldRefSlot = 0;
        l.heldReason = bytes32(0);
    }

    function _applyReport(OracleReport calldata r, Assessment memory a) internal {
        Layout storage l = _layout();
        l.accountedBalance += a.el;
        l.clBalanceGwei = r.clBalanceGwei;
        l.clProcessedDepositsGwei = r.clProcessedDepositsGwei;
        l.lastRefSlot = r.refSlot;
        l.lastReportTimestamp = uint64(block.timestamp);
        _clearHold();

        uint256 commissionShares = _chargeCommission(a);
        _applyValidatorUpdates(r);
        _finalizeUpTo(r.finalizeUpToRequestId);
        emit ReportApplied(
            r.refSlot, r.clBalanceGwei, a.rewards, commissionShares, a.deferred, _totalAssets(), l.totalShares
        );
    }

    /// @dev Mints commission shares for rewards above the high-water mark, attributes them in the
    ///      splitter (spec 9.1), then raises the mark to the new price if it is higher.
    function _chargeCommission(Assessment memory a) internal returns (uint256 shares) {
        Layout storage l = _layout();
        if (a.rewards > 0) {
            uint256 sharesPlusVirtual = l.totalShares + PoolConstants.VIRTUAL_SHARES;
            uint256 commission = ReportMath.commissionAssets(
                a.post, uint256(a.rewards), l.highWaterMark, sharesPlusVirtual, l.commissionBps
            );
            if (commission > 0) shares = ReportMath.commissionShares(commission, a.post, sharesPlusVirtual);
        }
        if (shares > 0) {
            address recipient = l.commissionRecipient;
            _mint(recipient, shares);
            ICommissionSplitter(recipient).onCommissionMinted(l.operator, shares);
        }
        uint256 price = _sharePriceCeil();
        if (price > l.highWaterMark) l.highWaterMark = price;
    }
}
