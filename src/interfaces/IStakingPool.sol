// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

/// @title IStakingPool
/// @notice One native-CMU staking pool. Users deposit CMU and receive pool shares. An operator
///         runs the pool's validators, whose withdrawal credentials point to this contract.
///         Share price = totalAssets / totalShares. totalAssets comes from on-chain balances plus
///         the validator balances reported by the oracle, never from events.
/// @dev Design spec: docs/staking-pool-spec.md. Units: `assets` are in wei, consensus-layer
///      amounts (`...Gwei`) are in gwei. Validator ids are indexes into this pool's key list,
///      not beacon-chain validator indexes. Shares are not transferable in v1 (decision D6).
interface IStakingPool {
    // ---------------------------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------------------------

    /// @notice Lifecycle of one validator key added by the operator.
    enum ValidatorStatus {
        /// Unused zero value; returned for ids that do not exist.
        None,
        /// Key and pre-deposit signature stored, no CMU sent yet.
        Registered,
        /// Pre-deposit (1 CMU) sent; waiting for the oracle to confirm the credentials.
        Predeposited,
        /// Oracle confirmed the beacon validator uses this pool's withdrawal credentials.
        Confirmed,
        /// Remaining stake sent; the validator is (or will become) active.
        Staked,
        /// A full exit was requested through EIP-7002.
        ExitRequested,
        /// Oracle reported the validator as fully withdrawn.
        Exited,
        /// Removed before staking, or the oracle found foreign credentials (front-run).
        Invalid
    }

    /// @notice One validator key and its pool-side state.
    struct Validator {
        /// BLS public key, 48 bytes.
        bytes pubkey;
        ValidatorStatus status;
        /// Total CMU this pool sent to the deposit contract for this key, in gwei.
        uint64 depositedGwei;
        /// Block timestamp of the last status change.
        uint64 updatedAt;
    }

    /// @notice Lifecycle of a withdrawal request (ticket).
    enum WithdrawalStatus {
        /// Unused zero value; returned for ids that do not exist.
        None,
        /// Shares are escrowed in the pool; waiting for liquidity and the next report. A part may
        /// be paid already.
        Pending,
        /// Value is fixed and CMU is reserved; the owner can claim.
        Finalized,
        /// CMU was paid out.
        Claimed
    }

    /// @notice One withdrawal request.
    struct WithdrawalRequest {
        address owner;
        WithdrawalStatus status;
        /// Shares still escrowed by the request, or burned with its last part.
        uint256 shares;
        /// Value of `shares` at request time, in wei. The final value is never higher.
        uint256 maxAssets;
        /// CMU `claim` pays, in wei: each finalized part adds min(maxAssets, value at
        /// finalization). A claim resets it while the request is pending; a Claimed request keeps
        /// the amount of its last claim.
        uint256 assets;
        /// Sum of maxAssets of all requests up to and including this one, as they were requested,
        /// in wei. Still to be paid ahead of this request = cumulativeMaxAssets - maxAssets -
        /// lastFinalizedCumulativeMaxAssets(), at least 0.
        uint256 cumulativeMaxAssets;
        uint64 requestedAt;
        uint64 finalizedAt;
    }

    /// @notice A user's position, in one call, for the "my position" screen.
    struct Position {
        /// Shares held (excluding shares escrowed in pending withdrawal requests).
        uint256 shares;
        /// Current value of `shares`, in wei.
        uint256 assets;
        /// Principal still in the pool, in wei: deposits minus the cost basis of the shares that
        /// were requested for withdrawal. `assets - costBasis` is the estimated reward
        /// (negative after losses).
        uint256 costBasis;
        /// Shares escrowed in this account's pending requests.
        uint256 pendingWithdrawalShares;
        /// CMU this account can claim right now, in wei (finalized, unclaimed requests).
        uint256 claimableAssets;
        /// Time (Unix seconds) from which a withdrawal request gets the full value: 7 days after
        /// the last deposit; 0 if the account never deposited.
        uint64 fullValueFrom;
        /// What a request for all shares is worth now, in wei: `assets`, or less before
        /// `fullValueFrom` (spec 6.1).
        uint256 withdrawableAssets;
    }

