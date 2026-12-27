// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {CommissionSplitter} from "../../src/splitter/CommissionSplitter.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {RegistryFixture} from "../utils/RegistryFixture.sol";
import {HandlerBase} from "./PoolHandler.sol";

/// @dev Deposits, withdrawals, commission redemptions, reports with gains and losses, and time.
///      Keeps its own books of shares and cost basis, from the calls alone.
contract CostBasisHandler is HandlerBase {
    uint256 internal constant WINDOW = 7 days;

    CommissionSplitter internal immutable splitter;
    address[] public actors;
    address[] public payees;

    mapping(address account => uint256) public ghostShares;
    mapping(address account => uint256) public ghostBasis;
    mapping(address account => uint256) public ghostDeposited;
    mapping(address account => uint256) public ghostEarlyValue;
    mapping(address account => uint256) internal lastDepositAt;
    /// Value when the window began plus the deposits since, less what was requested.
    mapping(address account => uint256) internal ghostWindow;
    /// Splitter shares: minted by reports, minus redeemed.
    uint256 public ghostSplitterShares;

    bool public ghostWrongTicketValue;
    bool public ghostSplitterCapped;
    uint256 public cappedTickets;
    uint256 public fullTicketsWithGain;
    uint256 public splitterTickets;

    constructor(
        PoolHarness pool_,
        address oracle_,
        CommissionSplitter splitter_,
        address[] memory actors_,
        address[] memory payees_
    ) HandlerBase(pool_, oracle_) {
        splitter = splitter_;
        actors = actors_;
        payees = payees_;
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function deposit(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 1 ether, 1000 ether);
        vm.deal(actor, amount);
        uint256 value = pool.convertToAssets(ghostShares[actor]);
        if (_isEarly(actor)) value = Math.min(value, ghostWindow[actor]);
        vm.prank(actor);
        try pool.deposit{value: amount}() returns (uint256 shares) {
            ghostShares[actor] += shares;
            ghostBasis[actor] += amount;
            ghostDeposited[actor] += amount;
            lastDepositAt[actor] = block.timestamp;
            ghostWindow[actor] = value + amount;
        } catch {}
    }

    function _isEarly(address actor) internal view returns (bool) {
        return block.timestamp < lastDepositAt[actor] + WINDOW;
    }

    function requestWithdraw(uint256 actorSeed, uint256 fractionBps) external {
        address actor = actors[actorSeed % actors.length];
        uint256 free = ghostShares[actor];
        uint256 shares = fractionBps % 3 == 0 ? free : free * bound(fractionBps, 1, BPS) / BPS;
        if (shares == 0) return;
        uint256 value = pool.convertToAssets(shares);
        uint256 paidIn = Math.mulDiv(ghostBasis[actor], shares, free);
        bool isEarly = _isEarly(actor);
        uint256 windowPart = Math.mulDiv(ghostWindow[actor], shares, free);
        uint256 expected = isEarly ? Math.min(value, Math.min(paidIn, windowPart)) : value;
        vm.prank(actor);
        try pool.requestWithdraw(shares) returns (uint256 id) {
            uint256 maxAssets = pool.getWithdrawalRequest(id).maxAssets;
            if (maxAssets != expected) ghostWrongTicketValue = true;
            if (isEarly) ghostWindow[actor] -= windowPart;
            if (isEarly) ghostEarlyValue[actor] += maxAssets;
            if (isEarly && maxAssets < value) ++cappedTickets;
            if (!isEarly && maxAssets > paidIn) ++fullTicketsWithGain;
            ghostShares[actor] -= shares;
            ghostBasis[actor] -= paidIn;
        } catch {}
    }

    function redeemCommission(uint256 payeeSeed) external {
        address payee = payees[payeeSeed % payees.length];
        uint256 value = pool.convertToAssets(splitter.commissionShares(address(pool), payee));
        vm.prank(payee);
        try splitter.requestRedeem(address(pool), payee) returns (uint256 id, uint256 shares) {
            ghostSplitterShares -= shares;
            ++splitterTickets;
            if (pool.getWithdrawalRequest(id).maxAssets != value) ghostSplitterCapped = true;
        } catch {}
    }

    /// @dev −4 % to +4 %; each report finalizes every ticket the buffer covers.
    function report(uint256 changeSeed) external {
        vm.warp(block.timestamp + 1 days);
        uint256 cl = pool.exposed_clBalanceGwei();
        uint256 newCl = cl * bound(changeSeed, BPS - 400, BPS + 400) / BPS;
        uint256 before = pool.sharesOf(address(splitter));
        _submit(uint64(newCl), 0);
        ghostSplitterShares += pool.sharesOf(address(splitter)) - before;
    }

    function warp(uint256 secondsLater) external {
        vm.warp(block.timestamp + bound(secondsLater, 1, 8 days));
    }
}

