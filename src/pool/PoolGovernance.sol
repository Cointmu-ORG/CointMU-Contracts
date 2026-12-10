// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolExits} from "./PoolExits.sol";
import {PoolDefaults} from "./StakingPoolStorage.sol";

/// @title PoolGovernance
/// @notice Pauses, roles, parameters and the commission timelock (spec 3, 9, 12; D2, D13).
abstract contract PoolGovernance is PoolExits {
    /// @inheritdoc IStakingPool
    function pauseDeposits() external {
        _onlyGuardianOrOwner();
        _layout().depositsPaused = true;
        emit DepositsPausedSet(msg.sender, true);
    }

    /// @inheritdoc IStakingPool
    function unpauseDeposits() external {
        _onlyOwner();
        _layout().depositsPaused = false;
        emit DepositsPausedSet(msg.sender, false);
    }

    /// @inheritdoc IStakingPool
    function pauseReports() external {
        _onlyGuardianOrOwner();
        _layout().reportsPaused = true;
        emit ReportsPausedSet(msg.sender, true);
    }

    /// @inheritdoc IStakingPool
    function unpauseReports() external {
        _onlyOwner();
        _layout().reportsPaused = false;
        emit ReportsPausedSet(msg.sender, false);
    }

    /// @inheritdoc IStakingPool
    function setRole(bytes32 role, address account) external {
        _onlyOwner();
        if (account == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        address old = address(0);
        if (role == PoolConstants.ROLE_OPERATOR) (old, l.operator) = (l.operator, account);
        else if (role == PoolConstants.ROLE_ORACLE) (old, l.oracle) = (l.oracle, account);
        else if (role == PoolConstants.ROLE_GUARDIAN) (old, l.guardian) = (l.guardian, account);
        else revert UnknownParameter(role);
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
        _validateParameter(parameter, value);
        uint256 old = _writeParameter(parameter, value);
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
        _setCommission(l, l.pendingCommissionBps);
    }

    /// @inheritdoc IStakingPool
    function cancelCommission() external {
        _onlyOwner();
        Layout storage l = _layout();
        if (l.pendingCommissionEta == 0) revert NoPendingCommission();
        emit CommissionChangeCancelled(l.pendingCommissionBps);
        l.pendingCommissionBps = 0;
        l.pendingCommissionEta = 0;
    }

    function _onlyOwner() internal view {
        if (msg.sender != _layout().owner) revert Unauthorized(msg.sender);
    }

    /// @dev Checks a parameter value: bps at most 10 000, durations and slot counts at most
    ///      MAX_DURATION, the key limit at most MAX_VETTED_KEY_LIMIT, and the minimum deposit, report gap and
    ///      forced-exit delay are not zero.
    function _validateParameter(bytes32 parameter, uint256 value) internal pure {
        uint256 max = 0;
        bool isZeroAllowed = true;
        if (
            parameter == PoolConstants.PARAM_BUFFER_TARGET_BPS || parameter == PoolConstants.PARAM_MAX_REWARD_APR_BPS
                || parameter == PoolConstants.PARAM_MAX_LOSS_BPS
        ) {
            max = PoolConstants.BPS;
        } else if (parameter == PoolConstants.PARAM_VETTED_KEY_LIMIT) {
            max = PoolConstants.MAX_VETTED_KEY_LIMIT;
        } else if (parameter == PoolConstants.PARAM_MIN_DEPOSIT) {
            (max, isZeroAllowed) = (type(uint256).max, false);
        } else if (
            parameter == PoolConstants.PARAM_MAX_REPORT_GAP || parameter == PoolConstants.PARAM_FORCED_EXIT_DELAY
        ) {
            (max, isZeroAllowed) = (PoolConstants.MAX_DURATION, false);
        } else if (
            parameter == PoolConstants.PARAM_LOSS_CONFIRM_SLOTS || parameter == PoolConstants.PARAM_MIN_EXIT_AGE
                || parameter == PoolConstants.PARAM_EXIT_REQUEST_TIMEOUT
        ) {
            max = PoolConstants.MAX_DURATION;
        } else {
            revert UnknownParameter(parameter);
        }
        if (value > max || (value == 0 && !isZeroAllowed)) revert InvalidParameter(parameter, value);
    }

    /// @dev Checks every default with the `setParameter` rules (initialisation).
    function _validateDefaults(PoolDefaults calldata d) internal pure {
        _validateParameter(PoolConstants.PARAM_FORCED_EXIT_DELAY, d.forcedExitDelay);
        _validateParameter(PoolConstants.PARAM_BUFFER_TARGET_BPS, d.bufferTargetBps);
        _validateParameter(PoolConstants.PARAM_VETTED_KEY_LIMIT, d.vettedKeyLimit);
        _validateParameter(PoolConstants.PARAM_MAX_REWARD_APR_BPS, d.maxRewardAprBps);
        _validateParameter(PoolConstants.PARAM_MAX_LOSS_BPS, d.maxLossBps);
        _validateParameter(PoolConstants.PARAM_MAX_REPORT_GAP, d.maxReportGap);
        _validateParameter(PoolConstants.PARAM_LOSS_CONFIRM_SLOTS, d.lossConfirmSlots);
        _validateParameter(PoolConstants.PARAM_MIN_EXIT_AGE, d.minExitAge);
        _validateParameter(PoolConstants.PARAM_EXIT_REQUEST_TIMEOUT, d.exitRequestTimeout);
        // Not a setParameter id (fixed per pool, plan A9), so it is checked here.
        if (d.commissionTimelock > PoolConstants.MAX_DURATION) {
            revert InvalidParameter(PoolConstants.PARAM_COMMISSION_TIMELOCK, d.commissionTimelock);
        }
    }

    /// @dev Stores a validated value; returns the old one.
    function _writeParameter(bytes32 parameter, uint256 value) private returns (uint256 old) {
        Layout storage l = _layout();
        PoolDefaults storage p = l.params;
        if (parameter == PoolConstants.PARAM_MIN_DEPOSIT) {
            (old, l.minDeposit) = (l.minDeposit, value);
        } else if (parameter == PoolConstants.PARAM_BUFFER_TARGET_BPS) {
            (old, p.bufferTargetBps) = (p.bufferTargetBps, uint16(value));
        } else if (parameter == PoolConstants.PARAM_VETTED_KEY_LIMIT) {
            (old, p.vettedKeyLimit) = (p.vettedKeyLimit, uint32(value));
        } else if (parameter == PoolConstants.PARAM_MAX_REWARD_APR_BPS) {
            (old, p.maxRewardAprBps) = (p.maxRewardAprBps, uint16(value));
        } else if (parameter == PoolConstants.PARAM_MAX_LOSS_BPS) {
            (old, p.maxLossBps) = (p.maxLossBps, uint16(value));
        } else if (parameter == PoolConstants.PARAM_MAX_REPORT_GAP) {
            (old, p.maxReportGap) = (p.maxReportGap, uint64(value));
        } else if (parameter == PoolConstants.PARAM_LOSS_CONFIRM_SLOTS) {
            (old, p.lossConfirmSlots) = (p.lossConfirmSlots, uint64(value));
        } else if (parameter == PoolConstants.PARAM_FORCED_EXIT_DELAY) {
            (old, p.forcedExitDelay) = (p.forcedExitDelay, uint64(value));
        } else if (parameter == PoolConstants.PARAM_MIN_EXIT_AGE) {
            (old, p.minExitAge) = (p.minExitAge, uint64(value));
        } else {
            (old, p.exitRequestTimeout) = (p.exitRequestTimeout, uint64(value));
        }
    }

    function _setCommission(Layout storage l, uint16 newBps) private {
        emit CommissionChanged(l.commissionBps, newBps);
        l.commissionBps = newBps;
        l.pendingCommissionBps = 0;
        l.pendingCommissionEta = 0;
    }
}
