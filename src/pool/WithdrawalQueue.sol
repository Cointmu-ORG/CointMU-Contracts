// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title WithdrawalQueue
/// @notice FIFO finalization of withdrawal requests in a report (spec 5.3, 6).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL. It
///      has no storage of its own: every state change goes through the pool's ERC-7201
///      `Layout`, passed by reference. Its share math must match PoolShares exactly.
library WithdrawalQueue {
    /// @notice Finalizes pending requests in id order, up to `upToId` and at most
    ///         MAX_FINALIZATIONS_PER_REPORT of them, while the buffer covers each one. A ticket
    ///         gets min(value at request, value now). Burning shares worth at least the
    ///         reserved assets never lowers the share price. Does nothing while a loss is
    ///         unresolved (spec 5.5): only a continuation can get here then, at the old price.
    /// @param totalAssets The pool's totalAssets before the first finalization.
    function finalizeUpTo(StakingPoolStorage.Layout storage l, uint256 upToId, uint256 totalAssets) external {
        if (l.lossSeriesRefSlot != 0) return;
        uint256 first = l.lastFinalizedRequestId + 1;
        uint256 last = Math.min(upToId, l.nextRequestId - 1);
        last = Math.min(last, first + PoolConstants.MAX_FINALIZATIONS_PER_REPORT - 1);
        for (uint256 id = first; id <= last; ++id) {
            IStakingPool.WithdrawalRequest storage r = l.requests[id];
            // PoolShares._toAssets and _bufferedAssets, with totalAssets kept current below.
            uint256 value = Math.mulDiv(r.shares, totalAssets + 1, l.totalShares + PoolConstants.VIRTUAL_SHARES);
            uint256 assets = Math.min(r.maxAssets, value);
            if (l.accountedBalance - l.reservedAssets < assets) break;

            l.escrowedShares[r.owner] -= r.shares;
            l.totalShares -= r.shares;
            l.reservedAssets += assets;
            totalAssets -= assets; // reserving moves the assets out of the buffer
            l.pendingWithdrawalAssets -= r.maxAssets;
            r.status = IStakingPool.WithdrawalStatus.Finalized;
            r.assets = assets;
            r.finalizedAt = uint64(block.timestamp);
            l.lastFinalizedRequestId = id;
            l.lastFinalizedCumulativeMaxAssets = r.cumulativeMaxAssets;
            emit IStakingPool.WithdrawalFinalized(id, r.owner, assets);
        }
    }
}
