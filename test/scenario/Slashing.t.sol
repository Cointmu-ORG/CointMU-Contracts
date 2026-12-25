// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

contract SlashingScenarioTest is ScenarioBase {
    uint256 internal constant MAX_RECOVERY_REPORTS = 60;
    /// @dev 32 CMU / 4 096 (spec 12.4).
    uint64 internal constant INITIAL_PENALTY_GWEI = 7_812_500;

    function setUp() public override {
        super.setUp();
        _stakedPool(pool, operator);
    }

    function _price() internal view returns (uint256) {
        return pool.convertToAssets(1e18);
    }

    /// @dev Spec 12.4: a 6 % loss (6.1 CMU of 101) is held; the ticket waits for the confirming
    ///      report and gets the lower value; commission returns only above the old mark (D14).
    function test_slashing_heldConfirmedLowerTicketNoCommissionBelowMark() public {
        vm.startPrank(alice);
        uint256 requestId = pool.requestWithdraw(pool.convertToShares(10 ether));
        vm.stopPrank();
        uint256 maxAssets = pool.getWithdrawalRequest(requestId).maxAssets;
        uint256 oldMark = pool.highWaterMark();

        IStakingPool.OracleReport memory loss = _valueReport(pool, 57.9e9, requestId);
        assertTrue(pool.poolSummary().isReportHeld, "a 6 % loss is held");
        assertEq(uint8(pool.getWithdrawalRequest(requestId).status), uint8(IStakingPool.WithdrawalStatus.Pending));

        // LOSS_CONFIRM_SLOTS (14 400 slots = 1 day) after the first held slot, the loss again.
        IStakingPool.OracleReport memory confirming = _valueReport(pool, 57.9e9, requestId);
        assertEq(confirming.refSlot - loss.refSlot, 14_400);
        assertFalse(pool.poolSummary().isReportHeld);
        IStakingPool.WithdrawalRequest memory ticket = pool.getWithdrawalRequest(requestId);
        assertEq(uint8(ticket.status), uint8(IStakingPool.WithdrawalStatus.Finalized));
        assertLt(ticket.assets, maxAssets, "the ticket bears the loss");
        assertApproxEqRel(ticket.assets, (maxAssets * 94.9e18) / 101e18, 0.001e18, "6.1 of 101 CMU less");

        ICommissionSplitter splitter = ICommissionSplitter(d.splitter);
        uint256 reports;
        while (_price() <= oldMark && reports < MAX_RECOVERY_REPORTS) {
            vm.warp(block.timestamp + 7 days);
            IStakingPool.OracleReport memory r = _report(pool);
            r.clBalanceGwei += uint64(_maxRise(pool, 7 days) / 1e9 - 1);
            _submit(pool, r);
            ++reports;
            if (_price() <= oldMark) {
                assertEq(splitter.commissionShares(address(pool), operator), 0, "no commission below the mark");
            }
        }
        assertGt(_price(), oldMark, "recovered within the loop");
        assertGt(splitter.commissionShares(address(pool), operator), 0, "commission above the old mark");
    }

    /// @dev Spec 5.8 rule 2: reported as exited at once, a slashed validator no longer keeps the
    ///      healthy one from leaving, and its balance counts until it is swept.
    function test_slashedValidatorReportedExited_healthyOneExits() public {
        uint256 shares = pool.convertToShares(60 ether); // 37 buffered: one more validator needed
        vm.prank(alice);
        pool.requestWithdraw(shares);
        uint256 assets = pool.totalAssets();
        vm.warp(block.timestamp + 3 days);
        IStakingPool.OracleReport memory r = _report(pool);
        r.clBalanceGwei = 64e9 - INITIAL_PENALTY_GWEI;
        r.exitedValidatorIds = _ids(0, 1);
        _submit(pool, r);
        uint256 afterSlashing = pool.totalAssets();
        assertEq(afterSlashing, assets - uint256(INITIAL_PENALTY_GWEI) * 1 gwei, "only the penalty is gone");

        vm.prank(bob);
        pool.triggerForcedExits{value: EXIT_FEE}(1, EXIT_FEE);
        assertEq(uint8(pool.getValidator(1).status), uint8(IStakingPool.ValidatorStatus.ExitRequested));

        // Its balance is swept to the pool: the value moves, the id is not listed again.
        vm.warp(block.timestamp + 1 days);
        uint256 swept = uint256(32e9 - INITIAL_PENALTY_GWEI) * 1 gwei;
        vm.deal(address(pool), address(pool).balance + swept);
        r = _report(pool);
        (r.clBalanceGwei, r.elReceivedWei) = (32e9, swept);
        _submit(pool, r);
        assertEq(pool.totalAssets(), afterSlashing);
    }

    /// @dev Spec 5.8 rule 4: with finalization held back until the main penalty lands, who asked
    ///      to leave right after the slashing and who stays bear the same loss.
    function test_mainPenaltyPending_ticketWaitsAndBearsIt() public {
        vm.prank(bob);
        uint256 shares = pool.deposit{value: 100 ether}();
        assertEq(shares, pool.sharesOf(bob));
        vm.prank(bob);
        uint256 requestId = pool.requestWithdraw(shares);

        uint64 cl = 64e9 - 2 * INITIAL_PENALTY_GWEI;
        for (uint256 day; day < 9; ++day) {
            _valueReport(pool, cl, 0);
            assertEq(uint8(pool.getWithdrawalRequest(requestId).status), uint8(IStakingPool.WithdrawalStatus.Pending));
        }
        cl -= 8e9; // the main penalty, below the loss bound
        _valueReport(pool, cl, requestId);
        assertFalse(pool.poolSummary().isReportHeld);
        uint256 paid = pool.getWithdrawalRequest(requestId).assets;
        assertLt(paid, 97 ether);
        assertApproxEqRel(paid, pool.convertToAssets(shares), 1e12, "the same loss per share");
    }
}