    /// @notice Pool state, in one call, for the "pool detail" screen.
    struct PoolSummary {
        string name;
        address operator;
        uint16 commissionBps;
        /// Pending commission change (0 bps and 0 eta if none).
        uint16 pendingCommissionBps;
        uint64 pendingCommissionEta;
        uint256 totalAssets;
        uint256 totalShares;
        uint256 minDeposit;
        /// Unstaked CMU available for staking or withdrawals, in wei.
        uint256 bufferedAssets;
        /// CMU reserved for finalized, unclaimed withdrawals, in wei. Not part of totalAssets.
        uint256 reservedAssets;
        /// Value of all pending (unfinalized) withdrawal requests at request time, in wei.
        uint256 pendingWithdrawalAssets;
        /// Sum of pool validator balances at the last report, in gwei.
        uint64 clBalanceGwei;
        uint32 stakedValidators;
        /// Validators that are Registered, Predeposited or Confirmed.
        uint32 pendingValidators;
        uint32 exitingValidators;
        uint64 lastReportRefSlot;
        uint64 lastReportTimestamp;
        bool depositsPaused;
        bool reportsPaused;
        /// True while a report that broke a sanity bound waits (deposits and finalization stop).
        bool isReportHeld;
        /// Value above the rise bound at the last report, or above the price limit since, in wei.
        /// Not part of totalAssets.
        uint256 unrecognisedAssets;
        /// True from the first held loss until a value report applies, also after a rejection.
        /// Deposits revert and no request finalizes meanwhile.
        bool isLossUnresolved;
    }

    /// @notice Oracle report for one frame. Consensus-layer values are taken at `refSlot`.
    /// @dev The pool cannot tell beacon withdrawals from other incoming CMU, and they arrive
    ///      without calling code (EIP-4895). `elReceivedWei` is the pool's unaccounted balance at
    ///      the execution block of `refSlot`, so CL and EL figures describe the same moment. CMU
    ///      that arrives after `refSlot` is recognised by the next report.
    struct OracleReport {
        /// Beacon slot the report describes. Must be greater than the last report's.
        uint64 refSlot;
        /// Sum of the balances of all pool validators at refSlot, in gwei.
        uint64 clBalanceGwei;
        /// Cumulative pool deposits the beacon chain has processed by refSlot, in gwei.
        uint64 clProcessedDepositsGwei;
        /// Unaccounted CMU held by the pool at refSlot's execution block, in wei: withdrawals,
        /// fee-recipient rewards and donations. Must be <= the unaccounted balance now.
        uint256 elReceivedWei;
        /// Predeposited validators whose beacon withdrawal credentials equal this pool's.
        /// Each of the four id lists must be strictly increasing (sorted, no duplicates);
        /// confirmed and invalid share no id, nor do exited and dropped. A report that breaks
        /// this, or names an id whose status forbids the change, reverts as a whole
        /// (ReportOutOfBounds or UnknownValidator) and is never held (spec 5.3). The four lists
        /// together hold at most 300 ids (ReportOutOfBounds "VALIDATOR_COUNT"); a larger batch
        /// is split into a value report and continuations (spec 5.3).
        uint256[] confirmedValidatorIds;
        /// Predeposited validators with foreign credentials or an invalid deposit. Also Confirmed ones
        /// that an earlier report listed by mistake.
        uint256[] invalidValidatorIds;
        /// Validators that are fully withdrawn (balance swept to the pool), and slashed ones as soon
        /// as the slashing is seen: their balance still counts in clBalanceGwei (spec 5.8).
        uint256[] exitedValidatorIds;
        /// ExitRequested validators still active `EXIT_REQUEST_TIMEOUT` after the request: the
        /// beacon chain dropped it. They return to Staked so they can be picked again. Also Exited
        /// ones that an earlier report listed by mistake.
        uint256[] droppedExitValidatorIds;
        /// Finalize pending requests up to and including this id (0 = finalize none), at most 30
        /// per report (MAX_FINALIZATIONS_PER_REPORT); the rest wait for a later report. The oracle
        /// sends 0 while a large slashing penalty is still to come (spec 5.8).
        uint256 finalizeUpToRequestId;
    }

    // ---------------------------------------------------------------------------------------
    // Events: deposits and withdrawals (history screen)
    // ---------------------------------------------------------------------------------------

    /// @notice CMU was deposited and shares were minted.
    event Deposited(address indexed account, uint256 assets, uint256 shares);

    /// @notice A withdrawal request was created; `shares` moved into escrow.
    event WithdrawalRequested(uint256 indexed requestId, address indexed owner, uint256 shares, uint256 maxAssets);

    /// @notice A pending request was finalized: its shares were burned and `assets` reserved. Parts
    ///         finalized earlier are not in `assets` (WithdrawalPartlyFinalized).
    event WithdrawalFinalized(uint256 indexed requestId, address indexed owner, uint256 assets);

