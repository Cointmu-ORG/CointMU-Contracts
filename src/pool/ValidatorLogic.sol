// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {DepositData, IDepositContract} from "./DepositData.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {ExitClock, StakingPoolStorage} from "./StakingPoolStorage.sol";
import {ValidatorState} from "./ValidatorState.sol";

/// @title ValidatorLogic
/// @notice Validator keys, beacon deposits and the validator part of oracle reports (spec 10).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL, so
///      it runs on the pool's storage and balance. It has no storage of its own: every state
///      change goes through the pool's ERC-7201 `Layout`, passed by reference. Solidity's call
///      protection makes a direct CALL to a state-changing function revert. Access control and
///      pause checks stay in the pool (PoolValidators).
library ValidatorLogic {
    using ValidatorState for StakingPoolStorage.Layout;

    /// @notice Stores new keys (spec 10.1), in the slots of removed ones first. The caller checked
    ///         role and pause.
    function addValidators(StakingPoolStorage.Layout storage l, bytes[] calldata pubkeys, bytes[] calldata signatures)
        external
    {
        uint256 count = pubkeys.length;
        if (count == 0) revert IStakingPool.ZeroAmount();
        if (signatures.length != count) revert IStakingPool.InvalidKeyData(Math.min(count, signatures.length));
        // Exited keys do not count, so deposits and exits cannot use the limit up. Keys that lost
        // their pre-deposit do (D8). The slot count bounds the scans over all ids.
        uint256 limit = l.params.vettedKeyLimit;
        uint256 usedSlots = l.validators.length - l.freeValidatorIds.length + count;
        if (usedSlots - l.exitedValidators > limit) revert IStakingPool.VettedKeyLimitExceeded(limit);
        if (usedSlots > PoolConstants.MAX_VETTED_KEY_LIMIT) {
            revert IStakingPool.VettedKeyLimitExceeded(PoolConstants.MAX_VETTED_KEY_LIMIT);
        }
        for (uint256 i; i < count; ++i) {
            _addValidator(l, i, pubkeys[i], signatures[i]);
        }
    }

    /// @notice Marks keys Invalid and frees their slots: Registered ones at any time, Exited ones
    ///         once EXITED_KEY_RETENTION has passed.
    function removeValidators(StakingPoolStorage.Layout storage l, uint256[] calldata validatorIds) external {
        for (uint256 i; i < validatorIds.length; ++i) {
            uint256 id = validatorIds[i];
            // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
            if (!_isRetiredKey(l, id)) l.requireStatus(id, IStakingPool.ValidatorStatus.Registered);
            l.setStatus(id, IStakingPool.ValidatorStatus.Invalid);
            l.validators[id].depositedGwei = 0; // a free slot has no deposit (see _checkList)
            l.freeValidatorIds.push(id);
            emit IStakingPool.ValidatorInvalidated(id, l.validators[id].pubkey);
        }
    }

    /// @notice Sends the 1 CMU pre-deposit for each Registered key. The caller checked the buffer.
    /// @param depositContract The pool's immutable, which a library cannot read itself.
    function predeposit(StakingPoolStorage.Layout storage l, uint256[] calldata validatorIds, address depositContract)
        external
    {
        for (uint256 i; i < validatorIds.length; ++i) {
            uint256 id = validatorIds[i];
            l.requireStatus(id, IStakingPool.ValidatorStatus.Registered);
            l.setStatus(id, IStakingPool.ValidatorStatus.Predeposited);
            _beaconDeposit(l, depositContract, id, PoolConstants.PREDEPOSIT_GWEI, true);
        }
    }

    /// @notice Tops each Confirmed key up to 32 CMU. The caller checked the buffer.
    /// @param depositContract The pool's immutable, which a library cannot read itself.
    function stake(
        StakingPoolStorage.Layout storage l,
        uint256[] calldata validatorIds,
        uint64 topUpGwei,
        address depositContract
    ) external {
        for (uint256 i; i < validatorIds.length; ++i) {
            uint256 id = validatorIds[i];
            l.requireStatus(id, IStakingPool.ValidatorStatus.Confirmed);
            l.setStatus(id, IStakingPool.ValidatorStatus.Staked);
            // A removed key can leave its clock behind in a reused slot.
            l.exitClocks[id] = ExitClock(uint64(block.timestamp), 0, 0);
            _beaconDeposit(l, depositContract, id, topUpGwei, false);
        }
    }

    /// @notice Rejects a report whose validator lists are unsorted, overlap, name unknown ids or
    ///         ids in a status the transition does not allow (plan Task 4 ruling).
    function checkUpdates(StakingPoolStorage.Layout storage l, IStakingPool.OracleReport calldata r) external view {
        uint256 count = r.confirmedValidatorIds.length + r.invalidValidatorIds.length + r.exitedValidatorIds.length
            + r.droppedExitValidatorIds.length;
        if (count > PoolConstants.MAX_VALIDATOR_UPDATES_PER_REPORT) {
            revert IStakingPool.ReportOutOfBounds(
                PoolConstants.CHECK_VALIDATOR_COUNT, count, PoolConstants.MAX_VALIDATOR_UPDATES_PER_REPORT
            );
        }
        _checkList(
            l, r.confirmedValidatorIds, IStakingPool.ValidatorStatus.Predeposited, IStakingPool.ValidatorStatus.Invalid
        );
        _checkList(
            l, r.invalidValidatorIds, IStakingPool.ValidatorStatus.Predeposited, IStakingPool.ValidatorStatus.Confirmed
        );
        _checkList(
            l, r.exitedValidatorIds, IStakingPool.ValidatorStatus.Staked, IStakingPool.ValidatorStatus.ExitRequested
        );
        _checkList(
            l,
            r.droppedExitValidatorIds,
            IStakingPool.ValidatorStatus.ExitRequested,
            IStakingPool.ValidatorStatus.Exited
        );
        _checkDisjoint(l, r.confirmedValidatorIds, r.invalidValidatorIds);
        _checkDisjoint(l, r.exitedValidatorIds, r.droppedExitValidatorIds);

        for (uint256 i; i < r.droppedExitValidatorIds.length; ++i) {
            uint256 id = r.droppedExitValidatorIds[i];
            // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
            if (block.timestamp < l.validators[id].updatedAt + l.params.exitRequestTimeout) {
                revert IStakingPool.ReportOutOfBounds(
                    PoolConstants.CHECK_VALIDATOR_STATUS, id, uint256(l.validators[id].status)
                );
            }
        }
    }

    /// @notice Applies the status changes of a checked report.
    function applyUpdates(StakingPoolStorage.Layout storage l, IStakingPool.OracleReport calldata r) external {
        IStakingPool.Validator[] storage all = l.validators;
        for (uint256 i; i < r.confirmedValidatorIds.length; ++i) {
            uint256 id = r.confirmedValidatorIds[i];
            l.setStatus(id, IStakingPool.ValidatorStatus.Confirmed);
            emit IStakingPool.ValidatorConfirmed(id, all[id].pubkey);
        }
        for (uint256 i; i < r.invalidValidatorIds.length; ++i) {
            uint256 id = r.invalidValidatorIds[i];
            l.setStatus(id, IStakingPool.ValidatorStatus.Invalid);
            emit IStakingPool.ValidatorInvalidated(id, all[id].pubkey);
        }
        for (uint256 i; i < r.exitedValidatorIds.length; ++i) {
            uint256 id = r.exitedValidatorIds[i];
            l.setStatus(id, IStakingPool.ValidatorStatus.Exited);
            emit IStakingPool.ValidatorExited(id, all[id].pubkey);
        }
        for (uint256 i; i < r.droppedExitValidatorIds.length; ++i) {
            uint256 id = r.droppedExitValidatorIds[i];
            // The beacon chain ignored this request, so forced exits pick validators with fewer drops first.
            if (all[id].status == IStakingPool.ValidatorStatus.ExitRequested) ++l.exitClocks[id].drops;
            l.setStatus(id, IStakingPool.ValidatorStatus.Staked);
            emit IStakingPool.ValidatorExitDropped(id, all[id].pubkey);
        }
    }

    /// @dev Exited so long ago that a report can no longer need to undo it.
    function _isRetiredKey(StakingPoolStorage.Layout storage l, uint256 id) private view returns (bool) {
        if (id >= l.validators.length) return false;
        IStakingPool.Validator storage v = l.validators[id];
        if (v.status != IStakingPool.ValidatorStatus.Exited) return false;
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        return block.timestamp >= v.updatedAt + PoolConstants.EXITED_KEY_RETENTION;
    }

    function _addValidator(
        StakingPoolStorage.Layout storage l,
        uint256 index,
        bytes calldata pubkey,
        bytes calldata signature
    ) private {
        if (pubkey.length != PoolConstants.PUBKEY_LENGTH || signature.length != PoolConstants.SIGNATURE_LENGTH) {
            revert IStakingPool.InvalidKeyData(index);
        }
        bytes32 pubkeyHash = keccak256(pubkey);
        if (l.isPubkeyUsed[pubkeyHash]) revert IStakingPool.DuplicatePubkey(pubkey);
        l.isPubkeyUsed[pubkeyHash] = true;

        IStakingPool.Validator memory v = IStakingPool.Validator({
            pubkey: pubkey,
            status: IStakingPool.ValidatorStatus.Registered,
            depositedGwei: 0,
            updatedAt: uint64(block.timestamp)
        });
        uint256 id = l.validators.length;
        uint256 free = l.freeValidatorIds.length;
        if (free == 0) {
            l.validators.push(v);
        } else {
            id = l.freeValidatorIds[free - 1];
            l.freeValidatorIds.pop();
            l.validators[id] = v;
        }
        l.signatures[id] = signature;
        ++l.pendingValidators;
        emit IStakingPool.ValidatorAdded(id, pubkey);
    }

    /// @dev Sends `amountGwei` to the deposit contract with credentials and root built here.
    // slither-disable-next-line arbitrary-send-eth (triaged in docs/static-analysis.md)
    function _beaconDeposit(
        StakingPoolStorage.Layout storage l,
        address depositContract,
        uint256 id,
        uint64 amountGwei,
        bool isPredeposit
    ) private {
        IStakingPool.Validator storage v = l.validators[id];
        uint256 value = uint256(amountGwei) * PoolConstants.WEI_PER_GWEI;
        l.accountedBalance -= value;
        l.totalDepositedGwei += amountGwei;
        l.stakeCap += value;
        l.priceStakeCap += value;
        v.depositedGwei += amountGwei;

        bytes memory pubkey = v.pubkey;
        bytes memory signature = l.signatures[id];
        bytes32 credentials = DepositData.credentials(address(this));
        bytes32 root = DepositData.dataRoot(pubkey, credentials, signature, amountGwei);
        emit IStakingPool.ValidatorDeposited(id, pubkey, amountGwei, isPredeposit);
        // slither-disable-next-line calls-loop (triaged in docs/static-analysis.md)
        IDepositContract(depositContract).deposit{value: value}(pubkey, abi.encodePacked(credentials), signature, root);
    }

    /// @dev Ids strictly increasing (so no duplicates), each known and in an allowed status.
    function _checkList(
        StakingPoolStorage.Layout storage l,
        uint256[] calldata ids,
        IStakingPool.ValidatorStatus allowed,
        IStakingPool.ValidatorStatus alsoAllowed
    ) private view {
        IStakingPool.Validator[] storage all = l.validators;
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            if (i > 0 && id <= ids[i - 1]) {
                revert IStakingPool.ReportOutOfBounds(PoolConstants.CHECK_VALIDATOR_ORDER, id, ids[i - 1]);
            }
            if (id >= all.length) revert IStakingPool.UnknownValidator(id);
            IStakingPool.ValidatorStatus status = all[id].status;
            // A key marked Invalid by mistake can still be confirmed, a removed one never: it got no
            // deposit and its slot may be reused.
            bool isRemoved = status == IStakingPool.ValidatorStatus.Invalid && all[id].depositedGwei == 0;
            if (isRemoved || (status != allowed && status != alsoAllowed)) {
                revert IStakingPool.ReportOutOfBounds(PoolConstants.CHECK_VALIDATOR_STATUS, id, uint256(status));
            }
        }
    }

    /// @dev Two sorted lists must not share an id: one validator cannot take two transitions.
    function _checkDisjoint(StakingPoolStorage.Layout storage l, uint256[] calldata a, uint256[] calldata b)
        private
        view
    {
        uint256 i = 0;
        uint256 j = 0;
        while (i < a.length && j < b.length) {
            if (a[i] == b[j]) {
                revert IStakingPool.ReportOutOfBounds(
                    PoolConstants.CHECK_VALIDATOR_STATUS, a[i], uint256(l.validators[a[i]].status)
                );
            }
            if (a[i] < b[j]) ++i;
            else ++j;
        }
    }
}