contract CostBasisInvariants is RegistryFixture {
    PoolHarness internal pool;
    CommissionSplitter internal splitter;
    CostBasisHandler internal handler;

    function setUp() public override {
        super.setUp();
        pool = _createPool();
        splitter = CommissionSplitter(payable(registry.commissionSplitter()));
        PoolDefaults memory d = _defaults();
        d.maxRewardAprBps = 200_000; // gains of several percent within one window
        pool.exposed_setParams(d);
        address whale = makeAddr("whale");
        vm.deal(whale, 1000 ether);
        vm.prank(whale);
        pool.deposit{value: 1000 ether}();
        pool.exposed_moveBufferToCl(900 ether);

        address[] memory actors = new address[](3);
        (actors[0], actors[1], actors[2]) = (alice, makeAddr("bobby"), makeAddr("carol"));
        address[] memory payees = new address[](2);
        (payees[0], payees[1]) = (operator, treasury);
        handler = new CostBasisHandler(pool, oracle, splitter, actors, payees);
        targetContract(address(handler));
    }

    /// @dev Shares change hands in no way but deposits, withdrawals and commission.
    function invariant_sharesMoveOnlyByKnownCalls() public view {
        for (uint256 i; i < handler.actorCount(); ++i) {
            assertEq(pool.sharesOf(handler.actors(i)), handler.ghostShares(handler.actors(i)));
        }
        assertEq(pool.sharesOf(address(splitter)), handler.ghostSplitterShares());
    }

    function invariant_costBasisMatchesTheBooks() public view {
        for (uint256 i; i < handler.actorCount(); ++i) {
            address actor = handler.actors(i);
            uint256 basis = pool.exposed_costBasis(actor);
            assertEq(basis, handler.ghostBasis(actor));
            assertEq(basis == 0, pool.sharesOf(actor) == 0, "a depositor's shares always have a basis");
        }
        assertEq(pool.exposed_costBasis(address(splitter)), 0, "commission has none");
    }

    function invariant_earlyLeaversNeverGain() public view {
        assertFalse(handler.ghostWrongTicketValue(), "ticket value");
        for (uint256 i; i < handler.actorCount(); ++i) {
            address actor = handler.actors(i);
            assertLe(handler.ghostEarlyValue(actor), handler.ghostDeposited(actor));
        }
    }

    function invariant_commissionIsNeverCapped() public view {
        assertFalse(handler.ghostSplitterCapped());
    }

    function test_handlerReachesEveryKindOfTicket() public {
        handler.deposit(0, 100 ether);
        handler.deposit(1, 100 ether);
        handler.report(10_400);
        handler.requestWithdraw(0, 5000);
        handler.redeemCommission(0);
        handler.warp(7 days);
        handler.requestWithdraw(1, 5000);
        assertEq(handler.cappedTickets(), 1);
        assertEq(handler.splitterTickets(), 1);
        assertEq(handler.fullTicketsWithGain(), 1);
        invariant_sharesMoveOnlyByKnownCalls();
        invariant_costBasisMatchesTheBooks();
        invariant_earlyLeaversNeverGain();
        invariant_commissionIsNeverCapped();
    }
}