    /// @notice The buffer covered only a part of the oldest pending request: `assets` are reserved
    ///         and can be claimed. The request stays pending for at most `remainingMaxAssets`.
    event WithdrawalPartlyFinalized(
        uint256 indexed requestId, address indexed owner, uint256 assets, uint256 remainingMaxAssets
    );

    /// @notice A finalized request, or a finalized part of a pending one, was paid out.
    event WithdrawalClaimed(uint256 indexed requestId, address indexed owner, uint256 assets);

    // ---------------------------------------------------------------------------------------
    // Events: accounting
    // ---------------------------------------------------------------------------------------

    /// @notice An oracle report was applied.
    /// @param rewards Change in pool value over the frame, in wei; negative for losses
    ///        (slashing, penalties). Excludes user deposits and withdrawals.
    /// @param commissionShares Shares minted to the commission recipient (0 on losses or below
    ///        the high-water mark).
    /// @param unrecognisedAssets Value above the rise bound, in wei, left out of `totalAssets`;
    ///        later reports recognise it within the bound, or a loss uses it up first.
    event ReportApplied(
        uint64 indexed refSlot,
        uint64 clBalanceGwei,
        int256 rewards,
        uint256 commissionShares,
        uint256 unrecognisedAssets,
        uint256 totalAssets,
        uint256 totalShares
    );

    /// @notice A report broke the loss bound and was held instead of applied.
    /// @param reportHash keccak256(abi.encode(report)); `confirmHeldReport` must match it.
    /// @param reason keccak256("MAX_LOSS"), the only reason.
    event ReportHeld(uint64 indexed refSlot, bytes32 reportHash, bytes32 reason, uint256 value, uint256 limit);

    /// @notice A held report was applied: confirmed by the guardian or owner, or a loss
    ///         confirmed by a later report or reported for 10 days.
    event HeldReportConfirmed(uint64 indexed refSlot, address indexed by);

    /// @notice A held report was discarded by the guardian or owner.
    event HeldReportRejected(uint64 indexed refSlot, address indexed by);

    // ---------------------------------------------------------------------------------------
    // Events: validators
    // ---------------------------------------------------------------------------------------

    /// @notice The operator added a key.
    event ValidatorAdded(uint256 indexed validatorId, bytes pubkey);

    /// @notice A key was removed before staking, or marked invalid by the oracle.
    event ValidatorInvalidated(uint256 indexed validatorId, bytes pubkey);

    /// @notice CMU was sent to the deposit contract for a key. `isPredeposit` is true for the
    ///         first 1 CMU deposit.
    event ValidatorDeposited(uint256 indexed validatorId, bytes pubkey, uint64 amountGwei, bool isPredeposit);

    /// @notice The oracle confirmed the key's beacon withdrawal credentials point to this pool.
    event ValidatorConfirmed(uint256 indexed validatorId, bytes pubkey);

    /// @notice A full exit was requested through EIP-7002.
    /// @param isForced True when triggered permissionlessly by the withdrawal-queue rule.
    event ValidatorExitRequested(uint256 indexed validatorId, bytes pubkey, bool isForced, uint256 feePaid);

    /// @notice A partial withdrawal was requested through EIP-7002 (0x02 validators only).
    event PartialWithdrawalRequested(uint256 indexed validatorId, bytes pubkey, uint64 amountGwei, uint256 feePaid);

    /// @notice The oracle reported the validator as fully withdrawn.
    event ValidatorExited(uint256 indexed validatorId, bytes pubkey);

    /// @notice The oracle reported that the beacon chain dropped an exit request; the validator
    ///         is Staked again.
    event ValidatorExitDropped(uint256 indexed validatorId, bytes pubkey);

    // ---------------------------------------------------------------------------------------
    // Events: governance
    // ---------------------------------------------------------------------------------------

    /// @notice The operator proposed a commission increase; it applies at `eta`.
    event CommissionChangeProposed(uint16 newBps, uint64 eta);

    /// @notice The commission changed (a decrease applies at once).
    event CommissionChanged(uint16 oldBps, uint16 newBps);

    /// @notice The owner cancelled a pending commission change.
    event CommissionChangeCancelled(uint16 cancelledBps);

    /// @notice The address that receives commission shares changed.
    event CommissionRecipientChanged(address indexed oldRecipient, address indexed newRecipient);

    /// @notice A role address changed. `role` is keccak256 of "OPERATOR", "ORACLE" or
    ///         "GUARDIAN".
    event RoleChanged(bytes32 indexed role, address indexed oldAccount, address indexed newAccount);

