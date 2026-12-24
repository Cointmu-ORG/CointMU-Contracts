// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolDefaults, StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title ParameterLogic
/// @notice Validates and stores the owner parameters of a pool (D13).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL. It
///      has no storage of its own: every state change goes through the pool's ERC-7201
///      `Layout`, passed by reference. Access control and the event stay in PoolGovernance.
library ParameterLogic {
    /// @notice Validates and stores one parameter; returns the old value. The caller checked
    ///         the role.
    function set(StakingPoolStorage.Layout storage l, bytes32 parameter, uint256 value) external returns (uint256 old) {
        _validate(parameter, value);
        old = _write(l, parameter, value);
    }

    /// @notice Checks a new pool's minimum deposit and defaults with the `setParameter` rules.
    function validateInitial(uint256 minDeposit, PoolDefaults calldata d) external pure {
        _validate(PoolConstants.PARAM_MIN_DEPOSIT, minDeposit);
        _validate(PoolConstants.PARAM_FORCED_EXIT_DELAY, d.forcedExitDelay);
        _validate(PoolConstants.PARAM_BUFFER_TARGET_BPS, d.bufferTargetBps);
        _validate(PoolConstants.PARAM_VETTED_KEY_LIMIT, d.vettedKeyLimit);
        _validate(PoolConstants.PARAM_MAX_REWARD_APR_BPS, d.maxRewardAprBps);
        _validate(PoolConstants.PARAM_MAX_LOSS_BPS, d.maxLossBps);
        _validate(PoolConstants.PARAM_MAX_REPORT_GAP, d.maxReportGap);
        _validate(PoolConstants.PARAM_LOSS_CONFIRM_SLOTS, d.lossConfirmSlots);
        _validate(PoolConstants.PARAM_MIN_EXIT_AGE, d.minExitAge);
        _validate(PoolConstants.PARAM_EXIT_REQUEST_TIMEOUT, d.exitRequestTimeout);
        // Not a setParameter id (fixed per pool, plan A9), so it is checked here.
        if (d.commissionTimelock > PoolConstants.MAX_DURATION) {
            revert IStakingPool.InvalidParameter(PoolConstants.PARAM_COMMISSION_TIMELOCK, d.commissionTimelock);
        }
    }

    /// @dev Checks a parameter value: bps at most 10 000, the reward rate at most
    ///      MAX_REWARD_APR_BPS_CAP, durations and slot counts at most MAX_DURATION, the
    ///      key limit at most MAX_VETTED_KEY_LIMIT, and the minimum deposit, report gap and
    ///      forced-exit delay are not zero.
    function _validate(bytes32 parameter, uint256 value) private pure {
        uint256 max = 0;
        bool isZeroAllowed = true;
        if (parameter == PoolConstants.PARAM_BUFFER_TARGET_BPS || parameter == PoolConstants.PARAM_MAX_LOSS_BPS) {
            max = PoolConstants.BPS;
        } else if (parameter == PoolConstants.PARAM_MAX_REWARD_APR_BPS) {
            max = PoolConstants.MAX_REWARD_APR_BPS_CAP;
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
            revert IStakingPool.UnknownParameter(parameter);
        }
        if (value > max || (value == 0 && !isZeroAllowed)) revert IStakingPool.InvalidParameter(parameter, value);
    }

    /// @dev Stores a validated value; returns the old one.
    function _write(StakingPoolStorage.Layout storage l, bytes32 parameter, uint256 value)
        private
        returns (uint256 old)
    {
        PoolDefaults storage p = l.params;
        if (parameter == PoolConstants.PARAM_MIN_DEPOSIT) {
            (old, l.minDeposit) = (l.minDeposit, value);
        } else if (parameter == PoolConstants.PARAM_BUFFER_TARGET_BPS) {
            (old, p.bufferTargetBps) = (p.bufferTargetBps, uint16(value));
        } else if (parameter == PoolConstants.PARAM_VETTED_KEY_LIMIT) {
            (old, p.vettedKeyLimit) = (p.vettedKeyLimit, uint32(value));
        } else if (parameter == PoolConstants.PARAM_MAX_REWARD_APR_BPS) {
            (old, p.maxRewardAprBps) = (p.maxRewardAprBps, uint32(value));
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
}
