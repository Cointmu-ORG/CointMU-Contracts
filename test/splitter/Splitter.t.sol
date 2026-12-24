// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {CommissionSplitter} from "../../src/splitter/CommissionSplitter.sol";
import {RejectingReceiver} from "../mocks/RejectingReceiver.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {RegistryFixture} from "../utils/RegistryFixture.sol";

/// @dev A payee that tries to release itself again while it receives CMU.
contract ReentrantPayee {
    ICommissionSplitter internal immutable SPLITTER;
    bool public isReentryRefused;

    constructor(ICommissionSplitter splitter_) {
        SPLITTER = splitter_;
    }

    receive() external payable {
        try SPLITTER.release(address(this)) {}
        catch {
            isReentryRefused = true;
        }
    }
}

contract SplitterTest is RegistryFixture {
    uint16 internal constant MAX_BPS = 10_000;
    bytes32 internal constant ROLE_OPERATOR = keccak256("OPERATOR");

    address internal bob = makeAddr("bob");
    CommissionSplitter internal splitter;
    PoolHarness internal pool;

    function setUp() public override {
        super.setUp();
        splitter = CommissionSplitter(payable(registry.commissionSplitter()));
        pool = _createPool();
    }

    /// @dev 101 CMU: 5 buffered, 96 on the CL.
    function _stakedPool() internal {
        vm.prank(alice);
        pool.deposit{value: 100 ether}();
        pool.exposed_moveBufferToCl(96 ether);
    }

    /// @dev A report 7 days later with 0.1 CMU of CL rewards above the mark: mints commission.
    function _mintingReport() internal returns (uint256 minted) {
        uint256 before = pool.sharesOf(address(splitter));
        _submitRise(pool, 7 days, 0.1e9);
        minted = pool.sharesOf(address(splitter)) - before;
        assertGt(minted, 0, "the report minted commission");
    }

    /// @dev Attributes `shares` as if `pool` had just minted them (no shares really move).
    function _attribute(address operator_, uint256 shares) internal {
        vm.prank(address(pool));
        splitter.onCommissionMinted(operator_, shares);
    }

    /// @dev Real commission for `operator` and the treasury, queued and finalized for `payee`.
    function _finalizedRequest(address payee) internal returns (uint256 requestId, uint256 shares) {
        _stakedPool();
        _mintingReport();
        vm.prank(payee);
        (requestId, shares) = splitter.requestRedeem(address(pool), payee);
        pool.exposed_finalizeUpTo(requestId);
    }

    // ---------------------------------------------------------------------------------------
    // Constructor and owner
    // ---------------------------------------------------------------------------------------

    function test_constructor_setsViews() public view {
        assertEq(splitter.owner(), owner);
        assertEq(splitter.registry(), address(registry));
        assertEq(splitter.treasury(), treasury);
        assertEq(splitter.operatorShareBps(), 5000);
    }

    function test_constructor_revertsOnZeroAddress() public {
        vm.expectRevert(ICommissionSplitter.ZeroAddress.selector);
        new CommissionSplitter(address(0), address(registry), treasury);
        vm.expectRevert(ICommissionSplitter.ZeroAddress.selector);
        new CommissionSplitter(owner, address(0), treasury);
        vm.expectRevert(ICommissionSplitter.ZeroAddress.selector);
        new CommissionSplitter(owner, address(registry), address(0));
    }

    function test_setOperatorShareBps_ownerOnlyAndBounded() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.Unauthorized.selector, alice));
        splitter.setOperatorShareBps(1);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.InvalidShareBps.selector, MAX_BPS + 1, MAX_BPS));
        splitter.setOperatorShareBps(MAX_BPS + 1);

        vm.expectEmit(address(splitter));
        emit ICommissionSplitter.OperatorShareChanged(5000, MAX_BPS);
        vm.prank(owner);
        splitter.setOperatorShareBps(MAX_BPS);
        assertEq(splitter.operatorShareBps(), MAX_BPS);
    }

    function test_setTreasury_ownerOnlyAndNonZero() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.Unauthorized.selector, alice));
        splitter.setTreasury(bob);

        vm.prank(owner);
        vm.expectRevert(ICommissionSplitter.ZeroAddress.selector);
        splitter.setTreasury(address(0));

        vm.expectEmit(address(splitter));
        emit ICommissionSplitter.TreasuryChanged(treasury, bob);
        vm.prank(owner);
        splitter.setTreasury(bob);
        assertEq(splitter.treasury(), bob);
    }

    // ---------------------------------------------------------------------------------------
    // Attribution (spec 9.1)
    // ---------------------------------------------------------------------------------------

    function test_onCommissionMinted_revertsForNonPool() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.UnknownPool.selector, alice));
        splitter.onCommissionMinted(operator, 1000);
    }

    function test_onCommissionMinted_splitsOddSharesOperatorRoundsDown() public {
        vm.expectEmit(address(splitter));
        emit ICommissionSplitter.CommissionAttributed(address(pool), operator, treasury, 5000, 500, 501);
        _attribute(operator, 1001);
        assertEq(splitter.commissionShares(address(pool), operator), 500);
        assertEq(splitter.commissionShares(address(pool), treasury), 501);
    }

    function test_onCommissionMinted_operatorAsTreasuryGetsBoth() public {
        vm.prank(owner);
        splitter.setTreasury(operator);
        _attribute(operator, 1001);
        assertEq(splitter.commissionShares(address(pool), operator), 1001);
    }

    function test_ratioChange_doesNotTouchEarned() public {
        _attribute(operator, 1000);
        vm.prank(owner);
        splitter.setOperatorShareBps(2000);
        assertEq(splitter.commissionShares(address(pool), operator), 500, "earned before the change");
        assertEq(splitter.commissionShares(address(pool), treasury), 500);

        _attribute(operator, 1000);
        assertEq(splitter.commissionShares(address(pool), operator), 700);
        assertEq(splitter.commissionShares(address(pool), treasury), 1300);
    }

    function test_treasuryChange_doesNotTouchEarned() public {
        _attribute(operator, 1000);
        vm.prank(owner);
        splitter.setTreasury(bob);
        assertEq(splitter.commissionShares(address(pool), treasury), 500, "old treasury keeps its shares");

        _attribute(operator, 1000);
        assertEq(splitter.commissionShares(address(pool), treasury), 500);
        assertEq(splitter.commissionShares(address(pool), bob), 500);
        assertEq(splitter.commissionShares(address(pool), operator), 1000);
    }

    /// @dev End to end with a real registry pool: the hook passes the pool's live operator.
    function test_operatorChange_oldOperatorKeepsEarned() public {
        address newOperator = makeAddr("newOperator");
        _stakedPool();
        uint256 first = _mintingReport();
        uint256 oldOperatorShares = splitter.commissionShares(address(pool), operator);
        assertEq(oldOperatorShares, first / 2);

        vm.prank(owner);
        pool.setRole(ROLE_OPERATOR, newOperator);
        uint256 second = _mintingReport();

        assertEq(splitter.commissionShares(address(pool), operator), oldOperatorShares, "old operator keeps");
        assertEq(splitter.commissionShares(address(pool), newOperator), second / 2);
        assertEq(splitter.commissionShares(address(pool), treasury), first - first / 2 + second - second / 2);
        assertEq(
            splitter.commissionShares(address(pool), operator) + splitter.commissionShares(address(pool), newOperator)
                + splitter.commissionShares(address(pool), treasury),
            pool.sharesOf(address(splitter)),
            "every minted share is attributed"
        );
    }

    // ---------------------------------------------------------------------------------------
    // Redemption
    // ---------------------------------------------------------------------------------------

    function test_requestRedeem_queuesAttributedShares() public {
        _stakedPool();
        _mintingReport();
        uint256 attributed = splitter.commissionShares(address(pool), operator);
        uint256 expectedId = pool.nextRequestId();

        vm.expectEmit(address(splitter));
        emit ICommissionSplitter.CommissionRedeemRequested(address(pool), operator, expectedId, attributed);
        vm.prank(operator);
        (uint256 requestId, uint256 shares) = splitter.requestRedeem(address(pool), operator);

        assertEq(requestId, expectedId);
        assertEq(shares, attributed);
        assertEq(splitter.commissionShares(address(pool), operator), 0);
        IStakingPool.WithdrawalRequest memory ticket = pool.getWithdrawalRequest(requestId);
        assertEq(ticket.owner, address(splitter));
        assertEq(ticket.shares, attributed);
        assertEq(pool.sharesOf(address(splitter)), splitter.commissionShares(address(pool), treasury));
    }

    function test_requestRedeem_revertsWithNothingAttributed() public {
        vm.prank(operator);
        vm.expectRevert(IStakingPool.ZeroAmount.selector);
        splitter.requestRedeem(address(pool), operator);
    }

    /// @dev The pool's minimum withdrawal does not apply to commission: small payees can redeem.
    function test_requestRedeem_hasNoMinimum() public {
        _stakedPool();
        _mintingReport();
        vm.prank(operator);
        (uint256 requestId, uint256 shares) = splitter.requestRedeem(address(pool), operator);
        assertGt(pool.sharesOf(address(splitter)), 0, "a partial request: the treasury's shares stay");
        assertGt(shares, 0);
        assertLt(pool.getWithdrawalRequest(requestId).maxAssets, 0.1 ether);
    }

    /// @dev Queued shares stop earning, so nobody else may queue them.
    function test_requestRedeem_onlyThePayee() public {
        _stakedPool();
        _mintingReport();
        uint256 attributed = splitter.commissionShares(address(pool), treasury);
        address[2] memory callers = [bob, operator];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.Unauthorized.selector, callers[i]));
            splitter.requestRedeem(address(pool), treasury);
        }
        assertEq(splitter.commissionShares(address(pool), treasury), attributed);
    }

    function test_requestRedeem_revertsForNonPool() public {
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.UnknownPool.selector, alice));
        splitter.requestRedeem(alice, operator);
    }

    function test_claimRedeem_creditsRequestPayeeWhoeverCalls() public {
        (uint256 requestId,) = _finalizedRequest(operator);
        uint256 assets = pool.getWithdrawalRequest(requestId).assets;
        assertGt(assets, 0);

        vm.expectEmit(address(splitter));
        emit ICommissionSplitter.CommissionRedeemed(address(pool), requestId, operator, assets);
        vm.prank(bob);
        (address payee, uint256 credited) = splitter.claimRedeem(address(pool), requestId);

        assertEq(payee, operator);
        assertEq(credited, assets);
        assertEq(splitter.releasable(operator), assets);
        assertEq(splitter.releasable(bob), 0);
        assertEq(address(splitter).balance, assets);
    }

    function test_claimRedeem_revertsForForeignOrClaimedRequest() public {
        (uint256 requestId,) = _finalizedRequest(operator);
        vm.prank(alice);
        uint256 aliceRequest = pool.requestWithdraw(1000 ether); // about 1 CMU
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.NotRequestOwner.selector, aliceRequest, address(splitter)));
        splitter.claimRedeem(address(pool), aliceRequest);

        splitter.claimRedeem(address(pool), requestId);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.InvalidRequestStatus.selector, requestId, IStakingPool.WithdrawalStatus.Claimed
            )
        );
        splitter.claimRedeem(address(pool), requestId);
    }

    function test_claimRedeem_revertsForNonPool() public {
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.UnknownPool.selector, alice));
        splitter.claimRedeem(alice, 1);
    }

    function test_release_paysOnlyThePayee() public {
        (uint256 requestId,) = _finalizedRequest(operator);
        (, uint256 assets) = splitter.claimRedeem(address(pool), requestId);
        uint256 bobBefore = bob.balance;

        vm.expectEmit(address(splitter));
        emit ICommissionSplitter.Released(operator, assets);
        vm.prank(bob);
        assertEq(splitter.release(operator), assets);

        assertEq(operator.balance, assets);
        assertEq(bob.balance, bobBefore, "the caller gets nothing");
        assertEq(splitter.releasable(operator), 0);
        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.NothingToRelease.selector, operator));
        splitter.release(operator);
    }

    function test_release_rejectingPayeeBlocksOnlyItself() public {
        address rejecting = address(new RejectingReceiver(IStakingPool(address(pool))));
        vm.prank(owner);
        splitter.setTreasury(rejecting);
        _stakedPool();
        _mintingReport();
        vm.prank(operator);
        (uint256 opRequest,) = splitter.requestRedeem(address(pool), operator);
        vm.prank(rejecting);
        (uint256 trRequest,) = splitter.requestRedeem(address(pool), rejecting);
        pool.exposed_finalizeUpTo(trRequest);
        (, uint256 opAssets) = splitter.claimRedeem(address(pool), opRequest);
        (, uint256 trAssets) = splitter.claimRedeem(address(pool), trRequest);

        vm.expectRevert(abi.encodeWithSelector(ICommissionSplitter.TransferFailed.selector, rejecting, trAssets));
        splitter.release(rejecting);
        assertEq(splitter.releasable(rejecting), trAssets, "kept for a later release");

        splitter.release(operator);
        assertEq(operator.balance, opAssets);
    }

    function test_release_reentryPaysOnce() public {
        ReentrantPayee payee = new ReentrantPayee(splitter);
        vm.prank(owner);
        splitter.setTreasury(address(payee));
        (uint256 requestId,) = _finalizedRequest(address(payee));
        (, uint256 assets) = splitter.claimRedeem(address(pool), requestId);

        splitter.release(address(payee));
        assertEq(address(payee).balance, assets, "paid once");
        assertTrue(payee.isReentryRefused());
        assertEq(splitter.releasable(address(payee)), 0);
    }

    function test_receive_refusesPlainCmu() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool success, bytes memory data) = address(splitter).call{value: 1 ether}("");
        assertFalse(success, "a plain transfer");
        assertEq(data, abi.encodeWithSelector(ICommissionSplitter.Unauthorized.selector, alice));

        vm.deal(address(pool), address(pool).balance + 1 ether);
        vm.prank(address(pool));
        (success, data) = address(splitter).call{value: 1 ether}("");
        assertFalse(success, "a pool outside claimRedeem");
        assertEq(data, abi.encodeWithSelector(ICommissionSplitter.Unauthorized.selector, address(pool)));
    }
}