    /// @notice A numeric parameter changed. `parameter` is keccak256 of its name, for example
    ///         "MIN_DEPOSIT", "BUFFER_TARGET_BPS", "VETTED_KEY_LIMIT", "MAX_REWARD_APR_BPS",
    ///         "MAX_LOSS_BPS", "MAX_REPORT_GAP", "LOSS_CONFIRM_SLOTS", "FORCED_EXIT_DELAY",
    ///         "MIN_EXIT_AGE" or "EXIT_REQUEST_TIMEOUT".
    event ParameterChanged(bytes32 indexed parameter, uint256 oldValue, uint256 newValue);

    /// @notice Deposits and staking were paused or unpaused.
    event DepositsPausedSet(address indexed by, bool isPaused);

    /// @notice Oracle reports were paused or unpaused.
    event ReportsPausedSet(address indexed by, bool isPaused);

    // ---------------------------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------------------------

    /// @notice The caller does not hold the role the function requires.
    error Unauthorized(address caller);
    /// @notice A required address argument was zero.
    error ZeroAddress();
    /// @notice The code at `account` is not the official beacon deposit contract.
    error InvalidDepositContract(address account);
    /// @notice A required amount argument was zero.
    error ZeroAmount();
    /// @notice `deposit` received less than `minDeposit`.
    error DepositTooSmall(uint256 amount, uint256 minimum);
    /// @notice Deposits and staking are paused.
    error DepositsPaused();
    /// @notice A partial withdrawal is worth less than the minimum (0.1 CMU).
    error WithdrawalTooSmall(uint256 amount, uint256 minimum);
    /// @notice A held report blocks deposits and finalization until it is resolved.
    error ReportIsHeld(uint64 refSlot);
    /// @notice No report is held.
    error NoHeldReport();
    /// @notice Deposits stay closed after a rejected loss until a value report applies.
    ///         `firstRefSlot` is the first report of that loss.
    error LossUnresolved(uint64 firstRefSlot);
    /// @notice The report passed to `confirmHeldReport` is not the held one.
    error HeldReportMismatch(bytes32 heldHash, bytes32 givenHash);
    /// @notice The deposit would mint zero shares.
    error ZeroShares();
    /// @notice Oracle reports are paused.
    error ReportsPaused();
    /// @notice The guardian's last pause of this kind still runs, or ended less than 14 days ago.
    error GuardianPauseCooldown(uint64 availableAt);
    /// @notice The account holds fewer free shares than requested.
    error InsufficientShares(uint256 available, uint256 requested);
    /// @notice No withdrawal request has this id.
    error UnknownRequest(uint256 requestId);
    /// @notice The caller does not own this withdrawal request.
    error NotRequestOwner(uint256 requestId, address caller);
    /// @notice The request is not in the status the call needs.
    error InvalidRequestStatus(uint256 requestId, WithdrawalStatus status);
    /// @notice Sending CMU (a claim payout or a fee refund) failed.
    error TransferFailed(address recipient, uint256 amount);
    /// @notice A commission above the hard cap.
    error CommissionAboveCap(uint16 bps, uint16 cap);
    /// @notice No commission change is pending.
    error NoPendingCommission();
    /// @notice The pending commission change cannot apply before `eta`.
    error CommissionTimelockActive(uint64 eta);
    /// @notice The increase was not applied within 14 days of its eta; propose it again.
    error CommissionProposalExpired(uint256 expiredAt);
    /// @notice A key was not 48 bytes or a signature was not 96 bytes.
    error InvalidKeyData(uint256 index);
    /// @notice The pubkey was already added to this pool.
    error DuplicatePubkey(bytes pubkey);
    /// @notice Adding keys would exceed the owner-set vetted key limit.
    error VettedKeyLimitExceeded(uint256 limit);
    /// @notice No validator has this id.
    error UnknownValidator(uint256 validatorId);
    /// @notice The validator is not in the status the call needs.
    error InvalidValidatorStatus(uint256 validatorId, ValidatorStatus status);
    /// @notice Not enough buffered CMU, after the withdrawal reserve, for this deposit.
    error InsufficientBuffer(uint256 available, uint256 needed);
    /// @notice The report's refSlot is not newer than the last applied report.
    error StaleReport(uint64 refSlot, uint64 lastRefSlot);
    /// @notice A report failed a structural check and was rejected. `check` names it, for
    ///         example keccak256("REF_SLOT_IN_FUTURE"), keccak256("REF_SLOT_TOO_OLD"),
    ///         keccak256("PROCESSED_DEPOSITS") or
    ///         keccak256("EL_RECEIVED"), or keccak256("SPLIT_CONTINUATION") for a report within
    ///         one frame of the last value report that is not a continuation (spec 5.3; `value`
    ///         is its refSlot, `limit` the first slot a value report may use). A loss
    ///         above the bound holds the report instead.
    error ReportOutOfBounds(bytes32 check, uint256 value, uint256 limit);
    /// @notice The current EIP-7002 fee is above the caller's `maxFeePerRequest`.
    error ExitFeeAboveLimit(uint256 fee, uint256 maxFee);
    /// @notice msg.value does not cover the EIP-7002 fees; pool funds never pay them.
    error InsufficientFeeValue(uint256 required, uint256 sent);
    /// @notice The call to the EIP-7002 withdrawal request contract failed.
    error ExitRequestFailed(uint256 validatorId);
    /// @notice Forced exits are not allowed now. If the queue is covered or still too young,
    ///         `eligibleAt` is `forcedExitEligibleAt()`. If every Staked validator is too young,
    ///         or those with the fewest dropped requests are in the partial cooldown, it is the
    ///         earliest time one becomes selectable (Unix seconds), or 0 if there is no Staked
    ///         validator.
    error ForcedExitNotAllowed(uint64 eligibleAt);
    /// @notice A partial withdrawal while pending withdrawals exceed the buffer plus exits in
    ///         flight (32 CMU each). The beacon chain ignores a full exit while a partial is
    ///         pending, so partials would hold exits back. `shortfall` is the uncovered amount.
    error WithdrawalQueueUncovered(uint256 shortfall);
    /// @notice `deposit` while the pool cannot pay every pending ticket its `maxAssets`: a loss after
    ///         the requests. Open again when those tickets are finalized or rewards made up for it.
    error TicketsNotCovered();
    /// @notice `depositAndStake` while buffer and exits in flight cover the queue: use `deposit`.
    error WithdrawalQueueCovered();
    /// @notice `depositAndStake` needs exactly the missing stake of every listed key.
    error WrongStakeValue(uint256 required, uint256 provided);
    /// @notice A pagination limit above the maximum page size.
    error PageLimitTooLarge(uint256 limit, uint256 max);
    /// @notice `setParameter` or `setRole` got a name it does not know.
    error UnknownParameter(bytes32 parameter);
    /// @notice `setParameter` got a value out of range for that parameter.
    error InvalidParameter(bytes32 parameter, uint256 value);

