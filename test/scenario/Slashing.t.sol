// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ICommissionSplitter} from "../../src/interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ScenarioBase} from "./Base.t.sol";

contract SlashingScenarioTest is ScenarioBase {
    uint256 internal constant MAX_RECOVERY_REPORTS = 60;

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
}
