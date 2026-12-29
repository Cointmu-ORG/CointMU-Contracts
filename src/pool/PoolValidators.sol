// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {DepositData} from "./DepositData.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolReports} from "./PoolReports.sol";
import {ValidatorLogic} from "./ValidatorLogic.sol";

/// @title PoolValidators
/// @notice Validator keys and beacon deposits (spec 10): add, remove, 1 CMU pre-deposit, stake to
///         32 CMU after the oracle confirms the credentials, and the status changes reports carry.
/// @dev Role, pause and buffer checks live here; the work runs in the linked ValidatorLogic
///      library on this pool's storage.
abstract contract PoolValidators is PoolReports {
    /// @dev CMU a Confirmed validator still needs to reach 32 CMU.
    uint64 internal constant STAKE_TOP_UP_GWEI = PoolConstants.STAKE_PER_VALIDATOR_GWEI - PoolConstants.PREDEPOSIT_GWEI;

    /// @inheritdoc IStakingPool
    function addValidators(bytes[] calldata pubkeys, bytes[] calldata signatures) external nonReentrant {
        _onlyOperator();
        if (_areDepositsPaused()) revert DepositsPaused();
        ValidatorLogic.addValidators(_layout(), pubkeys, signatures);
    }

    /// @inheritdoc IStakingPool
    function removeValidators(uint256[] calldata validatorIds) external nonReentrant {
        _onlyOperator();
        ValidatorLogic.removeValidators(_layout(), validatorIds);
    }

    /// @inheritdoc IStakingPool
    function predeposit(uint256[] calldata validatorIds) external nonReentrant {
        _onlyOperator();
        _requireStakingOpen();
        _requireBuffer(validatorIds.length * PoolConstants.PREDEPOSIT_GWEI * PoolConstants.WEI_PER_GWEI);
        ValidatorLogic.predeposit(_layout(), validatorIds, DEPOSIT_CONTRACT);
    }

    /// @inheritdoc IStakingPool
    function stake(uint256[] calldata validatorIds) external nonReentrant {
        _onlyOperator();
        _requireStakingOpen();
        _requireBuffer(validatorIds.length * STAKE_TOP_UP_GWEI * PoolConstants.WEI_PER_GWEI);
        ValidatorLogic.stake(_layout(), validatorIds, STAKE_TOP_UP_GWEI, DEPOSIT_CONTRACT);
    }

    /// @inheritdoc IStakingPool
    function depositContract() external view returns (address) {
        return DEPOSIT_CONTRACT;
    }

    /// @inheritdoc IStakingPool
    function withdrawalCredentials() external view returns (bytes32) {
        return DepositData.credentials(address(this));
    }

    /// @inheritdoc IStakingPool
    function stakePerValidatorGwei() external pure returns (uint64) {
        return PoolConstants.STAKE_PER_VALIDATOR_GWEI;
    }

    /// @inheritdoc IStakingPool
    function validatorCount() external view returns (uint256) {
        return _layout().validators.length;
    }

    /// @inheritdoc IStakingPool
    function getValidator(uint256 validatorId) external view returns (Validator memory validator) {
        Layout storage l = _layout();
        if (validatorId < l.validators.length) validator = l.validators[validatorId];
    }

    /// @inheritdoc IStakingPool
    function getValidators(uint256 offset, uint256 limit) external view returns (Validator[] memory validators) {
        if (limit > PoolConstants.MAX_PAGE_SIZE) revert PageLimitTooLarge(limit, PoolConstants.MAX_PAGE_SIZE);
        Validator[] storage all = _layout().validators;
        uint256 count = offset < all.length ? Math.min(limit, all.length - offset) : 0;
        validators = new Validator[](count);
        for (uint256 i; i < count; ++i) {
            validators[i] = all[offset + i];
        }
    }

    /// @inheritdoc PoolReports
    function _checkValidatorUpdates(OracleReport calldata r) internal view override {
        ValidatorLogic.checkUpdates(_layout(), r);
    }

    /// @inheritdoc PoolReports
    function _applyValidatorUpdates(OracleReport calldata r) internal override {
        ValidatorLogic.applyUpdates(_layout(), r);
    }

    function _onlyOperator() internal view {
        if (msg.sender != _layout().operator) revert Unauthorized(msg.sender);
    }

    /// @dev Deposits and staking stop while paused and while a report is held (spec 5.5, 12.1).
    function _requireStakingOpen() private view {
        Layout storage l = _layout();
        if (_areDepositsPaused()) revert DepositsPaused();
        if (l.heldReportHash != bytes32(0)) revert ReportIsHeld(l.heldRefSlot);
    }

    /// @dev Only the excess over pending withdrawals and the buffer target may leave the buffer
    ///      (spec 6.2; reserved CMU is already outside the buffer, plan A6).
    function _requireBuffer(uint256 spent) private view {
        Layout storage l = _layout();
        uint256 available = _bufferedAssets();
        uint256 target = Math.mulDiv(_totalAssets(), l.params.bufferTargetBps, PoolConstants.BPS);
        uint256 needed = spent + l.pendingWithdrawalAssets + target;
        if (available < needed) revert InsufficientBuffer(available, needed);
    }
}