    // ---------------------------------------------------------------------------------------
    // Users
    // ---------------------------------------------------------------------------------------

    /// @notice Deposits msg.value CMU and mints shares to the caller at the current share price.
    /// @dev Works while reports are paused; reverts while deposits are paused or a report is
    ///      held. The share price only moves at reports, so a deposit always gets the fair price
    ///      of its block. Shares round down; reverts with ZeroShares if none would be minted.
    /// @return shares Shares minted.
    function deposit() external payable returns (uint256 shares);

    /// @notice Moves `shares` from the caller into escrow and opens a withdrawal request. The
    ///         request stops earning rewards now and keeps bearing losses until finalization:
    ///         its final value is min(value now, value at finalization). Within 7 days of the
    ///         caller's last deposit it is also at most the cost basis of `shares`.
    /// @dev Never paused. `maxAssets` rounds down; reverts with ZeroAmount if it is zero, and with
    ///      WithdrawalTooSmall below 0.1 CMU unless `shares` is the caller's whole free balance.
    ///      Shares minted as commission are exempt.
    /// @return requestId Id of the new request.
    function requestWithdraw(uint256 shares) external returns (uint256 requestId);

    /// @notice Pays a finalized request, or the finalized part of a pending one, to its owner (the
    ///         caller).
    /// @dev Never paused. Only the request owner can claim.
    /// @return assets CMU paid, in wei.
    function claim(uint256 requestId) external returns (uint256 assets);

    // ---------------------------------------------------------------------------------------
    // Operator
    // ---------------------------------------------------------------------------------------

    /// @notice Adds validator keys. Each signature must be the BLS deposit signature over
    ///         (pubkey, withdrawalCredentials(), 1 CMU), the pre-deposit message.
    /// @dev The pool builds the withdrawal credentials and the deposit data root itself; the
    ///      operator cannot supply either. Reverts above the vetted key limit. A removed key's id is
    ///      given to a new key, so follow ValidatorAdded instead of assuming one key per id.
    function addValidators(bytes[] calldata pubkeys, bytes[] calldata signatures) external;

