// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";

/// @dev Shared plumbing: the pool, its oracle, time and EL helpers.
abstract contract HandlerBase is CommonBase, StdCheats, StdUtils {
    uint64 internal constant GENESIS_TIME = 1_700_000_000;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint256 internal constant BPS = 10_000;

    PoolHarness public immutable pool;
    address internal immutable oracle;

    constructor(PoolHarness pool_, address oracle_) {
        pool = pool_;
        oracle = oracle_;
    }

    function _currentSlot() internal view returns (uint64) {
        return uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
    }

    /// @dev Unaccounted CMU on the pool (EL rewards, swept CL, donations).
    function _unaccounted() internal view returns (uint256) {
        return address(pool).balance - pool.exposed_accountedBalance();
    }

    function _submit(uint64 clBalanceGwei, uint256 elReceivedWei) internal returns (bool isApplied) {
        IStakingPool.OracleReport memory r;
        r.refSlot = _currentSlot();
        r.clBalanceGwei = clBalanceGwei;
        r.clProcessedDepositsGwei = pool.exposed_processedDepositsGwei();
        r.elReceivedWei = elReceivedWei;
        r.finalizeUpToRequestId = pool.nextRequestId() - 1;
        vm.prank(oracle);
        try pool.submitReport(r) {
            (bytes32 heldHash,,,) = pool.heldReport();
            isApplied = heldHash == bytes32(0);
        } catch {}
    }
}

/// @dev Random deposits, withdrawals, claims, staking, reports (rewards, losses, sweeps),
///      donations and time, with ghost sums for PoolInvariants.
contract PoolHandler is HandlerBase {
    address[] public actors;
    address public immutable recipient;

    uint256 public ghostDeposited;
    uint256 public ghostPaid;
    uint256 public ghostDonated;
    /// Upper bound of value that entered through reports: CL rises offered to the oracle.
    uint256 public ghostRewardsOffered;
    uint256 public ghostMaxHighWaterMark;
    bool public ghostClaimAboveTicket;
    /// maxAssets at the request; a part that is paid lowers the stored one.
    mapping(uint256 id => uint256) public ghostTicketMax;
    mapping(uint256 id => uint256) public ghostTicketPaid;
    bool public ghostCommissionBelowMark;
    bool public ghostHighWaterMarkDropped;
    bool public ghostPriceAboveMark;
    uint256 public appliedReports;
    uint256 public claims;
    uint256 public commissionMints;
    uint256 public cutRises;
    bool public ghostRiseAboveBound;
    bool public ghostRiseHeld;
    uint256 internal lastRefSlot;
    uint256 internal toppedUpGwei;

    constructor(PoolHarness pool_, address oracle_, address recipient_, address[] memory actors_)
        HandlerBase(pool_, oracle_)
    {
        recipient = recipient_;
        actors = actors_;
        ghostMaxHighWaterMark = pool_.highWaterMark();
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function deposit(uint256 actorSeed, uint256 amount) external {
        address actor = _actor(actorSeed);
        amount = bound(amount, 1 ether, 1000 ether);
        vm.deal(actor, actor.balance + amount);
        vm.prank(actor);
        try pool.deposit{value: amount}() {
            ghostDeposited += amount;
        } catch {}
    }

    function requestWithdraw(uint256 actorSeed, uint256 fractionBps) external {
        address actor = _actor(actorSeed);
        uint256 shares = (pool.sharesOf(actor) * bound(fractionBps, 1, BPS)) / BPS;
        if (shares == 0) return;
        vm.prank(actor);
        try pool.requestWithdraw(shares) returns (uint256 id) {
            ghostTicketMax[id] = pool.getWithdrawalRequest(id).maxAssets;
        } catch {}
    }

    function claim(uint256 actorSeed, uint256 indexSeed) external {
        address actor = _actor(actorSeed);
        (uint256[] memory ids,) = pool.withdrawalRequestIdsOf(actor, 0, 100);
        if (ids.length == 0) return;
        uint256 id = ids[indexSeed % ids.length];
        IStakingPool.WithdrawalRequest memory request = pool.getWithdrawalRequest(id);
        uint256 before = actor.balance;
        vm.prank(actor);
        try pool.claim(id) {
            uint256 paid = actor.balance - before;
            ghostPaid += paid;
            ++claims;
            ghostTicketPaid[id] += paid;
            if (ghostTicketPaid[id] > ghostTicketMax[id] || paid != request.assets) ghostClaimAboveTicket = true;
        } catch {}
    }

    /// @dev Stakes buffered CMU: it leaves the pool and appears as processed CL balance.
    function stake(uint256 amount) external {
        uint256 buffered = pool.exposed_bufferedAssets();
        amount = bound(amount, 0, buffered) / 1e9 * 1e9;
        if (amount == 0) return;
        pool.exposed_moveBufferToCl(amount);
        vm.deal(address(pool), address(pool).balance - amount);
    }

    /// @dev One frame: CL changes by −4…+4 bps (the daily rise bound is about 4 bps), or by
    ///      −6 % one time in 16 (a loss hold); part of CL is swept to EL.
    function report(uint256 changeSeed, uint256 sweepBps) external {
        vm.warp(block.timestamp + 1 days);
        uint256 cl = uint256(pool.exposed_clBalanceGwei());
        int256 changeBps = changeSeed % 16 == 0 ? -600 : int256(bound(changeSeed, 0, 8)) - 4;
        uint256 newCl = changeBps >= 0 ? cl + (cl * uint256(changeBps)) / BPS : cl - (cl * uint256(-changeBps)) / BPS;
        newCl += toppedUpGwei;
        toppedUpGwei = 0;
        if (newCl > cl) ghostRewardsOffered += (newCl - cl) * 1e9;
        uint256 sweptGwei = (newCl * bound(sweepBps, 0, BPS)) / BPS;
        newCl -= sweptGwei;
        vm.deal(address(pool), address(pool).balance + sweptGwei * 1e9);

        uint256 valueBefore = pool.totalAssets() + pool.exposed_reservedAssets();
        uint256 bound_ = _riseBound(pool.totalAssets());
        uint256 markBefore = pool.highWaterMark();
        uint256 recipientBefore = pool.sharesOf(recipient);
        bool isApplied = _submit(uint64(newCl), _unaccounted());
        // The -6 % loss is the only change here that may be held.
        if (!isApplied && changeBps >= 0) ghostRiseHeld = true;
        if (!isApplied) return;
        lastRefSlot = _currentSlot();
        ++appliedReports;
        if (pool.totalAssets() + pool.exposed_reservedAssets() > valueBefore + bound_) ghostRiseAboveBound = true;
        if (pool.poolSummary().unrecognisedAssets > 0) ++cutRises;
        if (pool.sharesOf(recipient) > recipientBefore) ++commissionMints;

        uint256 markAfter = pool.highWaterMark();
        if (markAfter < markBefore) ghostHighWaterMarkDropped = true;
        if (pool.exposed_sharePriceCeil() > markAfter) ghostPriceAboveMark = true;
        if (pool.sharesOf(recipient) > recipientBefore && pool.exposed_sharePriceCeil() < markBefore) {
            ghostCommissionBelowMark = true;
        }
        if (markAfter > ghostMaxHighWaterMark) ghostMaxHighWaterMark = markAfter;
    }

    /// @dev A stranger's beacon deposit to a pool validator; the next report shows it.
    function topUp(uint256 amountGwei) external {
        toppedUpGwei += bound(amountGwei, 1e9, 50e9);
    }

    /// @dev Default 15 % a year, for the time since the last applied report (spec 5.3), at most 7 days. Before
    ///      the first report the 7 days are the ceiling.
    function _riseBound(uint256 assets) internal view returns (uint256) {
        uint256 elapsed = lastRefSlot == 0 ? 7 days : (_currentSlot() - lastRefSlot) * SECONDS_PER_SLOT;
        if (elapsed > 7 days) elapsed = 7 days;
        return assets * 1500 * elapsed / (BPS * 365 days);
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 1, 10 ether);
        vm.deal(address(pool), address(pool).balance + amount);
        ghostDonated += amount;
    }

    function warp(uint256 secondsLater) external {
        vm.warp(block.timestamp + bound(secondsLater, 1, 3 days));
    }
}

