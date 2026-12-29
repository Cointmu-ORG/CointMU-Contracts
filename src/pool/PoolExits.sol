// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {ExitLogic} from "./ExitLogic.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolValidators} from "./PoolValidators.sol";
import {ValidatorLogic} from "./ValidatorLogic.sol";

/// @title PoolExits
/// @notice Validator exits through EIP-7002 (spec 7): operator or owner exits and partial
///         withdrawals, and the permissionless forced exit when the withdrawal queue starves.
/// @dev The caller always pays the fee from msg.value (spec 7.1); the excess is refunded last,
///      under the lock. msg.value never enters `accountedBalance`.
abstract contract PoolExits is PoolValidators {
    uint256 private constant STAKE_WEI = uint256(PoolConstants.STAKE_PER_VALIDATOR_GWEI) * PoolConstants.WEI_PER_GWEI;
    /// @dev `ExitRequestFailed` id when the fee read itself fails (no request was made).
    uint256 private constant FEE_READ_FAILED = type(uint256).max;
    /// @dev EIP-7002 returns the fee as one 32-byte word.
    uint256 private constant FEE_RESPONSE_LENGTH = 32;

    /// @inheritdoc IStakingPool
    function requestValidatorExits(uint256[] calldata validatorIds, uint256 maxFeePerRequest)
        external
        payable
        nonReentrant
    {
        _onlyOperatorOrOwner();
        uint256 fee = _feeWithin(maxFeePerRequest, validatorIds.length);
        ExitLogic.requestExits(_layout(), validatorIds, fee, false, GENESIS_TIME, SECONDS_PER_SLOT);
        _refundExcess(fee * validatorIds.length);
    }

    /// @inheritdoc IStakingPool
    function requestPartialWithdrawal(uint256 validatorId, uint64 amountGwei, uint256 maxFee)
        external
        payable
        nonReentrant
    {
        _onlyOperatorOrOwner();
        if (amountGwei == 0) revert ZeroAmount();
        // Electra ignores a full exit while a partial is pending: no partials while exits are needed.
        uint256 shortfall = _queueShortfall();
        if (shortfall > 0) revert WithdrawalQueueUncovered(shortfall);
        uint256 fee = _feeWithin(maxFee, 1);
        _layout().exitClocks[validatorId].lastPartialSlot = _currentSlot();
        ExitLogic.requestPartialWithdrawal(_layout(), validatorId, amountGwei, fee);
        _refundExcess(fee);
    }

    /// @inheritdoc IStakingPool
    function triggerForcedExits(uint256 maxValidators, uint256 maxFeePerRequest) external payable nonReentrant {
        uint256 count = Math.min(maxValidators, _forcedExitCount());
        if (count == 0) revert ForcedExitNotAllowed(_forcedExitEligibleAt());
        (uint256[] memory ids, uint64 nextEligibleAt) =
            ExitLogic.selectForcedExits(_layout(), count, GENESIS_TIME, SECONDS_PER_SLOT);
        if (ids.length == 0) revert ForcedExitNotAllowed(nextEligibleAt);
        uint256 fee = _feeWithin(maxFeePerRequest, ids.length);
        ExitLogic.requestExits(_layout(), ids, fee, true, GENESIS_TIME, SECONDS_PER_SLOT);
        _refundExcess(fee * ids.length);
    }

    /// @inheritdoc IStakingPool
    function depositAndStake(uint256[] calldata validatorIds) external payable nonReentrant returns (uint256 shares) {
        uint256 required = validatorIds.length * STAKE_TOP_UP_GWEI * PoolConstants.WEI_PER_GWEI;
        if (msg.value != required) revert WrongStakeValue(required, msg.value);
        if (_queueShortfall() == 0) revert WithdrawalQueueCovered();
        shares = _deposit();
        ValidatorLogic.stake(_layout(), validatorIds, STAKE_TOP_UP_GWEI, DEPOSIT_CONTRACT);
    }

    /// @inheritdoc IStakingPool
    function exitRequestFee() external view returns (uint256) {
        return _exitFee();
    }

    /// @inheritdoc IStakingPool
    function forcedExitEligibleAt() external view returns (uint64) {
        return _forcedExitEligibleAt();
    }

    /// @inheritdoc IStakingPool
    function forcedExitDelay() external view returns (uint64) {
        return _layout().params.forcedExitDelay;
    }

    /// @inheritdoc IStakingPool
    function forcedExitCount() external view returns (uint256) {
        return _forcedExitCount();
    }

    function _onlyOperatorOrOwner() private view {
        Layout storage l = _layout();
        if (msg.sender != l.operator && msg.sender != l.owner) revert Unauthorized(msg.sender);
    }

    /// @dev Current fee, checked against the caller's ceiling and msg.value for `count` requests.
    function _feeWithin(uint256 maxFee, uint256 count) private view returns (uint256 fee) {
        fee = _exitFee();
        if (fee > maxFee) revert ExitFeeAboveLimit(fee, maxFee);
        uint256 required = fee * count;
        if (msg.value < required) revert InsufficientFeeValue(required, msg.value);
    }

    function _refundExcess(uint256 spent) private {
        uint256 excess = msg.value - spent;
        if (excess > 0) _sendToCaller(excess);
    }

    /// @dev EIP-7002 fee read: a call with empty calldata (spec 7).
    function _exitFee() private view returns (uint256) {
        (bool isOk, bytes memory data) = PoolConstants.WITHDRAWAL_REQUESTS.staticcall("");
        if (!isOk || data.length != FEE_RESPONSE_LENGTH) revert ExitRequestFailed(FEE_READ_FAILED);
        return abi.decode(data, (uint256));
    }

    /// @dev Request time of the oldest pending request plus `forcedExitDelay`; 0 if none pending.
    function _forcedExitEligibleAt() private view returns (uint64) {
        Layout storage l = _layout();
        uint256 oldest = l.lastFinalizedRequestId + 1;
        if (oldest >= l.nextRequestId) return 0;
        return l.requests[oldest].requestedAt + l.params.forcedExitDelay;
    }

    /// @dev ceil((pending - buffered - exiting × 32 CMU) / 32 CMU) once eligible (spec 7.1 rule 4).
    function _forcedExitCount() private view returns (uint256) {
        uint64 eligibleAt = _forcedExitEligibleAt();
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (eligibleAt == 0 || block.timestamp < eligibleAt) return 0;
        return Math.ceilDiv(_queueShortfall(), STAKE_WEI);
    }

    /// @dev Pending withdrawals not covered by the buffer and exits in flight (32 CMU each).
    function _queueShortfall() private view returns (uint256) {
        Layout storage l = _layout();
        uint256 covered = _bufferedAssets() + uint256(l.exitingValidators) * STAKE_WEI;
        uint256 pending = l.pendingWithdrawalAssets;
        return covered >= pending ? 0 : pending - covered;
    }
}