    /// @notice Marks Registered keys Invalid so they are never deposited, or clears keys that a
    ///         report marked Exited at least 60 days ago. Their ids go to new keys; the keys
    ///         themselves cannot be added again.
    function removeValidators(uint256[] calldata validatorIds) external;

    /// @notice Sends the 1 CMU pre-deposit for Registered keys. At most 1 CMU per key is at risk
    ///         if the operator front-ran the key with foreign credentials.
    function predeposit(uint256[] calldata validatorIds) external;

    /// @notice Sends the rest of the stake for Confirmed keys from the buffer, so each reaches
    ///         `stakePerValidatorGwei()`. Reverts if the buffer would fall below what pending
    ///         withdrawals and the buffer target need.
    function stake(uint256[] calldata validatorIds) external;

    /// @notice Requests full exits through EIP-7002. Operator or owner. msg.value pays the
    ///         request fees (never pool funds); the rest is refunded. ExitRequested and Exited
    ///         validators may be requested again (the beacon chain drops requests it cannot apply
    ///         without reverting here); EXIT_REQUEST_TIMEOUT still counts from the first request.
    ///         A Staked validator younger than `MIN_EXIT_AGE`, or with a recent partial withdrawal,
    ///         stays Staked: the beacon chain would ignore the request (spec 7.1 rule 9).
    /// @param maxFeePerRequest Highest fee per request the caller accepts.
    function requestValidatorExits(uint256[] calldata validatorIds, uint256 maxFeePerRequest) external payable;

    /// @notice Requests a partial withdrawal of `amountGwei` above the 32 CMU activation balance
    ///         through EIP-7002 (0x02 validators only). Operator or owner. msg.value pays the fee
    ///         (never pool funds); the rest is refunded. Reverts `WithdrawalQueueUncovered` while
    ///         pending withdrawals exceed the buffer plus exits in flight (spec 7.1 rule 7).
    function requestPartialWithdrawal(uint256 validatorId, uint64 amountGwei, uint256 maxFee) external payable;

    /// @notice Proposes a new commission. A decrease applies at once; an increase applies after
    ///         `commissionTimelock()` via `applyCommission`.
    function proposeCommission(uint16 newBps) external;

    /// @notice Applies a pending commission increase, from its eta until 14 days later. Anyone can
    ///         call.
    function applyCommission() external;

    // ---------------------------------------------------------------------------------------
    // Permissionless safety valve
    // ---------------------------------------------------------------------------------------

    /// @notice Requests full exits through EIP-7002 when the oldest pending withdrawal request is
    ///         older than `forcedExitDelay()` and buffer plus exits already in flight cannot cover
    ///         the queue. The pool picks the Staked validators with the lowest ids that were staked
    ///         at least `MIN_EXIT_AGE` ago; at most `min(maxValidators, forcedExitCount())`.
    ///         msg.value pays the fees, never pool funds; the rest is refunded. Not reimbursed.
    /// @dev Lets users get their CMU back without trusting the operator to exit validators.
    ///      Validators already exiting count against the shortfall, so repeated calls cannot exit
    ///      more than the queue needs.
    function triggerForcedExits(uint256 maxValidators, uint256 maxFeePerRequest) external payable;

    /// @notice Deposits msg.value like `deposit` and sends it straight to Confirmed keys as their
    ///         missing stake. Anyone, but only while the withdrawal queue is uncovered.
    /// @dev A key with only its pre-deposit cannot exit, and `stake` may not use CMU that the queue
    ///      needs. This lets such keys reach 32 CMU, so their exit returns the pre-deposit too.
    /// @param validatorIds Confirmed keys. msg.value must be their missing stake exactly.
    /// @return shares Shares minted.
    function depositAndStake(uint256[] calldata validatorIds) external payable returns (uint256 shares);

    // ---------------------------------------------------------------------------------------
    // Oracle
    // ---------------------------------------------------------------------------------------

