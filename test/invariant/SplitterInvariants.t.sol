// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {CommissionSplitter} from "../../src/splitter/CommissionSplitter.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {RegistryFixture} from "../utils/RegistryFixture.sol";

/// @dev Drives one registry pool and the splitter: minting reports, operator, ratio and
///      treasury changes, redemptions, finalization, claims and releases.
contract SplitterHandler is Test {
    bytes32 internal constant ROLE_OPERATOR = keccak256("OPERATOR");
    uint64 internal constant MAX_RISE_GWEI = 0.2e9;
    uint64 internal constant SECONDS_PER_SLOT = 6;
    uint64 internal constant GENESIS_TIME = 1_700_000_000;

    PoolHarness internal immutable POOL;
    CommissionSplitter internal immutable SPLITTER;
    address internal immutable OWNER;
    address internal immutable ORACLE;

    /// @dev Every address that can ever be a payee: the operators and treasuries used here.
    address[] public payees;
    /// @dev The splitter's withdrawal requests, in creation order.
    uint256[] public requests;

    constructor(
        PoolHarness pool,
        CommissionSplitter splitter,
        address owner,
        address oracle,
        address[] memory payees_
    ) {
        POOL = pool;
        SPLITTER = splitter;
        OWNER = owner;
        ORACLE = oracle;
        payees = payees_;
    }

    function payeeCount() external view returns (uint256) {
        return payees.length;
    }

    function requestCount() external view returns (uint256) {
        return requests.length;
    }

    function report(uint64 riseGwei) external {
        vm.warp(block.timestamp + 7 days);
        IStakingPool.OracleReport memory r;
        r.refSlot = uint64((block.timestamp - GENESIS_TIME) / SECONDS_PER_SLOT);
        r.clBalanceGwei = POOL.exposed_clBalanceGwei() + uint64(bound(riseGwei, 0, MAX_RISE_GWEI));
        r.clProcessedDepositsGwei = POOL.exposed_processedDepositsGwei();
        vm.prank(ORACLE);
        POOL.submitReport(r);
    }

    function setOperator(uint256 seed) external {
        vm.prank(OWNER);
        POOL.setRole(ROLE_OPERATOR, payees[seed % payees.length]);
    }

    function setRatio(uint16 bps) external {
        vm.prank(OWNER);
        SPLITTER.setOperatorShareBps(uint16(bound(bps, 0, 10_000)));
    }

    function setTreasury(uint256 seed) external {
        vm.prank(OWNER);
        SPLITTER.setTreasury(payees[seed % payees.length]);
    }

    function requestRedeem(uint256 seed) external {
        address payee = payees[seed % payees.length];
        uint256 shares = SPLITTER.commissionShares(address(POOL), payee);
        if (shares == 0 || POOL.convertToAssets(shares) == 0) return;
        (uint256 requestId,) = SPLITTER.requestRedeem(address(POOL), payee);
        requests.push(requestId);
    }

    function finalize() external {
        POOL.exposed_finalizeUpTo(POOL.nextRequestId() - 1);
    }

    function claim(uint256 seed) external {
        if (requests.length == 0) return;
        uint256 requestId = requests[seed % requests.length];
        if (POOL.getWithdrawalRequest(requestId).status != IStakingPool.WithdrawalStatus.Finalized) return;
        SPLITTER.claimRedeem(address(POOL), requestId);
    }

    function release(uint256 seed) external {
        address payee = payees[seed % payees.length];
        if (SPLITTER.releasable(payee) == 0) return;
        SPLITTER.release(payee);
    }
}

/// @dev Spec 9.1: per pool, attributed shares plus shares in the splitter's open requests
///      equal the splitter's shares in that pool (free + escrowed); credited CMU is held.
contract SplitterInvariantsTest is RegistryFixture {
    CommissionSplitter internal splitter;
    PoolHarness internal pool;
    SplitterHandler internal handler;

    function setUp() public override {
        super.setUp();
        address[] memory payees = new address[](4);
        payees[0] = operator;
        payees[1] = makeAddr("treasury");
        payees[2] = makeAddr("operator2");
        payees[3] = makeAddr("treasury2");
        splitter = new CommissionSplitter(owner, address(registry), payees[1]);
        recipient = address(splitter);
        pool = _createPool();
        vm.prank(alice);
        pool.deposit{value: 100 ether}();
        pool.exposed_moveBufferToCl(96 ether);

        handler = new SplitterHandler(pool, splitter, owner, oracle, payees);
        targetContract(address(handler));
    }

    function invariant_attributedPlusOpenEqualsHeld() public view {
        uint256 accounted;
        for (uint256 i; i < handler.payeeCount(); ++i) {
            accounted += splitter.commissionShares(address(pool), handler.payees(i));
        }
        for (uint256 i; i < handler.requestCount(); ++i) {
            IStakingPool.WithdrawalRequest memory r = pool.getWithdrawalRequest(handler.requests(i));
            if (r.status == IStakingPool.WithdrawalStatus.Pending) accounted += r.shares;
        }
        uint256 held = pool.sharesOf(address(splitter)) + pool.exposed_escrowedShares(address(splitter));
        assertEq(accounted, held);
    }

    function invariant_creditedCmuIsHeld() public view {
        uint256 credited;
        for (uint256 i; i < handler.payeeCount(); ++i) {
            credited += splitter.releasable(handler.payees(i));
        }
        assertEq(credited, address(splitter).balance);
    }
}
