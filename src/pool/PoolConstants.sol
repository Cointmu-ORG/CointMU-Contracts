// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @title PoolConstants
/// @notice Fixed addresses, ids and numbers of the staking pool (spec docs/staking-pool-spec.md).
library PoolConstants {
    /// @notice Hash of the runtime code of the official beacon deposit contract. Its address differs
    ///         per chain, its code does not (test/fixtures/README.md).
    bytes32 internal constant DEPOSIT_CONTRACT_CODE_HASH =
        0x6c029a231254fadb724d63be769f75eedd66362df034a3e663252b49d062a666;
    // System contract (spec 17, verified on the devnet).
    address internal constant WITHDRAWAL_REQUESTS = 0x00000961Ef480Eb55e80D19ad83579A64c007002;

    /// @notice Holder of the dead shares minted from the seed (spec 4.1); it never calls the pool.
    address internal constant DEAD_SHARES_HOLDER = 0x000000000000000000000000000000000000dEaD;

    /// @notice Virtual shares in all share math (D13, OpenZeppelin ERC-4626 offset 3).
    uint256 internal constant VIRTUAL_SHARES = 1e3;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant WEI_PER_GWEI = 1e9;
    /// @notice Unit of `highWaterMark`: wei per 1e18 shares.
    uint256 internal constant PRICE_SCALE = 1e18;
    /// @notice Unit of `priceLimit`: finer than PRICE_SCALE, so rounding stays below 1 wei.
    uint256 internal constant PRICE_LIMIT_SCALE = 1e36;
    /// Differences below 1 / PRICE_ROUNDING of a price are rounding.
    uint256 internal constant PRICE_ROUNDING = 1e9;
    uint256 internal constant YEAR_SECONDS = 365 days;
    uint256 internal constant MAX_PAGE_SIZE = 100;

    // Beacon deposits (spec 10, D5).
    uint64 internal constant PREDEPOSIT_GWEI = 1e9;
    uint64 internal constant STAKE_PER_VALIDATOR_GWEI = 32e9;
    uint256 internal constant PUBKEY_LENGTH = 48;
    uint256 internal constant SIGNATURE_LENGTH = 96;

    // Partial withdrawal cooldown (spec 7.1 rule 8). Electra ignores a full-exit request while the
    // validator has a pending partial withdrawal. A partial becomes withdrawable at its exit epoch
    // (at least current + 1 + MAX_SEED_LOOKAHEAD) plus MIN_VALIDATOR_WITHDRAWABILITY_DELAY.
    uint64 internal constant SLOTS_PER_EPOCH = 32;
    uint64 internal constant MIN_VALIDATOR_WITHDRAWABILITY_DELAY_EPOCHS = 256;
    uint64 internal constant EXIT_EPOCH_LOOKAHEAD_EPOCHS = 5;
    /// Margin for exit churn and the partial-withdrawal sweep; a longer delay falls back to the
    /// dropped-exit path (EXIT_REQUEST_TIMEOUT).
    uint64 internal constant PARTIAL_COOLDOWN_MARGIN_EPOCHS = 27;
    /// Slots after a partial request during which the forced path skips the validator (9 216).
    uint64 internal constant PARTIAL_EXIT_COOLDOWN_SLOTS =
        (MIN_VALIDATOR_WITHDRAWABILITY_DELAY_EPOCHS + EXIT_EPOCH_LOOKAHEAD_EPOCHS + PARTIAL_COOLDOWN_MARGIN_EPOCHS)
            * SLOTS_PER_EPOCH;

    /// Shares requested for withdrawal within this time of the account's last deposit are worth at
    /// most their cost basis (spec 6.1). So a deposit made for rewards already on their way earns
    /// nothing unless it stays.
    uint64 internal constant EARLY_EXIT_WINDOW = 7 days;

    /// Least value of a withdrawal request, unless it takes all free shares (spec 6.1). A tenth of
    /// the default minimum deposit, so filling the queue ties up real CMU.
    uint256 internal constant MIN_WITHDRAWAL = 0.1 ether;

    /// @notice Commission cap of every pool (D2).
    uint16 internal constant MAX_COMMISSION_BPS = 2000;
    /// @notice Time after its eta in which a commission increase can be applied. An older proposal
    ///         expires: people who deposited since then may not know about it.
    uint256 internal constant COMMISSION_APPLY_WINDOW = 14 days;

    // Role ids for setRole and RoleChanged.
    bytes32 internal constant ROLE_OPERATOR = keccak256("OPERATOR");
    bytes32 internal constant ROLE_ORACLE = keccak256("ORACLE");
    bytes32 internal constant ROLE_GUARDIAN = keccak256("GUARDIAN");

    // Parameter ids for setParameter and ParameterChanged.
    bytes32 internal constant PARAM_MIN_DEPOSIT = keccak256("MIN_DEPOSIT");
    bytes32 internal constant PARAM_BUFFER_TARGET_BPS = keccak256("BUFFER_TARGET_BPS");
    bytes32 internal constant PARAM_VETTED_KEY_LIMIT = keccak256("VETTED_KEY_LIMIT");
    bytes32 internal constant PARAM_MAX_REWARD_APR_BPS = keccak256("MAX_REWARD_APR_BPS");
    bytes32 internal constant PARAM_MAX_LOSS_BPS = keccak256("MAX_LOSS_BPS");
    bytes32 internal constant PARAM_MAX_REPORT_GAP = keccak256("MAX_REPORT_GAP");
    bytes32 internal constant PARAM_LOSS_CONFIRM_SLOTS = keccak256("LOSS_CONFIRM_SLOTS");
    bytes32 internal constant PARAM_FORCED_EXIT_DELAY = keccak256("FORCED_EXIT_DELAY");
    bytes32 internal constant PARAM_MIN_EXIT_AGE = keccak256("MIN_EXIT_AGE");
    bytes32 internal constant PARAM_EXIT_REQUEST_TIMEOUT = keccak256("EXIT_REQUEST_TIMEOUT");
    /// Not settable (fixed per pool, plan A9); only names the value in InvalidParameter at init.
    bytes32 internal constant PARAM_COMMISSION_TIMELOCK = keccak256("COMMISSION_TIMELOCK");

    /// Largest duration (seconds) or slot count a parameter may hold, about 136 years. These
    /// values are added to uint64 timestamps and slots; the cap keeps those sums from overflowing.
    uint256 internal constant MAX_DURATION = type(uint32).max;

    /// Highest VETTED_KEY_LIMIT. The forced-exit scan reads two slots per key (about 5 400 gas;
    /// 9.01M at 1 500 keys in the worst case). With Osaka the binding limit is the EIP-7825
    /// transaction gas cap, 2^24 = 16 777 216, below the block gas limit (devnet 60M, mainnet
    /// genesis 30M). 1 500 keys keep the worst case under 60 % of that cap.
    /// It also bounds the key slots in use, exited keys included.
    uint256 internal constant MAX_VETTED_KEY_LIMIT = 1500;
    /// Time an Exited key keeps its slot. Longer than the 7-day timelock, so governance can replace
    /// an oracle that reported a false exit and the next one can undo it. Also longer than the
    /// 8 192 epochs (36.4 days at 12 s slots) for which a slashed validator keeps its balance.
    uint256 internal constant EXITED_KEY_RETENTION = 60 days;

    /// Highest MAX_REWARD_APR_BPS: 2 000 % a year. Full rewards with 64 validators, 6 s slots and
    /// the mainnet preset are about 732 % a year, and they shrink as the stake grows.
    uint256 internal constant MAX_REWARD_APR_BPS_CAP = 200_000;

    /// Most validator ids one report may list, all four lists together (spec 5.3). One id costs
    /// about 21 000 gas in a report (status read and write, pubkey read for the event), so
    /// 1 500 ids (~31.8M) cannot fit the 2^24 transaction gas cap; 300 keep the committee's
    /// forwarding vote under half of it. Larger batches go into continuations.
    uint256 internal constant MAX_VALIDATOR_UPDATES_PER_REPORT = 300;
    /// @dev Withdrawal requests one report finalizes at most (spec 5.3). One finalization costs
    /// about 50 000 gas (request slots, the owner's escrow, the event); 300 ids, 30
    /// finalizations, a commission mint and the splitter hook stay under half of 2^24. The
    /// rest finalize in later reports, continuations included.
    uint256 internal constant MAX_FINALIZATIONS_PER_REPORT = 30;

    /// Slots in one oracle frame (D13: 225 epochs; 7 200 slots on every chain, whatever the slot
    /// time). A report less than one frame after the last value report must be a continuation
    /// (spec 5.3).
    uint64 internal constant FRAME_SLOTS = 225 * SLOTS_PER_EPOCH;

    /// Oldest refSlot `submitReport` accepts, in slots before the current one (spec 5.5): 90 min
    /// at 6 s slots. Far below one frame, so spacing in refSlots is spacing in real time, give
    /// or take this much.
    uint64 internal constant MAX_REPORT_AGE_SLOTS = 900;

    /// A guardian pause ends by itself after this long (spec 12.1): twice the 7-day timelock, so
    /// governance can replace a bad oracle meanwhile. Owner pauses do not end.
    uint64 internal constant GUARDIAN_PAUSE_DURATION = 14 days;
    /// Time after a guardian pause ended before the guardian may pause the same thing again.
    uint64 internal constant GUARDIAN_PAUSE_COOLDOWN = 14 days;

    /// A loss reported for this long applies even if the guardian rejects it each time (spec 5.5).
    /// Longer than the 7-day timelock, so governance can replace a lying oracle first, and shorter
    /// than GUARDIAN_PAUSE_COOLDOWN, so pauses cannot postpone it for ever.
    uint256 internal constant LOSS_SERIES_DURATION = 10 days;
    /// Longest silence between two loss reports of one series.
    uint256 internal constant LOSS_SERIES_MAX_GAP = 3 days;
    /// Once one oracle has reported losses for this long, the next one applies whatever its size and
    /// whatever was rejected in between, so finalization cannot stay blocked. Longer than the 34
    /// days a guardian can delay a steady series by rejecting and pausing (spec 5.5).
    uint256 internal constant MAX_LOSS_UNRESOLVED = 42 days;
    /// Most that one gap between loss reports adds to that time: silence gives no way to skip the
    /// hold. Not the MAX_REPORT_GAP parameter, which could be set too low for the time to run.
    uint256 internal constant MAX_COUNTED_LOSS_GAP = 7 days;

    // Reasons of ReportHeld.
    bytes32 internal constant REASON_MAX_LOSS = keccak256("MAX_LOSS");

    // Checks of ReportOutOfBounds.
    bytes32 internal constant CHECK_REF_SLOT_IN_FUTURE = keccak256("REF_SLOT_IN_FUTURE");
    bytes32 internal constant CHECK_REF_SLOT_TOO_OLD = keccak256("REF_SLOT_TOO_OLD");
    bytes32 internal constant CHECK_PROCESSED_DEPOSITS = keccak256("PROCESSED_DEPOSITS");
    bytes32 internal constant CHECK_EL_RECEIVED = keccak256("EL_RECEIVED");
    bytes32 internal constant CHECK_VALIDATOR_STATUS = keccak256("VALIDATOR_STATUS");
    bytes32 internal constant CHECK_VALIDATOR_ORDER = keccak256("VALIDATOR_ORDER");
    bytes32 internal constant CHECK_SPLIT_CONTINUATION = keccak256("SPLIT_CONTINUATION");
    bytes32 internal constant CHECK_VALIDATOR_COUNT = keccak256("VALIDATOR_COUNT");
}