    /// @notice Applies a report: updates accounting, mints commission, records validator status
    ///         changes and finalizes withdrawal requests up to `finalizeUpToRequestId` while
    ///         liquidity allows, at most 30 per report.
    ///         A report whose net change breaks the rise bound applies up to the bound; the rest
    ///         stays out of `totalAssets` until later reports (`unrecognisedAssets`). A report
    ///         that breaks the loss bound is held instead (ReportHeld). A held loss is applied when a later report, at least
    ///         `LOSS_CONFIRM_SLOTS` after the first held refSlot, also breaks the loss bound by
    ///         about as much: at most `MAX_LOSS_BPS` of the pool more than the loss that opened
    ///         the window. A larger loss is held with a window of its own.
    ///         The refSlot may be at most 900 slots old (ReportOutOfBounds "REF_SLOT_TOO_OLD").
    ///         Within one frame (7 200 slots) of the last value report, applied or held, only a
    ///         continuation is accepted: the stored CL figures and `elReceivedWei` 0, so only
    ///         validator statuses move; it reverts ReportIsHeld while a report is held (spec 5.3).
    /// @dev When it mints commission shares, it then calls
    ///      `ICommissionSplitter(commissionRecipient()).onCommissionMinted(operator(), shares)`,
    ///      so the commission is attributed to the operator, ratio and treasury of this report
    ///      (spec 9.1). `confirmHeldReport` does the same.
    function submitReport(OracleReport calldata report) external;

    /// @notice Applies the held report, skipping the value bounds and the age limit.
    ///         Guardian or owner. Reverts ReportsPaused while reports are paused.
    /// @param report Must hash to the held report hash.
    function confirmHeldReport(OracleReport calldata report) external;

    /// @notice Discards the held report. Guardian or owner; open while reports are paused.
    ///         Deposits stay closed and no request finalizes until a value report applies. A loss
    ///         of about the same size that the oracle keeps reporting for 10 days, with at most 3
    ///         days between reports, applies without a further hold; so does any loss reported 42
    ///         days after the first one.
    function rejectHeldReport() external;

    // ---------------------------------------------------------------------------------------
    // Guardian and owner
    // ---------------------------------------------------------------------------------------

    /// @notice Pauses deposit, addValidators, predeposit and stake. Guardian or owner. The
    ///         guardian's pause ends after 14 days; the guardian may pause again 14 days after
    ///         that (GuardianPauseCooldown before). The owner's pause has no end.
    function pauseDeposits() external;

    /// @notice Ends the owner's and the guardian's pause of deposits and staking. Owner only.
    function unpauseDeposits() external;

    /// @notice Pauses submitReport and confirmHeldReport, for a suspected oracle compromise.
    ///         Guardian or owner, with the same limits on the guardian as `pauseDeposits`.
    function pauseReports() external;

    /// @notice Ends the owner's and the guardian's pause of reports. Owner only.
    function unpauseReports() external;

    /// @notice Cancels a pending commission increase. Owner only.
    function cancelCommission() external;

    /// @notice Sets the address that receives commission shares. Owner only.
    /// @dev Must be a commission splitter (ICommissionSplitter): reports that mint commission
    ///      call its `onCommissionMinted`, and revert if that call reverts.
    function setCommissionRecipient(address recipient) external;

    /// @notice Replaces the operator, oracle or guardian. Owner only.
    /// @param role keccak256 of "OPERATOR", "ORACLE" or "GUARDIAN". A new guardian ends the old
    ///        one's pauses and starts without a cooldown. Setting the oracle, also to the same
    ///        address, restarts every clock that lets a reported loss apply (spec 5.5); an
    ///        unresolved loss stays unresolved.
    /// @dev A new operator also cancels the old one's pending commission increase, and earns
    ///      commission from the next report on. Commission minted before
    ///      stays attributed to the old operator in the splitter (spec 9.1); nothing to settle.
    function setRole(bytes32 role, address account) external;

    /// @notice Sets a numeric parameter (see ParameterChanged). Owner only.
    function setParameter(bytes32 parameter, uint256 value) external;

    // ---------------------------------------------------------------------------------------
    // Views: share accounting
    // ---------------------------------------------------------------------------------------

    /// @notice Pool value backing all shares, in wei: buffered + CL balance at the last report +
    ///         deposits in flight to the beacon chain. Excludes reserved and unreported CMU.
    function totalAssets() external view returns (uint256);

    /// @notice All shares in existence, including shares escrowed in pending requests.
    function totalShares() external view returns (uint256);

    /// @notice Free shares of `account` (excluding escrowed shares).
    function sharesOf(address account) external view returns (uint256);

    /// @notice Value of `shares` at the current share price, in wei (rounded down). While tickets
    ///         are pending, the price counts what they gave up for the free shares (spec 4.2).
    function convertToAssets(uint256 shares) external view returns (uint256);

    /// @notice Shares that `assets` buys at the current share price (rounded down).
    function convertToShares(uint256 assets) external view returns (uint256);

    /// @notice Minimum deposit, in wei.
    function minDeposit() external view returns (uint256);

    /// @notice Pool state in one call (pool detail screen).
    function poolSummary() external view returns (PoolSummary memory);

