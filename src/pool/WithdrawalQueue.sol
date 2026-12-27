// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {SharePrice} from "./SharePrice.sol";
import {CostBasis, StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title WithdrawalQueue
/// @notice Withdrawal requests and their FIFO finalization in a report (spec 5.3, 6).
/// @dev External library, linked into the pool implementation and reached by DELEGATECALL, so
///      `msg.sender` is the pool's. It has no storage of its own: every state change goes through
///      the pool's ERC-7201 `Layout`, passed by reference. The reentrancy lock stays in the pool.
library WithdrawalQueue {
    using SharePrice for SharePrice.Totals;

    /// @notice Queues `shares` of the caller. The ticket is worth at most their value now, and soon
    ///         after a deposit at most their cost basis (spec 6.1).
    function request(StakingPoolStorage.Layout storage l, uint256 shares) external returns (uint256 requestId) {
        if (shares == 0) revert IStakingPool.ZeroAmount();
        uint256 free = l.shares[msg.sender];
        if (free < shares) revert IStakingPool.InsufficientShares(free, shares);
        uint256 maxAssets = _takeValue(l, shares, free);

        l.shares[msg.sender] = free - shares;
        l.escrowedShares[msg.sender] += shares;
        l.totalEscrowedShares += shares;
        l.pendingWithdrawalAssets += maxAssets;
        uint256 cumulative = l.cumulativeMaxAssets + maxAssets;
        l.cumulativeMaxAssets = cumulative;
        requestId = l.nextRequestId++;
        l.requests[requestId] = IStakingPool.WithdrawalRequest({
            owner: msg.sender,
            status: IStakingPool.WithdrawalStatus.Pending,
            shares: shares,
            maxAssets: maxAssets,
            assets: 0,
            cumulativeMaxAssets: cumulative,
            requestedAt: uint64(block.timestamp),
            finalizedAt: 0
        });
        l.requestIdsOf[msg.sender].push(requestId);
        SharePrice.addTicketPrice(l, requestId, shares, maxAssets);
        // What an early leaver gives up lifts the price of the others, up to the limit.
        SharePrice.raiseLimit(l);
        SharePrice.enforceLimit(l);
        emit IStakingPool.WithdrawalRequested(requestId, msg.sender, shares, maxAssets);
    }

    /// @notice Finalizes pending requests in id order, up to `upToId` and at most
    ///         MAX_FINALIZATIONS_PER_REPORT of them. A ticket gets min(value at request, value
    ///         now), which never lowers the share price. The first one the buffer does not cover
    ///         gets what is there and stays pending for the rest, so CMU never lies idle. Does
    ///         nothing while a loss is unresolved (spec 5.5): only a continuation can get here
    ///         then, at the old price.
    function finalizeUpTo(StakingPoolStorage.Layout storage l, uint256 upToId) external {
        if (l.lossSeriesRefSlot != 0) return;
        uint256 id = l.lastFinalizedRequestId + 1;
        uint256 last = Math.min(upToId, l.nextRequestId - 1);
        last = Math.min(last, id + PoolConstants.MAX_FINALIZATIONS_PER_REPORT - 1);
        if (id > last) return;
        SharePrice.Totals memory t = SharePrice.load(l);
        uint256 buffered = l.accountedBalance - l.reservedAssets;
        uint256 left = buffered;
        for (; id <= last; ++id) {
            IStakingPool.WithdrawalRequest storage r = l.requests[id];
            uint256 assets = Math.min(r.maxAssets, t.toAssets(r.shares));
            if (left < assets) {
                left -= _payPart(l, t, r, id, left, assets);
                break;
            }
            left -= assets;
            _burn(l, t, r.owner, r.shares, assets, r.maxAssets);
            _finalize(l, r, id, assets);
        }
        l.reservedAssets += buffered - left; // moves the CMU out of the buffer
        (l.totalShares, l.totalEscrowedShares, l.pendingWithdrawalAssets) = (t.shares, t.escrowed, t.pending);
        SharePrice.dropTicketPrices(l);
        SharePrice.enforceLimit(l);
    }

    /// @notice Marks what the caller's ticket can pay out as claimed. A ticket paid in part stays
    ///         pending for the rest.
    function claim(StakingPoolStorage.Layout storage l, uint256 requestId) external returns (uint256 assets) {
        IStakingPool.WithdrawalRequest storage r = l.requests[requestId];
        IStakingPool.WithdrawalStatus status = r.status;
        if (status == IStakingPool.WithdrawalStatus.None) revert IStakingPool.UnknownRequest(requestId);
        if (r.owner != msg.sender) revert IStakingPool.NotRequestOwner(requestId, msg.sender);
        assets = r.assets;
        if (status == IStakingPool.WithdrawalStatus.Finalized) {
            r.status = IStakingPool.WithdrawalStatus.Claimed;
        } else {
            if (status == IStakingPool.WithdrawalStatus.Claimed || assets == 0) {
                revert IStakingPool.InvalidRequestStatus(requestId, status);
            }
            r.assets = 0;
        }
        l.reservedAssets -= assets;
        l.accountedBalance -= assets;
        emit IStakingPool.WithdrawalClaimed(requestId, msg.sender, assets);
    }

    /// @dev Value the ticket is capped at; takes the shares' part of the caller's cost basis.
    function _takeValue(StakingPoolStorage.Layout storage l, uint256 shares, uint256 free)
        private
        returns (uint256 maxAssets)
    {
        maxAssets = SharePrice.load(l).toAssets(shares);
        // Cost basis leaves with the same fraction as the shares, rounded down.
        CostBasis storage basis = l.costBasis[msg.sender];
        uint256 paidIn = Math.mulDiv(basis.assets, shares, free);
        // Leaving soon after a deposit pays no rewards (spec 6.1); they stay with the others.
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (block.timestamp < basis.lastDepositAt + PoolConstants.EARLY_EXIT_WINDOW) {
            uint256 windowPart = Math.mulDiv(basis.windowAssets, shares, free);
            basis.windowAssets -= windowPart;
            maxAssets = Math.min(maxAssets, Math.min(paidIn, windowPart));
        }
        if (maxAssets == 0) revert IStakingPool.ZeroAmount();
        // Commission shares have no cost basis: small payees must be able to redeem them.
        if (maxAssets < PoolConstants.MIN_WITHDRAWAL && shares != free && basis.assets != 0) {
            revert IStakingPool.WithdrawalTooSmall(maxAssets, PoolConstants.MIN_WITHDRAWAL);
        }
        basis.assets -= uint192(paidIn); // paidIn <= basis.assets, since shares <= free
    }

    /// @dev Pays `available` of a ticket worth `assets`; shares and `maxAssets` fall by the same part.
    function _payPart(
        StakingPoolStorage.Layout storage l,
        SharePrice.Totals memory t,
        IStakingPool.WithdrawalRequest storage r,
        uint256 id,
        uint256 available,
        uint256 assets
    ) private returns (uint256 paid) {
        if (available < PoolConstants.MIN_WITHDRAWAL) return 0;
        uint256 shares = Math.mulDiv(r.shares, available, assets);
        uint256 maxAssets = Math.mulDiv(r.maxAssets, available, assets);
        _burn(l, t, r.owner, shares, available, maxAssets);
        r.shares -= shares;
        r.maxAssets -= maxAssets;
        r.assets += available;
        l.lastFinalizedCumulativeMaxAssets += maxAssets;
        emit IStakingPool.WithdrawalPartlyFinalized(id, r.owner, available, r.maxAssets);
        return available;
    }

    /// @dev Burns escrowed shares for `assets`. The caller writes the totals back.
    function _burn(
        StakingPoolStorage.Layout storage l,
        SharePrice.Totals memory t,
        address owner,
        uint256 shares,
        uint256 assets,
        uint256 maxAssets
    ) private {
        l.escrowedShares[owner] -= shares;
        t.shares -= shares;
        t.escrowed -= shares;
        t.assets -= assets;
        t.pending -= maxAssets;
    }

    function _finalize(
        StakingPoolStorage.Layout storage l,
        IStakingPool.WithdrawalRequest storage r,
        uint256 id,
        uint256 assets
    ) private {
        r.status = IStakingPool.WithdrawalStatus.Finalized;
        r.assets += assets;
        r.finalizedAt = uint64(block.timestamp);
        l.lastFinalizedRequestId = id;
        l.lastFinalizedCumulativeMaxAssets = r.cumulativeMaxAssets;
        emit IStakingPool.WithdrawalFinalized(id, r.owner, assets);
    }
}
