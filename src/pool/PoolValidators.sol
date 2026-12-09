// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {DepositData, IDepositContract} from "./DepositData.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolReports} from "./PoolReports.sol";

/// @title PoolValidators
/// @notice Validator keys and beacon deposits (spec 10): add, remove, 1 CMU pre-deposit, stake to
///         32 CMU after the oracle confirms the credentials, and the status changes reports carry.
abstract contract PoolValidators is PoolReports {
    /// @dev CMU a Confirmed validator still needs to reach 32 CMU.
    uint64 private constant STAKE_TOP_UP_GWEI = PoolConstants.STAKE_PER_VALIDATOR_GWEI - PoolConstants.PREDEPOSIT_GWEI;

    /// @inheritdoc IStakingPool
    function addValidators(bytes[] calldata pubkeys, bytes[] calldata signatures) external nonReentrant {
        _onlyOperator();
        Layout storage l = _layout();
        if (l.depositsPaused) revert DepositsPaused();
        uint256 count = pubkeys.length;
        if (count == 0) revert ZeroAmount();
        if (signatures.length != count) revert InvalidKeyData(Math.min(count, signatures.length));
        uint256 limit = l.params.vettedKeyLimit;
        if (l.validators.length + count > limit) revert VettedKeyLimitExceeded(limit);
        for (uint256 i; i < count; ++i) {
            _addValidator(i, pubkeys[i], signatures[i]);
        }
    }

    /// @inheritdoc IStakingPool
    function removeValidators(uint256[] calldata validatorIds) external nonReentrant {
        _onlyOperator();
        for (uint256 i; i < validatorIds.length; ++i) {
            uint256 id = validatorIds[i];
            _requireStatus(id, ValidatorStatus.Registered);
            _setStatus(id, ValidatorStatus.Invalid);
            emit ValidatorInvalidated(id, _layout().validators[id].pubkey);
        }
    }

    /// @inheritdoc IStakingPool
    function predeposit(uint256[] calldata validatorIds) external nonReentrant {
        _onlyOperator();
        _requireStakingOpen();
        _requireBuffer(validatorIds.length * PoolConstants.PREDEPOSIT_GWEI * PoolConstants.WEI_PER_GWEI);
        for (uint256 i; i < validatorIds.length; ++i) {
            uint256 id = validatorIds[i];
            _requireStatus(id, ValidatorStatus.Registered);
            _setStatus(id, ValidatorStatus.Predeposited);
            _beaconDeposit(id, PoolConstants.PREDEPOSIT_GWEI, true);
        }
    }

    /// @inheritdoc IStakingPool
    function stake(uint256[] calldata validatorIds) external nonReentrant {
        _onlyOperator();
        _requireStakingOpen();
        _requireBuffer(validatorIds.length * STAKE_TOP_UP_GWEI * PoolConstants.WEI_PER_GWEI);
        for (uint256 i; i < validatorIds.length; ++i) {
            uint256 id = validatorIds[i];
            _requireStatus(id, ValidatorStatus.Confirmed);
            _setStatus(id, ValidatorStatus.Staked);
            _layout().stakedAt[id] = uint64(block.timestamp);
            _beaconDeposit(id, STAKE_TOP_UP_GWEI, false);
        }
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
        _checkList(r.confirmedValidatorIds, ValidatorStatus.Predeposited, ValidatorStatus.Predeposited);
        _checkList(r.invalidValidatorIds, ValidatorStatus.Predeposited, ValidatorStatus.Predeposited);
        _checkList(r.exitedValidatorIds, ValidatorStatus.Staked, ValidatorStatus.ExitRequested);
        _checkList(r.droppedExitValidatorIds, ValidatorStatus.ExitRequested, ValidatorStatus.ExitRequested);
        _checkDisjoint(r.confirmedValidatorIds, r.invalidValidatorIds);
        _checkDisjoint(r.exitedValidatorIds, r.droppedExitValidatorIds);

        Layout storage l = _layout();
        for (uint256 i; i < r.droppedExitValidatorIds.length; ++i) {
            uint256 id = r.droppedExitValidatorIds[i];
            if (block.timestamp < l.validators[id].updatedAt + l.params.exitRequestTimeout) {
                revert ReportOutOfBounds(
                    PoolConstants.CHECK_VALIDATOR_STATUS, id, uint256(ValidatorStatus.ExitRequested)
                );
            }
        }
    }

    /// @inheritdoc PoolReports
    function _applyValidatorUpdates(OracleReport calldata r) internal override {
        Validator[] storage all = _layout().validators;
        for (uint256 i; i < r.confirmedValidatorIds.length; ++i) {
            uint256 id = r.confirmedValidatorIds[i];
            _setStatus(id, ValidatorStatus.Confirmed);
            emit ValidatorConfirmed(id, all[id].pubkey);
        }
        for (uint256 i; i < r.invalidValidatorIds.length; ++i) {
            uint256 id = r.invalidValidatorIds[i];
            _setStatus(id, ValidatorStatus.Invalid);
            emit ValidatorInvalidated(id, all[id].pubkey);
        }
        for (uint256 i; i < r.exitedValidatorIds.length; ++i) {
            uint256 id = r.exitedValidatorIds[i];
            _setStatus(id, ValidatorStatus.Exited);
            emit ValidatorExited(id, all[id].pubkey);
        }
        for (uint256 i; i < r.droppedExitValidatorIds.length; ++i) {
            uint256 id = r.droppedExitValidatorIds[i];
            _setStatus(id, ValidatorStatus.Staked);
            emit ValidatorExitDropped(id, all[id].pubkey);
        }
    }

    function _onlyOperator() internal view {
        if (msg.sender != _layout().operator) revert Unauthorized(msg.sender);
    }

    function _requireStatus(uint256 id, ValidatorStatus expected) internal view {
        Validator[] storage all = _layout().validators;
        if (id >= all.length) revert UnknownValidator(id);
        ValidatorStatus status = all[id].status;
        if (status != expected) revert InvalidValidatorStatus(id, status);
    }

    /// @dev Changes a status, keeps the summary counters and stamps `updatedAt`.
    function _setStatus(uint256 id, ValidatorStatus status) internal {
        Layout storage l = _layout();
        Validator storage v = l.validators[id];
        ValidatorStatus old = v.status;
        if (old == ValidatorStatus.Staked) --l.stakedValidators;
        else if (old == ValidatorStatus.ExitRequested) --l.exitingValidators;
        else if (_isPending(old)) --l.pendingValidators;
        if (status == ValidatorStatus.Staked) ++l.stakedValidators;
        else if (status == ValidatorStatus.ExitRequested) ++l.exitingValidators;
        else if (_isPending(status)) ++l.pendingValidators;
        v.status = status;
        v.updatedAt = uint64(block.timestamp);
    }

    function _addValidator(uint256 index, bytes calldata pubkey, bytes calldata signature) private {
        if (pubkey.length != PoolConstants.PUBKEY_LENGTH || signature.length != PoolConstants.SIGNATURE_LENGTH) {
            revert InvalidKeyData(index);
        }
        Layout storage l = _layout();
        bytes32 pubkeyHash = keccak256(pubkey);
        if (l.isPubkeyUsed[pubkeyHash]) revert DuplicatePubkey(pubkey);
        l.isPubkeyUsed[pubkeyHash] = true;

        uint256 id = l.validators.length;
        l.validators
            .push(
                Validator({
                    pubkey: pubkey,
                    status: ValidatorStatus.Registered,
                    depositedGwei: 0,
                    updatedAt: uint64(block.timestamp)
                })
            );
        l.signatures[id] = signature;
        ++l.pendingValidators;
        emit ValidatorAdded(id, pubkey);
    }

    /// @dev Deposits and staking stop while paused and while a report is held (spec 5.5, 12.1).
    function _requireStakingOpen() private view {
        Layout storage l = _layout();
        if (l.depositsPaused) revert DepositsPaused();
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

    /// @dev Sends `amountGwei` to the deposit contract with credentials and root built here.
    function _beaconDeposit(uint256 id, uint64 amountGwei, bool isPredeposit) private {
        Layout storage l = _layout();
        Validator storage v = l.validators[id];
        uint256 value = uint256(amountGwei) * PoolConstants.WEI_PER_GWEI;
        l.accountedBalance -= value;
        l.totalDepositedGwei += amountGwei;
        v.depositedGwei += amountGwei;

        bytes memory pubkey = v.pubkey;
        bytes memory signature = l.signatures[id];
        bytes32 credentials = DepositData.credentials(address(this));
        bytes32 root = DepositData.dataRoot(pubkey, credentials, signature, amountGwei);
        emit ValidatorDeposited(id, pubkey, amountGwei, isPredeposit);
        IDepositContract(PoolConstants.DEPOSIT_CONTRACT).deposit{value: value}(
            pubkey, abi.encodePacked(credentials), signature, root
        );
    }

    /// @dev Ids strictly increasing (so no duplicates), each known and in an allowed status.
    function _checkList(uint256[] calldata ids, ValidatorStatus allowed, ValidatorStatus alsoAllowed) private view {
        Validator[] storage all = _layout().validators;
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            if (i > 0 && id <= ids[i - 1]) {
                revert ReportOutOfBounds(PoolConstants.CHECK_VALIDATOR_ORDER, id, ids[i - 1]);
            }
            if (id >= all.length) revert UnknownValidator(id);
            ValidatorStatus status = all[id].status;
            if (status != allowed && status != alsoAllowed) {
                revert ReportOutOfBounds(PoolConstants.CHECK_VALIDATOR_STATUS, id, uint256(status));
            }
        }
    }

    /// @dev Two sorted lists must not share an id: one validator cannot take two transitions.
    function _checkDisjoint(uint256[] calldata a, uint256[] calldata b) private view {
        uint256 i;
        uint256 j;
        while (i < a.length && j < b.length) {
            if (a[i] == b[j]) {
                revert ReportOutOfBounds(
                    PoolConstants.CHECK_VALIDATOR_STATUS, a[i], uint256(_layout().validators[a[i]].status)
                );
            }
            if (a[i] < b[j]) ++i;
            else ++j;
        }
    }

    function _isPending(ValidatorStatus status) private pure returns (bool) {
        return status == ValidatorStatus.Registered || status == ValidatorStatus.Predeposited
            || status == ValidatorStatus.Confirmed;
    }
}
