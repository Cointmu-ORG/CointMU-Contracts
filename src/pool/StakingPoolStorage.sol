// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "./PoolConstants.sol";

/// @notice Owner parameters a pool starts with (D13), set by the registry at creation. All but
///         `commissionTimelock` can be changed later with `setParameter`.
struct PoolDefaults {
    /// Delay before a commission increase applies, in seconds (D2). Fixed per pool (plan A9).
    uint64 commissionTimelock;
    /// Age of the oldest pending request before anyone may force exits, in seconds.
    uint64 forcedExitDelay;
    uint16 bufferTargetBps;
    /// Most keys the operator may ever add.
    uint32 vettedKeyLimit;
    /// Above 10 000 on a small network, where rewards exceed the stake within a year.
    uint32 maxRewardAprBps;
    uint16 maxLossBps;
    /// Longest time a single report's rise bound counts, in seconds.
    uint64 maxReportGap;
    /// Slots after the first held loss before a confirming report may apply it.
    uint64 lossConfirmSlots;
    /// Time since `stake()` before the forced path may exit a validator, in seconds (plan A5).
    uint64 minExitAge;
    /// Time since the last exit request before the oracle may report it dropped, in seconds.
    uint64 exitRequestTimeout;
}

/// @notice Per-validator times the forced path reads, in one storage slot.
struct ExitClock {
    /// Time of `stake()`, kept when a dropped exit returns the validator to Staked (plan A5).
    uint64 stakedAt;
    /// Slot of the last partial withdrawal request; 0 = never (spec 7.1 rule 8).
    uint64 lastPartialSlot;
    /// Exit requests that a report dropped: forced exits pick the fewest first (spec 7.1 rule 5).
    uint32 drops;
}

/// @notice What an account paid for its free shares. Zero for shares minted as commission.
struct CostBasis {
    /// Deposits minus the part of shares already requested for withdrawal, in wei.
    uint192 assets;
    /// Time of the account's last deposit; 0 = never.
    uint64 lastDepositAt;
    /// Most the free shares are worth until the early-exit window ends: their value at the first
    /// deposit of the window, plus the deposits since. Losses in between lower it.
    uint256 windowAssets;
}