    /// @notice A user's position in one call (my position screen).
    function positionOf(address account) external view returns (Position memory);

    // ---------------------------------------------------------------------------------------
    // Views: withdrawals
    // ---------------------------------------------------------------------------------------

    /// @notice One withdrawal request.
    function getWithdrawalRequest(uint256 requestId) external view returns (WithdrawalRequest memory);

    /// @notice Request ids of `account`, newest first, paginated.
    function withdrawalRequestIdsOf(address account, uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory requestIds, uint256 total);

    /// @notice Highest finalized request id (requests finalize in id order).
    function lastFinalizedRequestId() external view returns (uint256);

    /// @notice cumulativeMaxAssets of the last finalized request (0 if none).
    function lastFinalizedCumulativeMaxAssets() external view returns (uint256);

    /// @notice Id the next request will get.
    function nextRequestId() external view returns (uint256);

    /// @notice Timestamp after which `triggerForcedExits` is allowed, or 0 if no request is
    ///         pending.
    function forcedExitEligibleAt() external view returns (uint64);

    /// @notice How long the oldest pending request must wait before forced exits are allowed,
    ///         in seconds.
    function forcedExitDelay() external view returns (uint64);

    /// @notice Validators `triggerForcedExits` would exit now (0 if not allowed).
    function forcedExitCount() external view returns (uint256);

    /// @notice Current EIP-7002 fee per request, in wei, read from the system contract.
    function exitRequestFee() external view returns (uint256);

    // ---------------------------------------------------------------------------------------
    // Views: oracle and share-price guards
    // ---------------------------------------------------------------------------------------

    /// @notice The held report, if any (`reportHash` 0 if none). `firstHeldRefSlot` starts the
    ///         loss confirmation window.
    function heldReport()
        external
        view
        returns (bytes32 reportHash, uint64 refSlot, uint64 firstHeldRefSlot, bytes32 reason);

    /// @notice Shares minted at creation to an unspendable address (inflation guard).
    function deadShares() external view returns (uint256);

    /// @notice Virtual shares added to totalShares in share math (inflation guard).
    function virtualShares() external view returns (uint256);

    // ---------------------------------------------------------------------------------------
    // Views: validators
    // ---------------------------------------------------------------------------------------

    /// @notice 0x02 withdrawal credentials of this pool: 0x02 ++ 11 zero bytes ++ address(this).
    function withdrawalCredentials() external view returns (bytes32);

    /// @notice The beacon deposit contract all deposits go to. Fixed in the implementation, so it can
    ///         also be read from the implementation itself.
    function depositContract() external view returns (address);

    /// @notice CMU each validator is staked up to, in gwei (32 CMU in v1).
    function stakePerValidatorGwei() external view returns (uint64);

    /// @notice Number of keys ever added (ids are 0 .. validatorCount - 1).
    function validatorCount() external view returns (uint256);

    /// @notice One validator.
    function getValidator(uint256 validatorId) external view returns (Validator memory);

    /// @notice Validators by id range, paginated.
    function getValidators(uint256 offset, uint256 limit) external view returns (Validator[] memory validators);

    // ---------------------------------------------------------------------------------------
    // Views: governance
    // ---------------------------------------------------------------------------------------

    /// @notice Display name of the pool.
    function name() external view returns (string memory);

    /// @notice Current commission on rewards, in basis points.
    function commissionBps() external view returns (uint16);

    /// @notice Hard cap on the commission, in basis points. Immutable.
    function maxCommissionBps() external view returns (uint16);

    /// @notice Delay before a commission increase applies, in seconds.
    function commissionTimelock() external view returns (uint64);

    /// @notice Pending commission change; (0, 0) if none.
    function pendingCommission() external view returns (uint16 bps, uint64 eta);

    /// @notice Receiver of commission shares: the commission splitter (ICommissionSplitter, D9).
    function commissionRecipient() external view returns (address);

    /// @notice Share price below which no commission is charged, in wei per 1e18 shares.
    function highWaterMark() external view returns (uint256);

    function owner() external view returns (address);

    function operator() external view returns (address);

    function oracle() external view returns (address);

    function guardian() external view returns (address);

    /// @notice When the guardian's last pause of each kind ends or ended (Unix seconds); 0 = none
    ///         since the guardian was set. No event marks the end of a pause.
    function guardianPauseEnds() external view returns (uint64 depositsPauseEnd, uint64 reportsPauseEnd);

    function depositsPaused() external view returns (bool);

    function reportsPaused() external view returns (bool);

    /// @notice The registry that created this pool.
    function registry() external view returns (address);
}
