// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {StakingPoolStorage} from "./StakingPoolStorage.sol";
import {ValidatorState} from "./ValidatorState.sol";

/// @title ExitLogic
/// @notice EIP-7002 exit and partial withdrawal requests, and the forced-exit selection (spec 7).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL, so
///      requests come from the pool (the withdrawal-credential address). It has no storage of
///      its own: every state change goes through the pool's ERC-7201 `Layout`, passed by
///      reference. Roles, fee limits and refunds stay in the pool (PoolExits).
library ExitLogic {
    using ValidatorState for StakingPoolStorage.Layout;

    /// @notice Requests a full exit for each id (Staked or ExitRequested), paying `fee` each.
    function requestExits(StakingPoolStorage.Layout storage l, uint256[] memory ids, uint256 fee, bool isForced)
        external
    {
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            if (id >= l.validators.length) revert IStakingPool.UnknownValidator(id);
            IStakingPool.ValidatorStatus status = l.validators[id].status;
            if (status != IStakingPool.ValidatorStatus.Staked && status != IStakingPool.ValidatorStatus.ExitRequested) {
                revert IStakingPool.InvalidValidatorStatus(id, status);
            }
            // Re-stamps updatedAt on a repeat request: EXIT_REQUEST_TIMEOUT counts from the last one.
            l.setStatus(id, IStakingPool.ValidatorStatus.ExitRequested);
            // slither-disable-next-line reentrancy-events (triaged in docs/static-analysis.md)
            emit IStakingPool.ValidatorExitRequested(id, l.validators[id].pubkey, isForced, fee);
            _request(l, id, 0, fee);
        }
    }

    /// @notice Requests a partial withdrawal of `amountGwei` from a Staked validator.
    function requestPartialWithdrawal(StakingPoolStorage.Layout storage l, uint256 id, uint64 amountGwei, uint256 fee)
        external
    {
        l.requireStatus(id, IStakingPool.ValidatorStatus.Staked);
        emit IStakingPool.PartialWithdrawalRequested(id, l.validators[id].pubkey, amountGwei, fee);
        _request(l, id, amountGwei, fee);
    }

    /// @notice Up to `count` Staked validators staked at least `minExitAge` ago, lowest ids first.
    /// @dev Linear scan (plan A11); the vetted key limit bounds it.
    function selectForcedExits(StakingPoolStorage.Layout storage l, uint256 count)
        external
        view
        returns (uint256[] memory ids)
    {
        ids = new uint256[](count);
        uint256 found;
        uint256 total = l.validators.length;
        uint256 minExitAge = l.params.minExitAge;
        for (uint256 id; id < total && found < count; ++id) {
            if (l.validators[id].status != IStakingPool.ValidatorStatus.Staked) continue;
            // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
            if (l.stakedAt[id] + minExitAge > block.timestamp) continue;
            ids[found] = id;
            ++found;
        }
        assembly ("memory-safe") {
            mstore(ids, found)
        }
    }

    /// @dev Calls EIP-7002 with `pubkey ++ uint64 amount (big-endian)` and exactly `fee`.
    function _request(StakingPoolStorage.Layout storage l, uint256 id, uint64 amountGwei, uint256 fee) private {
        bytes memory pubkey = l.validators[id].pubkey;
        // slither-disable-next-line calls-loop (triaged in docs/static-analysis.md)
        (bool isOk,) = PoolConstants.WITHDRAWAL_REQUESTS.call{value: fee}(abi.encodePacked(pubkey, amountGwei));
        if (!isOk) revert IStakingPool.ExitRequestFailed(id);
    }
}