/// @title StakingPoolStorage
/// @notice All pool state in one ERC-7201 namespace, so beacon upgrades can append safely.
abstract contract StakingPoolStorage is IStakingPool {
    /// @dev keccak256(abi.encode(uint256(keccak256("cointmu.storage.StakingPool")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant STORAGE_SLOT = 0xe1bce5058648656ad90f5c50221bcaaa99cea97653bbc030fd18a5d97b419c00;

    /// @notice Beacon genesis time and slot length, for the report's future-slot check.
    uint64 internal immutable GENESIS_TIME;
    uint64 internal immutable SECONDS_PER_SLOT;
    /// @notice The chain's beacon deposit contract. No role can change it.
    address internal immutable DEPOSIT_CONTRACT;

    /// @custom:storage-location erc7201:cointmu.storage.StakingPool
    struct Layout {
        // Roles and identity.
        address registry;
        address owner;
        address operator;
        address oracle;
        address guardian;
        address commissionRecipient;
        string name;
        // Shares. `shares` holds free shares; escrowed shares sit in `escrowedShares`.
        uint256 totalShares;
        uint256 deadShares;
        mapping(address account => uint256) shares;
        mapping(address account => uint256) escrowedShares;
        mapping(address account => CostBasis) costBasis;
        // Accounting (spec 5.2).
        uint256 accountedBalance;
        uint256 reservedAssets;
        uint64 clBalanceGwei;
        uint64 totalDepositedGwei;
        uint64 clProcessedDepositsGwei;
        uint64 lastRefSlot;
        uint64 lastReportTimestamp;
        /// Value the last report showed above the rise bound (spec 5.5), in wei. Held or staked
        /// like any other CMU, but left out of totalAssets until later reports recognise it.
        uint192 unrecognisedAssets;
        uint256 highWaterMark;
        // Commission.
        uint16 commissionBps;
        uint16 pendingCommissionBps;
        uint64 pendingCommissionEta;
        // Parameters and pauses.
        uint256 minDeposit;
        /// Paused by the owner, until the owner unpauses.
        bool depositsPaused;
        bool reportsPaused;
        /// End of the guardian's last pause, or the time it was cut short; 0 = none.
        uint64 guardianDepositsPauseEnd;
        uint64 guardianReportsPauseEnd;
        // Held report (spec 5.5).
        bytes32 heldReportHash;
        uint64 heldRefSlot;
        uint64 firstHeldRefSlot;
        /// refSlot of the last report that could move the value, applied or held (spec 5.3);
        /// 0 = none. Packed with the held-report slot.
        uint64 lastValueRefSlot;
        /// Loss that opened the current loss window (spec 5.5), rounded up to gwei; 0 = none.
        uint64 firstHeldLossGwei;
        /// First refSlot of the open loss series: losses above the bound reported since, held or
        /// rejected, with no value report applied in between (spec 5.5); 0 = none.
        uint64 lossSeriesRefSlot;
        /// Loss that opened the series, rounded up to gwei; 0 = a new oracle has not reported one
        /// yet, so the next loss starts every clock again.
        uint64 lossSeriesLossGwei;
        /// Time for which losses were reported since the last applied value report, each gap
        /// counted up to MAX_COUNTED_LOSS_GAP. Meaningful only while lossSeriesRefSlot is set.
        uint64 lossReportedSeconds;
        // Withdrawal queue (spec 6).
        mapping(uint256 requestId => WithdrawalRequest) requests;
        mapping(address account => uint256[]) requestIdsOf;
        uint256 nextRequestId;
        uint256 lastFinalizedRequestId;
        uint256 lastFinalizedCumulativeMaxAssets;
        uint256 cumulativeMaxAssets;
        uint256 pendingWithdrawalAssets;
        // Validators (spec 10).
        Validator[] validators;
        mapping(uint256 validatorId => bytes) signatures;
        mapping(bytes32 pubkeyHash => bool) isPubkeyUsed;
        /// Stake time and last partial request slot, packed in one slot for the forced-exit scan.
        mapping(uint256 validatorId => ExitClock) exitClocks;
        uint32 stakedValidators;
        uint32 pendingValidators;
        uint32 exitingValidators;
        uint32 exitedValidators;
        /// Ids of removed keys that never got a deposit; `addValidators` reuses them, last first.
        uint256[] freeValidatorIds;
        // Price of free shares (spec 4.2, 5.5).
        /// Sum of `escrowedShares`: the shares of all pending tickets.
        uint256 totalEscrowedShares;
        /// Highest share price until the next value report (spec 5.5), in 1e-36 wei per share.
        uint256 priceLimit;
        /// Price that the limit was worked out from, and the rise in wei that the stake could earn, to
        /// raise the limit when shares leave.
        uint256 priceLimitBase;
        uint256 priceLimitRise;
        /// Part of `unrecognisedAssets` that was in the price before, so it pays no second commission.
        uint256 chargedUnrecognised;
        /// Highest `maxAssets` per share of the pending tickets up to `highTicketId`, in 1e-36 wei per share.
        uint256 highTicketPrice;
        uint256 highTicketId;
        /// The same for the tickets after `highTicketId`.
        uint256 nextHighTicketPrice;
        /// Most validator value that counts as stake: every deposit to a validator, and at each
        /// value report the stake plus what it could earn.
        uint256 stakeCap;
        /// The same for the rise of the price. CMU that arrives lowers it, since the validators no longer hold it.
        uint256 priceStakeCap;
        // Last on purpose: PoolDefaults may grow at its end only while no field follows it.
        PoolDefaults params;
    }

    constructor(uint64 genesisTime, uint64 secondsPerSlot, address depositContract_) {
        if (secondsPerSlot == 0) revert ZeroAmount();
        if (depositContract_.codehash != PoolConstants.DEPOSIT_CONTRACT_CODE_HASH) {
            revert InvalidDepositContract(depositContract_);
        }
        GENESIS_TIME = genesisTime;
        SECONDS_PER_SLOT = secondsPerSlot;
        DEPOSIT_CONTRACT = depositContract_;
    }

    function _layout() internal pure returns (Layout storage l) {
        assembly ("memory-safe") {
            l.slot := STORAGE_SLOT
        }
    }
}