/// @dev First-depositor (inflation) attack: the attacker deposits, donates, gets donations
///      recognised by reports and withdraws while a victim deposits. No other rewards exist, so
///      any attacker profit would come from the victim.
contract InflationHandler is HandlerBase {
    address public immutable attacker;
    address public immutable victim;

    uint256 public attackerDeposited;
    uint256 public attackerDonated;
    uint256 public attackerPaid;
    bool public ghostVictimShortchanged;

    constructor(PoolHarness pool_, address oracle_, address attacker_, address victim_) HandlerBase(pool_, oracle_) {
        attacker = attacker_;
        victim = victim_;
    }

    function attackerDeposit(uint256 amount) external {
        amount = bound(amount, 1 ether, 10_000 ether);
        vm.deal(attacker, attacker.balance + amount);
        vm.prank(attacker);
        try pool.deposit{value: amount}() {
            attackerDeposited += amount;
        } catch {}
    }

    function attackerDonate(uint256 amount) external {
        amount = bound(amount, 1, 10_000 ether);
        vm.deal(address(pool), address(pool).balance + amount);
        attackerDonated += amount;
    }

    function attackerWithdraw(uint256 fractionBps) external {
        uint256 shares = (pool.sharesOf(attacker) * bound(fractionBps, 1, BPS)) / BPS;
        if (shares == 0) return;
        vm.prank(attacker);
        try pool.requestWithdraw(shares) {} catch {}
    }

    function attackerClaimAll() external {
        (uint256[] memory ids,) = pool.withdrawalRequestIdsOf(attacker, 0, 100);
        for (uint256 i; i < ids.length; ++i) {
            uint256 before = attacker.balance;
            vm.prank(attacker);
            try pool.claim(ids[i]) {
                attackerPaid += attacker.balance - before;
            } catch {}
        }
    }

    /// @dev Recognises whatever was donated as EL rewards.
    function recogniseDonations() external {
        vm.warp(block.timestamp + 1 days);
        _submit(pool.exposed_clBalanceGwei(), _unaccounted());
    }

    /// @dev The victim's shares are worth at least deposit − 1 − one share's price, at once.
    function victimDeposit(uint256 amount) external {
        amount = bound(amount, 1 ether, 1000 ether);
        uint256 pricePerShareCeil = pool.convertToAssets(1) + 1;
        vm.deal(victim, victim.balance + amount);
        vm.prank(victim);
        try pool.deposit{value: amount}() returns (uint256 shares) {
            if (pool.convertToAssets(shares) + 1 + pricePerShareCeil < amount) ghostVictimShortchanged = true;
        } catch {}
    }
}
