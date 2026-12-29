// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ICommissionSplitter} from "../interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolWithdrawals} from "./PoolWithdrawals.sol";
import {ReportChecks} from "./ReportChecks.sol";
import {ReportMath} from "./ReportMath.sol";
import {SharePrice} from "./SharePrice.sol";

/// @title PoolReports
/// @notice Oracle reports (spec 5): structural checks, rise and loss bounds, held reports,
///         high-water-mark commission (D14) attributed through the splitter (D9), and
///         finalization of the withdrawal queue.
abstract contract PoolReports is PoolWithdrawals {
    using SafeCast for uint256;

    /// @inheritdoc IStakingPool
    function submitReport(OracleReport calldata report) external nonReentrant {
        Layout storage l = _layout();
        if (msg.sender != l.oracle) revert Unauthorized(msg.sender);
        if (_areReportsPaused()) revert ReportsPaused();
        if (l.heldReportHash != bytes32(0) && report.refSlot <= l.heldRefSlot) {
            revert StaleReport(report.refSlot, l.heldRefSlot);
        }
        _checkReport(report);
        ReportChecks.checkAge(report.refSlot, _currentSlot(), _slotAt(l.lastReportTimestamp));

        (bool applies, ReportChecks.Assessment memory a) =
            ReportChecks.applyBounds(_layout(), report, _assess(report), SECONDS_PER_SLOT);
        if (applies) _applyReport(report, a);
    }

    /// @inheritdoc IStakingPool
    function confirmHeldReport(OracleReport calldata report) external nonReentrant {
        _onlyGuardianOrOwner();
        if (_areReportsPaused()) revert ReportsPaused();
        bytes32 held = _layout().heldReportHash;
        if (held == bytes32(0)) revert NoHeldReport();
        bytes32 given = keccak256(abi.encode(report));
        if (given != held) revert HeldReportMismatch(held, given);
        _checkReport(report);

        emit HeldReportConfirmed(report.refSlot, msg.sender);
        _layout().lossSeriesRefSlot = 0;
        ReportChecks.Assessment memory a = _assess(report);
        // Early leavers can give up more than the loss during the hold. That is a rise, and it waits
        // for the next value report, which bounds it.
        if (a.rewards > 0) (a.unrecognised, a.post, a.rewards) = (uint256(a.rewards), a.pre, 0);
        _layout().chargedUnrecognised = Math.min(_layout().chargedUnrecognised, a.unrecognised);
        _applyReport(report, a);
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
        bytes32 heldReason = l.heldReportHash == bytes32(0) ? bytes32(0) : PoolConstants.REASON_MAX_LOSS;
        return (l.heldReportHash, l.heldRefSlot, l.firstHeldRefSlot, heldReason);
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

    /// @dev Structural checks (spec 5.5), then the validator lists: a failure reverts and
    ///      changes nothing.
    function _checkReport(OracleReport calldata r) internal view {
        ReportChecks.checkStructure(_layout(), r, _currentSlot());
        _checkValidatorUpdates(r);
    }

    /// @dev `post` counts all value the report shows, also what earlier reports left unrecognised.
    function _assess(OracleReport calldata r) internal view returns (ReportChecks.Assessment memory a) {
        Layout storage l = _layout();
        uint256 inFlight = uint256(l.totalDepositedGwei - r.clProcessedDepositsGwei) * PoolConstants.WEI_PER_GWEI;
        a.pre = _totalAssets();
        a.post = _bufferedAssets() + r.elReceivedWei + uint256(r.clBalanceGwei) * PoolConstants.WEI_PER_GWEI + inFlight;
        a.rewards = a.post.toInt256() - a.pre.toInt256();
    }

    function _clearHold() internal {
        Layout storage l = _layout();
        l.heldReportHash = bytes32(0);
        l.heldRefSlot = 0;
        l.firstHeldRefSlot = 0;
        l.firstHeldLossGwei = 0;
    }

    function _applyReport(OracleReport calldata r, ReportChecks.Assessment memory a) internal {
        Layout storage l = _layout();
        l.accountedBalance += r.elReceivedWei;
        l.priceStakeCap = Math.saturatingSub(l.priceStakeCap, r.elReceivedWei);
        l.unrecognisedAssets = a.unrecognised.toUint192();
        l.clBalanceGwei = r.clBalanceGwei;
        l.clProcessedDepositsGwei = r.clProcessedDepositsGwei;
        l.lastRefSlot = r.refSlot;
        l.lastReportTimestamp = uint64(block.timestamp);
        _clearHold();

        uint256 commissionShares = _chargeCommission(a);
        _applyValidatorUpdates(r);
        _finalizeUpTo(r.finalizeUpToRequestId);
        // After finalization too: the rewards a ticket forfeits lift the price of the other shares.
        uint256 price = _sharePriceCeil();
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (price > l.highWaterMark) l.highWaterMark = price;
        emit ReportApplied(
            r.refSlot, r.clBalanceGwei, a.rewards, commissionShares, a.unrecognised, _totalAssets(), l.totalShares
        );
        // Last, after every state change: attribute the commission in the splitter (spec 9.1).
        // A reverting splitter reverts the report.
        if (commissionShares > 0) {
            ICommissionSplitter(l.commissionRecipient).onCommissionMinted(l.operator, commissionShares);
        }
    }

    /// @dev Mints commission shares for earned rewards above the high-water mark. _applyReport raises the
    ///      mark and calls the splitter hook afterwards.
    function _chargeCommission(ReportChecks.Assessment memory a) internal returns (uint256 shares) {
        Layout storage l = _layout();
        if (a.earned > 0) {
            // Measured and minted at the price of free shares: `quote` counts 1 wei on top.
            (uint256 priceAssets, uint256 priceShares) = SharePrice.quote(SharePrice.load(l));
            uint256 commission =
                ReportMath.commissionAssets(priceAssets - 1, a.earned, l.highWaterMark, priceShares, l.commissionBps);
            if (commission > 0) shares = ReportMath.commissionShares(commission, priceAssets - 1, priceShares);
        }
        if (shares > 0) _mint(l.commissionRecipient, shares);
    }
}
