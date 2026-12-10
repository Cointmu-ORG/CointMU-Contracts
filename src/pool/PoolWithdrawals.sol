// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolShares} from "./PoolShares.sol";

/// @title PoolWithdrawals
/// @notice Withdrawal queue (spec 6): request, FIFO finalization in reports, claim. A ticket's
///         value is min(value at request, value at finalization). Requests and claims are never
///         paused.
abstract contract PoolWithdrawals is PoolShares {
    /// @inheritdoc IStakingPool
    function requestWithdraw(uint256 shares) external nonReentrant returns (uint256 requestId) {
        if (shares == 0) revert ZeroAmount();
        Layout storage l = _layout();
        uint256 free = l.shares[msg.sender];
        if (free < shares) revert InsufficientShares(free, shares);
        uint256 maxAssets = _toAssets(shares);
        if (maxAssets == 0) revert ZeroAmount();

        // Cost basis leaves with the same fraction as the shares (display only, rounded down).
        l.costBasis[msg.sender] -= Math.mulDiv(l.costBasis[msg.sender], shares, free);
        l.shares[msg.sender] = free - shares;
        l.escrowedShares[msg.sender] += shares;

        requestId = l.nextRequestId++;
        uint256 cumulative = l.cumulativeMaxAssets + maxAssets;
        l.cumulativeMaxAssets = cumulative;
        l.pendingWithdrawalAssets += maxAssets;
        l.requests[requestId] = WithdrawalRequest({
            owner: msg.sender,
            status: WithdrawalStatus.Pending,
            shares: shares,
            maxAssets: maxAssets,
            assets: 0,
            cumulativeMaxAssets: cumulative,
            requestedAt: uint64(block.timestamp),
            finalizedAt: 0
        });
        l.requestIdsOf[msg.sender].push(requestId);
        emit WithdrawalRequested(requestId, msg.sender, shares, maxAssets);
    }

    /// @inheritdoc IStakingPool
    function claim(uint256 requestId) external nonReentrant returns (uint256 assets) {
        Layout storage l = _layout();
        WithdrawalRequest storage r = l.requests[requestId];
        if (r.status == WithdrawalStatus.None) revert UnknownRequest(requestId);
        if (r.owner != msg.sender) revert NotRequestOwner(requestId, msg.sender);
        if (r.status != WithdrawalStatus.Finalized) revert InvalidRequestStatus(requestId, r.status);

        assets = r.assets;
        r.status = WithdrawalStatus.Claimed;
        l.reservedAssets -= assets;
        l.accountedBalance -= assets;
        emit WithdrawalClaimed(requestId, msg.sender, assets);
        _sendToCaller(assets);
    }

    /// @inheritdoc IStakingPool
    function getWithdrawalRequest(uint256 requestId) external view returns (WithdrawalRequest memory) {
        return _layout().requests[requestId];
    }

    /// @inheritdoc IStakingPool
    function withdrawalRequestIdsOf(address account, uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory requestIds, uint256 total)
    {
        if (limit > PoolConstants.MAX_PAGE_SIZE) revert PageLimitTooLarge(limit, PoolConstants.MAX_PAGE_SIZE);
        uint256[] storage ids = _layout().requestIdsOf[account];
        total = ids.length;
        uint256 count = offset < total ? Math.min(limit, total - offset) : 0;
        requestIds = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            requestIds[i] = ids[total - 1 - offset - i];
        }
    }

    /// @inheritdoc IStakingPool
    function lastFinalizedRequestId() external view returns (uint256) {
        return _layout().lastFinalizedRequestId;
    }

    /// @inheritdoc IStakingPool
    function lastFinalizedCumulativeMaxAssets() external view returns (uint256) {
        return _layout().lastFinalizedCumulativeMaxAssets;
    }

    /// @inheritdoc IStakingPool
    function nextRequestId() external view returns (uint256) {
        return _layout().nextRequestId;
    }

    /// @dev Finalizes pending requests in id order up to `upToId` while the buffer covers each
    ///      one. Burning shares worth at least the reserved assets never lowers the share price.
    function _finalizeUpTo(uint256 upToId) internal {
        Layout storage l = _layout();
        uint256 last = Math.min(upToId, l.nextRequestId - 1);
        for (uint256 id = l.lastFinalizedRequestId + 1; id <= last; ++id) {
            WithdrawalRequest storage r = l.requests[id];
            uint256 assets = Math.min(r.maxAssets, _toAssets(r.shares));
            if (_bufferedAssets() < assets) break;

            l.escrowedShares[r.owner] -= r.shares;
            l.totalShares -= r.shares;
            l.reservedAssets += assets;
            l.pendingWithdrawalAssets -= r.maxAssets;
            r.status = WithdrawalStatus.Finalized;
            r.assets = assets;
            r.finalizedAt = uint64(block.timestamp);
            l.lastFinalizedRequestId = id;
            l.lastFinalizedCumulativeMaxAssets = r.cumulativeMaxAssets;
            emit WithdrawalFinalized(id, r.owner, assets);
        }
    }

    /// @dev Sends CMU to the caller (a claimant or a fee payer's refund); a failed call reverts
    ///      the whole transaction.
    function _sendToCaller(uint256 amount) internal {
        // slither-disable-next-line arbitrary-send-eth (triaged in docs/static-analysis.md)
        (bool success,) = msg.sender.call{value: amount}("");
        if (!success) revert TransferFailed(msg.sender, amount);
    }
}
