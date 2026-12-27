// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {ExitClock, StakingPoolStorage} from "./StakingPoolStorage.sol";
import {ValidatorState} from "./ValidatorState.sol";

/// @title ExitLogic
/// @notice EIP-7002 exit and partial withdrawal requests, and the forced-exit selection (spec 7).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL, so
///      requests come from the pool (the withdrawal-credential address). It has no storage of
///      its own: every state change goes through the pool's ERC-7201 `Layout`, passed by
///      reference. Roles, fee limits and refunds stay in the pool (PoolExits).
library ExitLogic {
    using ValidatorState for StakingPoolStorage.Layout;

    /// @notice Requests a full exit for each id (Staked, ExitRequested or Exited), paying `fee`
    ///         each. A Staked validator becomes ExitRequested, and so counts as 32 CMU on its way,
    ///         only if the beacon chain can act on the request now (spec 7.1 rule 9). An Exited one
    ///         keeps its status: the request matters only if a report listed it by mistake.
    function requestExits(
        StakingPoolStorage.Layout storage l,
        uint256[] memory ids,
        uint256 fee,
        bool isForced,
        uint64 genesisTime,
        uint64 secondsPerSlot
    ) external {
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            if (id >= l.validators.length) revert IStakingPool.UnknownValidator(id);
            IStakingPool.ValidatorStatus status = l.validators[id].status;
            if (
                status != IStakingPool.ValidatorStatus.Staked && status != IStakingPool.ValidatorStatus.ExitRequested
                    && status != IStakingPool.ValidatorStatus.Exited
            ) {
                revert IStakingPool.InvalidValidatorStatus(id, status);
            }
            // A repeat request keeps updatedAt: EXIT_REQUEST_TIMEOUT counts from the first one, so a
            // new request cannot make a report that lists the exit as dropped revert.
            uint256 readyAt = _exitReadyAt(l, id, genesisTime, secondsPerSlot);
            // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
            if (status == IStakingPool.ValidatorStatus.Staked && readyAt <= block.timestamp) {
                l.setStatus(id, IStakingPool.ValidatorStatus.ExitRequested);
            }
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

    /// @notice Up to `count` Staked validators the beacon chain would exit now, lowest ids first:
    ///         staked at least `minExitAge` ago and without a partial withdrawal requested in the
    ///         last PARTIAL_EXIT_COOLDOWN_SLOTS (spec 7.1 rules 5 and 8).
    /// @return ids The selected validators.
    /// @return nextEligibleAt When none is found: the earliest time a skipped Staked validator
    ///         becomes selectable (Unix seconds); 0 if there is no Staked validator.
    /// @dev Linear scan (plan A11); the vetted key limit bounds it (MAX_VETTED_KEY_LIMIT).
    function selectForcedExits(
        StakingPoolStorage.Layout storage l,
        uint256 count,
        uint64 genesisTime,
        uint64 secondsPerSlot
    ) external view returns (uint256[] memory ids, uint64 nextEligibleAt) {
        ids = new uint256[](count);
        uint256 found = 0;
        uint256 earliest = type(uint256).max;
        uint256 total = l.validators.length;
        for (uint256 id; id < total && found < count; ++id) {
            if (l.validators[id].status != IStakingPool.ValidatorStatus.Staked) continue;
            uint256 readyAt = _exitReadyAt(l, id, genesisTime, secondsPerSlot);
            // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
            if (readyAt > block.timestamp) {
                if (readyAt < earliest) earliest = readyAt;
                continue;
            }
            ids[found] = id;
            ++found;
        }
        assembly ("memory-safe") {
            mstore(ids, found)
        }
        if (found == 0 && earliest != type(uint256).max) nextEligibleAt = uint64(earliest);
    }

    /// @dev The later of: stake time + `minExitAge`, and the end of the partial cooldown.
    function _exitReadyAt(StakingPoolStorage.Layout storage l, uint256 id, uint64 genesisTime, uint64 secondsPerSlot)
        private
        view
        returns (uint256 readyAt)
    {
        ExitClock memory clock = l.exitClocks[id];
        readyAt = uint256(clock.stakedAt) + l.params.minExitAge;
        uint256 lastPartialSlot = clock.lastPartialSlot;
        if (lastPartialSlot == 0) return readyAt;
        uint256 cooledAt =
            genesisTime + (lastPartialSlot + PoolConstants.PARTIAL_EXIT_COOLDOWN_SLOTS) * uint256(secondsPerSlot);
        if (cooledAt > readyAt) readyAt = cooledAt;
    }

    /// @dev Calls EIP-7002 with `pubkey ++ uint64 amount (big-endian)` and exactly `fee`.
    function _request(StakingPoolStorage.Layout storage l, uint256 id, uint64 amountGwei, uint256 fee) private {
        bytes memory pubkey = l.validators[id].pubkey;
        // slither-disable-next-line calls-loop (triaged in docs/static-analysis.md)
        (bool isOk,) = PoolConstants.WITHDRAWAL_REQUESTS.call{value: fee}(abi.encodePacked(pubkey, amountGwei));
        if (!isOk) revert IStakingPool.ExitRequestFailed(id);
    }
}
