// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {ReportMath} from "./ReportMath.sol";
import {StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title SharePrice
/// @notice The price of a share (spec 4.2). A pending ticket gets at most its `maxAssets`, so what
///         it cannot get belongs to the free shares already. The price is therefore the higher of
///         assets / shares and (assets - tickets) / (shares - escrowed shares). The second one
///         counts tickets in full, so the price never promises more than the pool has.
/// @dev Internal functions only: they are inlined into the pool and its libraries.
library SharePrice {
    using SafeCast for uint256;

    /// @dev The figures the price depends on, in memory so a batch updates storage once.
    struct Totals {
        uint256 assets;
        uint256 shares;
        uint256 escrowed;
        uint256 pending;
    }

    /// @notice Pool value in wei, without finalized tickets and unrecognised value (spec 5.2).
    function totalAssets(StakingPoolStorage.Layout storage l) internal view returns (uint256) {
        uint256 clGwei = uint256(l.clBalanceGwei) + l.totalDepositedGwei - l.clProcessedDepositsGwei;
        return l.accountedBalance - l.reservedAssets + clGwei * PoolConstants.WEI_PER_GWEI - l.unrecognisedAssets;
    }

    function load(StakingPoolStorage.Layout storage l) internal view returns (Totals memory) {
        return Totals(totalAssets(l), l.totalShares, l.totalEscrowedShares, l.pendingWithdrawalAssets);
    }

    /// @notice The price as a fraction, with the virtual offsets: `assets / shares`.
    function quote(Totals memory t) internal pure returns (uint256 assets, uint256 shares) {
        (assets, shares) = (t.assets + 1, t.shares + PoolConstants.VIRTUAL_SHARES);
        if (t.pending > t.assets) return (assets, shares);
        uint256 freeAssets = assets - t.pending;
        uint256 freeShares = shares - t.escrowed;
        if (freeAssets * shares > assets * freeShares) return (freeAssets, freeShares);
    }

    /// @notice True if the price covers the `maxAssets` of every pending ticket. If not, a loss is
    ///         shared with tickets, and `quote` can be below what free shares are worth: it does not
    ///         see that some tickets are capped lower than others.
    function coversTickets(StakingPoolStorage.Layout storage l, Totals memory t) internal view returns (bool) {
        if (t.pending == 0) return true;
        uint256 highest = Math.max(l.highTicketPrice, l.nextHighTicketPrice);
        return priceCeil(t) >= highest - highest / PoolConstants.PRICE_ROUNDING;
    }

    /// @notice Records the price of a new ticket, for `coversTickets`.
    function addTicketPrice(StakingPoolStorage.Layout storage l, uint256 id, uint256 shares, uint256 maxAssets)
        internal
    {
        uint256 price = Math.mulDiv(maxAssets, PoolConstants.PRICE_LIMIT_SCALE, shares);
        if (price >= l.highTicketPrice) {
            (l.highTicketPrice, l.highTicketId, l.nextHighTicketPrice) = (price, id, 0);
        } else if (price > l.nextHighTicketPrice) {
            l.nextHighTicketPrice = price;
        }
    }

    /// @notice Forgets the highest ticket price once the ticket that set it is finalized.
    /// @dev Two values stand for the whole queue: the next one may belong to a ticket that is already
    ///      finalized, which can keep deposits closed for longer, never open too early.
    function dropTicketPrices(StakingPoolStorage.Layout storage l) internal {
        if (l.lastFinalizedRequestId < l.highTicketId) return;
        uint256 last = l.nextRequestId - 1;
        uint256 next = l.lastFinalizedRequestId == last ? 0 : l.nextHighTicketPrice; // 0 = the queue is empty
        (l.highTicketPrice, l.highTicketId, l.nextHighTicketPrice) = (next, last, 0);
    }

    /// @notice shares × price, rounded down.
    function toAssets(Totals memory t, uint256 shares) internal pure returns (uint256) {
        (uint256 priceAssets, uint256 priceShares) = quote(t);
        return Math.mulDiv(shares, priceAssets, priceShares);
    }

    /// @notice assets / price, rounded down.
    function toShares(Totals memory t, uint256 assets) internal pure returns (uint256) {
        (uint256 priceAssets, uint256 priceShares) = quote(t);
        return Math.mulDiv(assets, priceShares, priceAssets);
    }

    /// @notice Largest rise a report may recognise after `elapsed` seconds (spec 5.5). `passed` is its
    ///         `elReceivedWei`.
    /// @dev While tickets wait, the bound is a share of the free shares' value, or of the stake if
    ///      that is more: the stake of tickets that wait for validators still earns. CMU that only
    ///      waits in the buffer earns nothing. Counting it would let one large ticket lift the price
    ///      of the other shares.
    function maxRise(StakingPoolStorage.Layout storage l, uint256 elapsed, uint256 passed)
        internal
        view
        returns (uint256)
    {
        Totals memory t = load(l);
        uint256 base = t.assets;
        if (t.pending != 0) base = Math.min(base, Math.max(_freeAssets(t), _pricedStake(l, passed)));
        return ReportMath.maxRise(base, l.params.maxRewardAprBps, elapsed, l.params.maxReportGap);
    }

    /// @notice Largest part of a rise that pays commission: what the validators can earn. A large
    ///         deposit that leaves soon raises `maxRise`, but earns nothing for the pool.
    function maxEarned(StakingPoolStorage.Layout storage l, uint256 elapsed) internal view returns (uint256) {
        return ReportMath.maxRise(_stake(l), l.params.maxRewardAprBps, elapsed, l.params.maxReportGap);
    }

    /// @notice Sets the highest price until the next value report: the price now plus `rise` for the
    ///         free shares. `elapsed` is the time that `rise` was worked out for.
    function setLimit(StakingPoolStorage.Layout storage l, uint256 rise, uint256 elapsed, uint256 passed) internal {
        Totals memory t = load(l);
        l.priceLimitBase = priceCeil(t);
        uint256 stake = _stake(l);
        l.priceLimitRise =
            ReportMath.maxRise(_pricedStake(l, passed), l.params.maxRewardAprBps, elapsed, l.params.maxReportGap);
        l.stakeCap = stake + maxEarned(l, elapsed);
        l.priceStakeCap = Math.min(stake, l.priceStakeCap) + l.priceLimitRise;
        uint256 limit = l.priceLimitBase + _perFreeShare(t, rise);
        // While tickets share a loss the quote is too low (see coversTickets), and finalizing them corrects it.
        l.priceLimit = coversTickets(l, t) ? limit : Math.max(limit, l.priceLimit);
    }

    /// @notice Raises the limit after a request: the shares that left take no part in the rise that
    ///         the last value report allowed. Without this, a large deposit that leaves again would
    ///         keep the rewards of the others out of the price.
    /// @dev Only the rise that the stake can earn counts, as it was at that report.
    function raiseLimit(StakingPoolStorage.Layout storage l) internal {
        Totals memory t = load(l);
        l.priceLimit = Math.max(l.priceLimit, l.priceLimitBase + _perFreeShare(t, l.priceLimitRise));
    }

    /// @notice Moves value above the price limit to `unrecognisedAssets`. Without this, value that
    ///         large tickets give up could lift the price of the other shares without a bound.
    function enforceLimit(StakingPoolStorage.Layout storage l) internal {
        (uint256 priceAssets, uint256 priceShares) = quote(load(l));
        uint256 allowed = Math.mulDiv(l.priceLimit, priceShares, PoolConstants.PRICE_LIMIT_SCALE, Math.Rounding.Ceil);
        if (priceAssets <= allowed) return;
        l.unrecognisedAssets += (priceAssets - allowed).toUint192();
        l.chargedUnrecognised += priceAssets - allowed;
    }

    /// @notice The price in 1e-36 wei per share, rounded up.
    function priceCeil(Totals memory t) internal pure returns (uint256) {
        (uint256 priceAssets, uint256 priceShares) = quote(t);
        return Math.mulDiv(priceAssets, PoolConstants.PRICE_LIMIT_SCALE, priceShares, Math.Rounding.Ceil);
    }

    function _perFreeShare(Totals memory t, uint256 assets) private pure returns (uint256) {
        uint256 freeShares = t.shares - t.escrowed + PoolConstants.VIRTUAL_SHARES;
        return Math.mulDiv(assets, PoolConstants.PRICE_LIMIT_SCALE, freeShares, Math.Rounding.Ceil);
    }

    /// @dev What the validators hold, also the part that is not in the price yet. `stakeCap` leaves out a
    ///      rise that only a large deposit in the buffer made possible. The validator counts play no
    ///      part: they come from the oracle's lists.
    function _stake(StakingPoolStorage.Layout storage l) private view returns (uint256) {
        uint256 value =
            (uint256(l.clBalanceGwei) + l.totalDepositedGwei - l.clProcessedDepositsGwei) * PoolConstants.WEI_PER_GWEI;
        return Math.min(value, l.stakeCap);
    }

    /// @dev Stake that can lift the price. CMU that arrived but that no report has passed on may come from an
    ///      exit, so it does not count. `passed` is the `elReceivedWei` of this report.
    function _pricedStake(StakingPoolStorage.Layout storage l, uint256 passed) private view returns (uint256) {
        uint256 leftOut = address(this).balance - l.accountedBalance - passed;
        return Math.min(_stake(l), Math.saturatingSub(l.priceStakeCap, leftOut));
    }

    function _freeAssets(Totals memory t) private pure returns (uint256) {
        uint256 afterTickets = t.assets > t.pending ? t.assets - t.pending : 0;
        return Math.max(afterTickets, Math.mulDiv(t.assets, t.shares - t.escrowed, t.shares));
    }
}
