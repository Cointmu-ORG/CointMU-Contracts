// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IStakingPoolRegistry} from "../interfaces/IStakingPoolRegistry.sol";
import {ParameterLogic} from "./ParameterLogic.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolViews} from "./PoolViews.sol";
import {PoolDefaults, StakingPoolStorage} from "./StakingPoolStorage.sol";

/// @title StakingPool
/// @notice Liquid staking pool for native CMU with one operator (spec). Deployed once as the
///         implementation behind an UpgradeableBeacon; each pool is a BeaconProxy created and
///         seeded by the registry.
/// @dev UNAUDITED. All state lives in the ERC-7201 namespace of StakingPoolStorage. The linked
///      libraries ValidatorLogic, ExitLogic, ReportChecks, WithdrawalQueue and ParameterLogic hold no
///      state and run by DELEGATECALL on that namespace; see "Upgrades" in README.md for upgrades with new library versions.
contract StakingPool is PoolViews, Initializable {
    /// @param genesisTime Beacon chain genesis time, in seconds.
    /// @param secondsPerSlot Beacon slot length, in seconds.
    /// @param depositContract_ The chain's beacon deposit contract. An upgrade must pass the address
    ///        the current implementation returns from `depositContract()`.
    constructor(uint64 genesisTime, uint64 secondsPerSlot, address depositContract_)
        StakingPoolStorage(genesisTime, secondsPerSlot, depositContract_)
    {
        _disableInitializers();
    }

    /// @notice Initialises a new pool and mints msg.value as dead shares. Called once by the
    ///         registry through the BeaconProxy constructor; the caller becomes `registry()`.
    /// @param params Creation arguments (the registry checked the name).
    /// @param defaults Owner parameters the pool starts with (D13).
    /// @param owner_ Pool owner: the governance timelock (plan A8).
    function initialize(IStakingPoolRegistry.PoolParams calldata params, PoolDefaults calldata defaults, address owner_)
        external
        payable
        initializer
    {
        if (msg.value == 0) revert ZeroAmount();
        if (
            owner_ == address(0) || params.operator == address(0) || params.oracle == address(0)
                || params.guardian == address(0) || params.commissionRecipient == address(0)
        ) revert ZeroAddress();
        if (params.commissionBps > PoolConstants.MAX_COMMISSION_BPS) {
            revert CommissionAboveCap(params.commissionBps, PoolConstants.MAX_COMMISSION_BPS);
        }
        ParameterLogic.validateInitial(params.minDeposit, defaults);
        _initializePool(params, defaults, owner_, msg.sender);
    }
}
