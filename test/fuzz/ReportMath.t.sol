// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReportMath} from "../../src/pool/ReportMath.sol";

contract ReportMathFuzzTest is Test {
    uint256 internal constant MAX_ASSETS = 1e30; // far above all CMU in existence
    uint256 internal constant MAX_SHARES = 1e36;

    function testFuzz_maxRise_capsAtMaxGap(uint256 pre, uint16 aprBps, uint64 elapsed, uint64 maxGap) public pure {
        pre = bound(pre, 0, MAX_ASSETS);
        maxGap = uint64(bound(maxGap, 1, 3650 days));
        elapsed = uint64(bound(elapsed, maxGap, type(uint64).max));
        assertEq(ReportMath.maxRise(pre, aprBps, elapsed, maxGap), ReportMath.maxRise(pre, aprBps, maxGap, maxGap));
        assertEq(ReportMath.maxRise(pre, aprBps, maxGap, maxGap), (pre * aprBps * maxGap) / (10_000 * 365 days));
    }

    function testFuzz_maxLoss_isBpsOfPre(uint256 pre, uint16 lossBps) public pure {
        pre = bound(pre, 0, MAX_ASSETS);
        assertEq(ReportMath.maxLoss(pre, lossBps), (pre * lossBps) / 10_000);
    }

    /// @dev After the commission leaves, holders keep at least the value at the mark.
    function testFuzz_commission_neverTakesValueBelowMark(
        uint256 post,
        uint256 rewards,
        uint256 mark,
        uint256 sharesPlusVirtual,
        uint16 bps
    ) public pure {
        post = bound(post, 1, MAX_ASSETS);
        rewards = bound(rewards, 1, post);
        sharesPlusVirtual = bound(sharesPlusVirtual, 1e3, MAX_SHARES);
        mark = bound(mark, 1, 1e40);
        bps = uint16(bound(bps, 0, 2000));

        uint256 commission = ReportMath.commissionAssets(post, rewards, mark, sharesPlusVirtual, bps);
        assertLe(commission, (rewards * bps) / 10_000);
        if (commission == 0) return;
        uint256 markValuePlusOne = Math.mulDiv(mark, sharesPlusVirtual, 1e18, Math.Rounding.Ceil);
        assertGe(post + 1 - commission, markValuePlusOne);

        uint256 shares = ReportMath.commissionShares(commission, post, sharesPlusVirtual);
        // The new price never falls below what holders had at the mark.
        assertGe(Math.mulDiv(post + 1, sharesPlusVirtual, sharesPlusVirtual + shares), post + 1 - commission);
    }

    function testFuzz_commission_zeroAtOrBelowMark(
        uint256 post,
        uint256 rewards,
        uint256 sharesPlusVirtual,
        uint256 markLift,
        uint16 bps
    ) public pure {
        post = bound(post, 0, MAX_ASSETS);
        rewards = bound(rewards, 1, MAX_ASSETS);
        sharesPlusVirtual = bound(sharesPlusVirtual, 1e3, MAX_SHARES);
        // A mark at or above the current price.
        uint256 price = Math.mulDiv(post + 1, 1e18, sharesPlusVirtual, Math.Rounding.Ceil);
        uint256 mark = price + bound(markLift, 0, 1e30);
        assertEq(ReportMath.commissionAssets(post, rewards, mark, sharesPlusVirtual, bps), 0);
    }
}
