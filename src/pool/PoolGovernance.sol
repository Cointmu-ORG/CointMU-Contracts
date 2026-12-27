// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {ParameterLogic} from "./ParameterLogic.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolExits} from "./PoolExits.sol";

/// @title PoolGovernance
/// @notice Pauses, roles, parameters and the commission timelock (spec 3, 9, 12; D2, D13).
abstract contract PoolGovernance is PoolExits {
    /// @inheritdoc IStakingPool
    function pauseDeposits() external {
        Layout storage l = _layout();
        if (msg.sender == l.owner) l.depositsPaused = true;
        else l.guardianDepositsPauseEnd = _guardianPauseEnd(l.guardianDepositsPauseEnd);
        emit DepositsPausedSet(msg.sender, true);
    }

    /// @inheritdoc IStakingPool
    function unpauseDeposits() external {
        _onlyOwner();
        Layout storage l = _layout();
        l.depositsPaused = false;
        l.guardianDepositsPauseEnd = _cutShort(l.guardianDepositsPauseEnd);
        emit DepositsPausedSet(msg.sender, false);
    }

    /// @inheritdoc IStakingPool
    function pauseReports() external {
        Layout storage l = _layout();
        if (msg.sender == l.owner) l.reportsPaused = true;
        else l.guardianReportsPauseEnd = _guardianPauseEnd(l.guardianReportsPauseEnd);
        emit ReportsPausedSet(msg.sender, true);
    }

    /// @inheritdoc IStakingPool
    function unpauseReports() external {
        _onlyOwner();
        Layout storage l = _layout();
        l.reportsPaused = false;
        l.guardianReportsPauseEnd = _cutShort(l.guardianReportsPauseEnd);
        emit ReportsPausedSet(msg.sender, false);
    }

    /// @inheritdoc IStakingPool
    function setRole(bytes32 role, address account) external {
        _onlyOwner();
        if (account == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        address old = address(0);
        if (role == PoolConstants.ROLE_OPERATOR) {
            (old, l.operator) = (l.operator, account);
            // The old operator's proposal ends with its role.
            if (l.pendingCommissionEta != 0) _cancelCommission(l);
        } else if (role == PoolConstants.ROLE_ORACLE) {
            (old, l.oracle) = (l.oracle, account);
            // Losses the old oracle reported count for nothing now: the next one gets a hold and
            // clocks of its own. An unresolved loss stays unresolved. Also when `account` is the
            // same committee with new members (spec 5.4).
            (l.firstHeldLossGwei, l.lossSeriesLossGwei) = (0, 0);
        } else if (role == PoolConstants.ROLE_GUARDIAN) {
            (old, l.guardian) = (l.guardian, account);
            // The old guardian's pauses end with it, and the new one starts without a cooldown.
            (l.guardianDepositsPauseEnd, l.guardianReportsPauseEnd) = (0, 0);
        } else {
            revert UnknownParameter(role);
        }
        emit RoleChanged(role, old, account);
    }

    /// @inheritdoc IStakingPool
    function setCommissionRecipient(address recipient) external {
        _onlyOwner();
        if (recipient == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        emit CommissionRecipientChanged(l.commissionRecipient, recipient);
        l.commissionRecipient = recipient;
    }

    /// @inheritdoc IStakingPool
    function setParameter(bytes32 parameter, uint256 value) external {
        _onlyOwner();
        uint256 old = ParameterLogic.set(_layout(), parameter, value);
        emit ParameterChanged(parameter, old, value);
    }

    /// @inheritdoc IStakingPool
    function proposeCommission(uint16 newBps) external {
        _onlyOperator();
        if (newBps > PoolConstants.MAX_COMMISSION_BPS) {
            revert CommissionAboveCap(newBps, PoolConstants.MAX_COMMISSION_BPS);
        }
        Layout storage l = _layout();
        if (newBps <= l.commissionBps) {
            // A decrease applies at once and replaces any pending increase (D2).
            _setCommission(l, newBps);
            return;
        }
        uint64 eta = uint64(block.timestamp) + l.params.commissionTimelock;
        l.pendingCommissionBps = newBps;
        l.pendingCommissionEta = eta;
        emit CommissionChangeProposed(newBps, eta);
    }

    /// @inheritdoc IStakingPool
    function applyCommission() external {
        Layout storage l = _layout();
        uint64 eta = l.pendingCommissionEta;
        if (eta == 0) revert NoPendingCommission();
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (block.timestamp < eta) revert CommissionTimelockActive(eta);
        uint256 expiresAt = uint256(eta) + PoolConstants.COMMISSION_APPLY_WINDOW;
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (block.timestamp >= expiresAt) revert CommissionProposalExpired(expiresAt);
        _setCommission(l, l.pendingCommissionBps);
    }

    /// @inheritdoc IStakingPool
    function cancelCommission() external {
        _onlyOwner();
        Layout storage l = _layout();
        if (l.pendingCommissionEta == 0) revert NoPendingCommission();
        _cancelCommission(l);
    }

    /// @dev End of a pause the guardian starts now. Reverts while the last one runs, so it cannot
    ///      be extended, and during the cooldown after it.
    function _guardianPauseEnd(uint64 lastEnd) private view returns (uint64) {
        if (msg.sender != _layout().guardian) revert Unauthorized(msg.sender);
        uint64 availableAt = lastEnd + PoolConstants.GUARDIAN_PAUSE_COOLDOWN;
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (lastEnd != 0 && block.timestamp < availableAt) revert GuardianPauseCooldown(availableAt);
        return uint64(block.timestamp) + PoolConstants.GUARDIAN_PAUSE_DURATION;
    }

    /// @dev Ends a running guardian pause now; the cooldown counts from here.
    function _cutShort(uint64 end) private view returns (uint64) {
        return uint64(Math.min(end, block.timestamp));
    }

    function _onlyOwner() internal view {
        if (msg.sender != _layout().owner) revert Unauthorized(msg.sender);
    }

    function _cancelCommission(Layout storage l) private {
        emit CommissionChangeCancelled(l.pendingCommissionBps);
        l.pendingCommissionBps = 0;
        l.pendingCommissionEta = 0;
    }

    function _setCommission(Layout storage l, uint16 newBps) private {
        emit CommissionChanged(l.commissionBps, newBps);
        l.commissionBps = newBps;
        l.pendingCommissionBps = 0;
        l.pendingCommissionEta = 0;
    }
}
