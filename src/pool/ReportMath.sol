// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolConstants} from "./PoolConstants.sol";

/// @title ReportMath
/// @notice Pure math of oracle reports: sanity bounds (spec 5.5) and commission (spec 4.2, 9).
library ReportMath {
    /// @notice Largest rise a report may recognise: pre × aprBps × min(elapsed, maxGap) / (BPS × year).
    function maxRise(uint256 pre, uint256 aprBps, uint256 elapsed, uint256 maxGap) internal pure returns (uint256) {
        return Math.mulDiv(pre, aprBps * Math.min(elapsed, maxGap), PoolConstants.BPS * PoolConstants.YEAR_SECONDS);
    }

    /// @notice Largest drop a report may apply without a hold: pre × lossBps / BPS.
    function maxLoss(uint256 pre, uint256 lossBps) internal pure returns (uint256) {
        return Math.mulDiv(pre, lossBps, PoolConstants.BPS);
    }

    /// @notice Commission on the part of `rewards` that lifts the pool above the high-water mark
    ///         (D14), rounded down. The mark's asset value rounds up, so holders keep at least
    ///         the value they had at the mark.
    /// @param post totalAssets after the report, before commission.
    /// @param mark High-water mark, wei per 1e18 shares.
    /// @param sharesPlusVirtual totalShares + virtual shares before commission.
    function commissionAssets(uint256 post, uint256 rewards, uint256 mark, uint256 sharesPlusVirtual, uint256 bps)
        internal
        pure
        returns (uint256)
    {
        // Value of all shares at the mark, in the same "A + 1" terms as the share price.
        uint256 markValuePlusOne = Math.mulDiv(mark, sharesPlusVirtual, PoolConstants.PRICE_SCALE, Math.Rounding.Ceil);
        if (post + 1 <= markValuePlusOne) return 0;
        uint256 gain = Math.min(post + 1 - markValuePlusOne, rewards);
        return Math.mulDiv(gain, bps, PoolConstants.BPS);
    }

    /// @notice Shares minted for `commission` wei: commission × (S + V) / (A + 1 − commission),
    ///         rounded down, so holders keep the rounding (spec 4.2).
    function commissionShares(uint256 commission, uint256 assets, uint256 sharesPlusVirtual)
        internal
        pure
        returns (uint256)
    {
        return Math.mulDiv(commission, sharesPlusVirtual, assets + 1 - commission);
    }
}
