// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title ValidatorState
/// @notice Validator status checks and changes shared by the pool and its external libraries.
///         Internal functions only: they are inlined where they are used.
library ValidatorState {
    /// @dev Reverts unless `id` exists and has status `expected`.
    function requireStatus(StakingPoolStorage.Layout storage l, uint256 id, IStakingPool.ValidatorStatus expected)
        internal
        view
    {
        if (id >= l.validators.length) revert IStakingPool.UnknownValidator(id);
        IStakingPool.ValidatorStatus status = l.validators[id].status;
        if (status != expected) revert IStakingPool.InvalidValidatorStatus(id, status);
    }

    /// @dev Changes a status, keeps the summary counters and stamps `updatedAt`.
    function setStatus(StakingPoolStorage.Layout storage l, uint256 id, IStakingPool.ValidatorStatus status) internal {
        IStakingPool.Validator storage v = l.validators[id];
        IStakingPool.ValidatorStatus old = v.status;
        if (old == IStakingPool.ValidatorStatus.Staked) --l.stakedValidators;
        else if (old == IStakingPool.ValidatorStatus.ExitRequested) --l.exitingValidators;
        else if (old == IStakingPool.ValidatorStatus.Exited) --l.exitedValidators;
        else if (_isPending(old)) --l.pendingValidators;
        if (status == IStakingPool.ValidatorStatus.Staked) ++l.stakedValidators;
        else if (status == IStakingPool.ValidatorStatus.ExitRequested) ++l.exitingValidators;
        else if (status == IStakingPool.ValidatorStatus.Exited) ++l.exitedValidators;
        else if (_isPending(status)) ++l.pendingValidators;
        v.status = status;
        v.updatedAt = uint64(block.timestamp);
    }

    function _isPending(IStakingPool.ValidatorStatus status) private pure returns (bool) {
        return status == IStakingPool.ValidatorStatus.Registered || status == IStakingPool.ValidatorStatus.Predeposited
            || status == IStakingPool.ValidatorStatus.Confirmed;
    }
}
