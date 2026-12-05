# CointMU staking pool: spec and ABI

| | |
|---|---|
| Status | **Design only.** No implementation, no deployment. |
| Date | 2026-12-05 |
| Interfaces | [`src/interfaces/IStakingPool.sol`](../src/interfaces/IStakingPool.sol), [`src/interfaces/IStakingPoolRegistry.sol`](../src/interfaces/IStakingPoolRegistry.sol) |
| Compiler | solc `0.8.39`, `evm_version = "osaka"` (see [Compiler](#16-compiler-and-evm-version)) |
| Test chain | CointMU PoS devnet, chain `19129`, Fulu/Osaka (Fusaka) from genesis |
| Decisions for Rizki | [Section 15](#15-open-decisions) (D1 to D14) |

## 1. Summary

Users deposit native CMU into a pool and receive **shares**. An **operator** runs the pool's
validators. The validators' withdrawal credentials point to the **pool contract**, so every exit
and every reward skim lands in the pool, never with the operator. The operator earns a
**commission** in basis points, taken only from rewards. A **registry** creates pools and lists
them for the app's Delegate screens.

```
share price = totalAssets / totalShares
totalAssets = bufferedAssets + reported validator balances + deposits in flight to the beacon chain
```

The pool cannot see the beacon chain. An **oracle** reports validator balances once per frame,
within on-chain sanity bounds. Users withdraw through a **queue**: `requestWithdraw(shares)`
opens a ticket, a report finalizes it once there is liquidity, then `claim(ticketId)` pays out.
If the operator does not exit validators to fund the queue, **anyone** can trigger exits through
EIP-7002 after a delay.

### Goals

- Non-custodial towards the operator: the operator can never move user CMU. At worst they can
  lose rewards (downtime) or one pre-deposit per key (1 CMU).
- Withdrawals keep working when deposits are paused and when the operator disappears.
- Accounting from balances, not events, because beacon withdrawals arrive without running code
  (EIP-4895).
- One read call per Delegate screen (pool list, pool detail, my position).

### Non-goals (v1)

- Implementation, tests, deployment, oracle software. This document and the two interfaces only.
- Liquid staking token (shares are not transferable in v1, see D6).
- Permissionless operators and operator bonds (D7, D8).
- MEV or fee-recipient enforcement on-chain (D10).
- Changes to chain 1912 (PoW). This targets the CointMU PoS network and its devnet.

## 2. Architecture

```mermaid
flowchart LR
    U[User] -- "deposit / requestWithdraw / claim" --> P[StakingPool<br/>BeaconProxy]
    OP[Operator] -- "addValidators / predeposit / stake / exits" --> P
    OR[Oracle] -- "submitReport" --> P
    G[Guardian multisig] -- "pause" --> P
    TL[Owner: TimelockController] -- "params, roles, unpause" --> P
    TL -- "createPool / status" --> R[StakingPoolRegistry]
    TL -- "upgradeTo" --> B[UpgradeableBeacon]
    R -- "deploys" --> P
    P -. "implementation()" .-> B
    P -- "deposit()" --> DC[Deposit contract<br/>0x0000…219ab5…7705Fa]
    P -- "exit / partial request" --> WR[EIP-7002 contract<br/>0x0000…0961Ef…c007002]
    CL[(Beacon chain)] -. "withdrawals, no code run<br/>(EIP-4895)" .-> P
    APP[CointMU App / Mobile / CLI] -- "views + events" --> R
    APP -- "views + events" --> P
```

Each pool is a `BeaconProxy`. Its address is fixed forever, because it is baked into the
withdrawal credentials of every validator the pool funds.

## 3. Roles

| Role | Who (proposal) | Can | Cannot |
|---|---|---|---|
| Owner | `TimelockController`, proposer = team multisig | Set parameters and roles, unpause, cancel a commission increase, set the commission recipient, request exits, create pools, upgrade (via the beacon) | Act without the timelock delay |
| Guardian | Team multisig, no timelock | `pauseDeposits`, `pauseReports`; cancel queued timelock operations (canceller role) | Unpause, move funds, change parameters |
| Operator | One per pool, chosen at creation | Add or remove keys, pre-deposit, stake, request exits and partial withdrawals, propose commission | Move CMU anywhere but the deposit contract; raise commission without the timelock or above the cap |
| Oracle | Committee contract (devnet: one EOA), D3 | `submitReport` within bounds | Move CMU; skip the bounds |
| Commission recipient | D9 | Receives commission as shares, withdraws like any user | Anything else |
| Anyone | | `deposit`, `requestWithdraw`, `claim` (own tickets), `applyCommission`, `triggerForcedExits` when eligible | |

Roles are single addresses (`owner()`, `operator()`, `oracle()`, `guardian()`). The oracle
address can be a committee contract; the pool only checks `msg.sender == oracle`.

## 4. Deposit

```mermaid
sequenceDiagram
    actor U as User
    participant P as StakingPool
    U->>P: deposit() {value: amount}
    P->>P: require !depositsPaused, amount >= minDeposit
    P->>P: shares = amount * (totalShares + V) / (totalAssets + 1)
    P->>P: mint shares, bufferedAssets += amount, costBasis[U] += amount
    P-->>U: emit Deposited(U, amount, shares)
```

- `deposit() payable returns (uint256 shares)`. Reverts with `DepositTooSmall` below
  `minDeposit` (D1) and with `DepositsPaused` while paused.
- Shares round **down**, in favour of the pool. `V` is a virtual-share offset (OpenZeppelin
  ERC-4626 style, for example `10**3`). It keeps the first-depositor inflation attack
  unprofitable even when `totalShares` is tiny.
- The share price only moves when a report is applied. Between reports a deposit always gets
  that price, so `deposit` needs no slippage parameter.
- CMU sent with a plain transfer is rejected: `receive()` reverts and points the sender to
  `deposit()`. Beacon withdrawals and fee-recipient payouts still arrive, because they run no
  code.
- Deposits stay in the **buffer** until the operator stakes them (section 10).

The pool is not ERC-4626: the asset is native CMU and redemption is asynchronous. ERC-7540
(asynchronous vaults) also assumes an ERC-20 asset. The view names (`convertToAssets`,
`convertToShares`) follow ERC-4626 so they are familiar.

## 5. Accounting: totalAssets and the oracle

### 5.1 Why balances, not events

Beacon withdrawals (exits and reward skims) are credited to the withdrawal address by the
protocol (EIP-4895). They do **not** call `receive()` and emit no event. Priority fees paid to a
fee recipient behave the same. So the pool cannot count incoming CMU as it arrives. Instead it
compares its real balance with what it has already accounted for:

```
unaccounted = address(this).balance - accountedBalance
```

`accountedBalance` changes only through the pool's own code: it goes up on deposits and when a
report recognises `elReceivedWei`, and down on beacon deposits and claims.

### 5.2 Formula

| Term | Source | Meaning |
|---|---|---|
| `bufferedAssets` | on-chain | `accountedBalance - reservedAssets`. Unstaked CMU |
| `reservedAssets` | on-chain | CMU set aside for finalized, unclaimed tickets. **Not** in totalAssets |
| `clBalance` | last report | Sum of pool validator balances at `refSlot`, gwei × 1e9 |
| `inFlight` | on-chain + report | `(totalDepositedGwei - clProcessedDepositsGwei) * 1e9`: sent to the deposit contract, not yet seen by the beacon chain |

```
totalAssets = bufferedAssets + clBalance + inFlight
```

Value moves between the terms without changing the total:

- Deposit processed by the beacon chain: `inFlight` falls, `clBalance` rises by the same amount.
- Exit or partial withdrawal: `clBalance` falls; `elReceivedWei` brings the same amount into
  `bufferedAssets`.
- Rewards: `clBalance` grows (0x02 compounding) or `elReceivedWei` brings skims and fees.
- Losses (penalties, slashing): `clBalance` shrinks.

### 5.3 Report

`submitReport(OracleReport)` takes, for one frame:

| Field | Meaning |
|---|---|
| `refSlot` | Beacon slot the report describes; strictly increasing |
| `clBalanceGwei` | Sum of balances of all pool validators at `refSlot` |
| `clProcessedDepositsGwei` | Cumulative pool deposits the beacon chain has processed by `refSlot` |
| `elReceivedWei` | The pool's `unaccounted` balance **at the execution block of `refSlot`** |
| `confirmedValidatorIds` | Pre-deposited keys whose beacon credentials equal `withdrawalCredentials()` |
| `invalidValidatorIds` | Pre-deposited keys with foreign credentials or an invalid deposit |
| `exitedValidatorIds` | Validators whose full balance has been swept to the pool |
| `finalizeUpToRequestId` | Finalize tickets up to this id, liquidity permitting |

`elReceivedWei` is taken at `refSlot`, not at the time of the report transaction, to avoid double
counting. Suppose a validator's balance `B` is in `clBalance` at `refSlot` and is swept to the
pool before the report lands. If the pool counted its balance at report time, `B` would be
counted twice. The oracle reports the unaccounted balance at `refSlot`. The pool checks
`elReceivedWei <= unaccounted` now. Whatever arrived later is recognised by the next report.

```mermaid
sequenceDiagram
    participant O as Oracle
    participant P as StakingPool
    O->>O: read beacon state at refSlot and EL state at refSlot's block
    O->>P: submitReport(report)
    P->>P: require !reportsPaused, refSlot > lastRefSlot, refSlot <= current slot
    P->>P: require clProcessedDeposits in [previous, totalDeposited], elReceived <= unaccounted
    P->>P: pre = totalAssets()
    P->>P: apply clBalance, processedDeposits, accountedBalance += elReceived
    P->>P: post = totalAssets(); rewards = post - pre (signed)
    P->>P: bounds check on rewards (section 5.5)
    P->>P: mint commission shares if rewards push price above the high-water mark
    P->>P: validator status updates (confirmed / invalid / exited)
    P->>P: finalize tickets <= finalizeUpToRequestId while buffer covers them
    P-->>O: emit ReportApplied(...), ValidatorConfirmed/Exited, WithdrawalFinalized...
```

### 5.4 Oracle models and trust (D3)

| Model | Trust | Cost | Use |
|---|---|---|---|
| A. Single reporter (EOA or multisig) | Fully trusted within the bounds | Lowest | Devnet only |
| B. N-of-M committee: members post the hash of their report for a frame; the report applies when a quorum agrees | Honest quorum; members independent of the operator | Medium: committee contract and M oracle daemons | **Proposed for v1** |
| C. Proofs against EIP-4788 beacon roots: SSZ Merkle proofs of validator credentials and balances, checked on-chain | Only the beacon chain | High gas for balances; proofs must use a root from the last 8191 slots (≈13.6 h on the devnet, ≈27 h at 12 s slots) | **Proposed for credential confirmation** (one proof per key, cheap) in v1.1 |

The beacon-roots contract (EIP-4788) is live on the devnet (verified, section 17). So C is
available for credential checks without new infrastructure.

What a dishonest or compromised oracle (quorum) can do, and what limits it:

| Attack | Effect | Limit |
|---|---|---|
| Inflate `clBalanceGwei` | Withdrawers are overpaid, holders diluted, commission minted on fake rewards | Reward bound per report (5.5); the guardian pauses reports; the owner replaces the oracle |
| Deflate `clBalanceGwei` | Depositors buy cheap; finalizing tickets get `min(...)`, a permanent loss to them | Loss bound per report; same response |
| Confirm a front-run key | The pool stakes 31 CMU into a validator it does not own | Confirmation by EIP-4788 proof (v1.1) removes this trust |
| Withhold reports | No finalization, so withdrawals stall (claims of already-finalized tickets still work) | Owner replaces the oracle after the timelock. **Residual risk**; see D3 |
| Wrong `elReceivedWei` | Bounded by the real unaccounted balance | On-chain check |

The operator should **not** be the oracle, because the operator benefits from an inflated price
(commission).

### 5.5 Sanity bounds

Checked in `submitReport`. A failed check reverts with `ReportOutOfBounds(check, value, limit)`.

| Check | Proposed value | Note |
|---|---|---|
| `MAX_REWARD_APR_BPS` | 1500 (15 %/year), prorated by time since the last report | The oracle may report less `elReceivedWei` to stay inside; the rest counts next time |
| `MAX_LOSS_BPS` per report | 500 (5 %) | A real loss above this needs the owner to raise the bound (timelocked). Safe, but slow; D13 |
| `refSlot` | `> lastRefSlot` and `<= current slot` (from genesis time and slot length, both immutable) | |
| `clProcessedDepositsGwei` | between the previous value and `totalDepositedGwei` | |
| Validator status updates | confirm/invalid only from `Predeposited`; exited only from `Staked` or `ExitRequested` (slashed validators exit without a request) | |

### 5.6 Worked example

The pool holds 100 CMU buffered and 320 CMU across 10 validators (clBalance), with nothing in
flight. `totalAssets = 420`, `totalShares = 400`, so the price is 1.05.

Over the frame, the validators earn 0.8 CMU (clBalance 320.8 at `refSlot`), and one 0x02 partial
withdrawal of 0.5 CMU arrives in the pool (clBalance 320.3, `elReceivedWei = 0.5`).
Before: 420. After: 100.5 + 320.3 = 420.8. Rewards = 0.8.

With a 10 % commission and the price above the high-water mark, the commission is 0.08 CMU. It
is paid as `0.08 * 400 / (420.8 - 0.08) ≈ 0.07606` new shares to the recipient. The new price
is `420.8 / 400.07606 ≈ 1.05180`.

## 6. Withdrawals

### 6.1 Flow

```mermaid
sequenceDiagram
    actor U as User
    participant P as StakingPool
    participant O as Oracle
    U->>P: requestWithdraw(shares)
    P->>P: move shares to escrow, maxAssets = convertToAssets(shares)
    P-->>U: emit WithdrawalRequested(id, U, shares, maxAssets)
    Note over P: buffer short? operator exits validators (section 7)
    O->>P: submitReport(... finalizeUpToRequestId >= id)
    P->>P: assets = min(maxAssets, convertToAssets(shares)), burn shares, reserved += assets
    P-->>U: emit WithdrawalFinalized(id, U, assets)
    U->>P: claim(id)
    P->>P: status = Claimed, reserved -= assets (effects before the transfer)
    P->>U: send assets
    P-->>U: emit WithdrawalClaimed(id, U, assets)
```

```mermaid
stateDiagram-v2
    [*] --> Pending: requestWithdraw
    Pending --> Finalized: report finalizes (FIFO, liquidity permitting)
    Finalized --> Claimed: claim by owner
    Claimed --> [*]
```

Rules:

- **Value is `min(value at request, value at finalization)`.** A pending ticket stops earning
  rewards at once but still bears losses until finalized. This stops a holder who sees a
  slashing coming from leaving at the old price. The rewards a ticket gives up stay with the
  remaining holders.
- Tickets finalize **in id order** (FIFO) and only in `submitReport`. This avoids pricing a
  ticket against a stale report.
- Finalization needs `bufferedAssets >= assets`. CMU in `reservedAssets` belongs to its ticket
  and is out of `totalAssets`.
- `requestWithdraw` and `claim` are **never paused**.
- `claim` pays the ticket owner only.

### 6.2 Buffer

The buffer is the unstaked part of the pool. Its CMU is spent in this order:

1. `reservedAssets` (finalized tickets): untouchable.
2. Pending tickets (`pendingWithdrawalAssets`).
3. The buffer target: `BUFFER_TARGET_BPS` of totalAssets (proposal: 500 = 5 %), so small
   withdrawals finalize at the next report without any exit.
4. Only the excess may be staked. `stake` reverts with `InsufficientBuffer` otherwise.

### 6.3 Waiting times

Times in epochs; the devnet has 6 s slots (an epoch is 192 s), shown next to 12 s slots for
comparison. CointMU production slot time is not decided.

| Step | Epochs | Devnet (6 s) | 12 s slots |
|---|---|---|---|
| Buffer covers the ticket: wait for the next report | ≤ 1 frame (`REPORT_FRAME_EPOCHS`, proposal 225) | ≤ 12 h (devnet test frame can be 10 epochs ≈ 32 min) | ≤ 24 h |
| Operator notices the shortfall and requests an exit | ≤ 1 frame (operator SLA) | | |
| Exit queue: `exit_epoch` ≥ current + 1 + `MAX_SEED_LOOKAHEAD` (4), plus churn (devnet: min churn 128 CMU/epoch = 4 validators/epoch) | ≥ 5 | ≥ 16 min | ≥ 1 h |
| `MIN_VALIDATOR_WITHDRAWABILITY_DELAY` | 256 | 13.65 h | 27.3 h |
| Withdrawal sweep reaches the validator (≤ 16 withdrawals per block) | < 1 for small sets | minutes | minutes to days on a big chain |
| Next report finalizes the ticket | ≤ 1 frame | | |

With exits, the worst case on the devnet is about 1 day, and about 3 days at 12 s slots, longer
when the exit queue is congested. A validator also cannot exit until it has been active for
`SHARD_COMMITTEE_PERIOD` (256 epochs). 0x02 partial withdrawals (section 8) go through the same
churn and the same 256-epoch delay. They are not faster, but they do not shrink the validator
set.

## 7. Validator exits (EIP-7002)

The EIP-7002 contract (`0x00000961Ef480Eb55e80D19ad83579A64c007002`) accepts a request only from
the address in a validator's withdrawal credentials. For our validators that is the pool. So the
pool contract itself can exit its validators. It does not need the operator's BLS key or the
operator's cooperation.

Request format: calldata = `pubkey (48 bytes) ++ amount (uint64 big-endian, gwei)`, with
`msg.value = fee`. Amount 0 means a full exit; a non-zero amount is a partial withdrawal. The fee
is read with an empty-calldata call: it was 1 wei on the devnet (verified). The fee rises
exponentially when more than 2 requests per block are queued (target 2, max 16 per block). The
contract keeps any overpayment, so the pool sends exactly the current fee. The caller funds it
via `msg.value`, the pool refunds the rest, and `maxFeePerRequest` caps it (`ExitFeeTooHigh`).
The beacon chain **silently ignores** a request it cannot apply: the validator is not active
long enough, already exiting, or (for partials) not 0x02 or without excess balance. The pool
cannot see that. So `ExitRequested` validators may be requested again, and the oracle reports
actual exits.

When an exit is triggered:

| Trigger | Caller | Condition |
|---|---|---|
| Normal liquidity | Operator (`requestValidatorExits`) | Pending tickets exceed the buffer and exits already in flight. Operator SLA: within one frame |
| Forced liquidity | **Anyone** (`triggerForcedExits`) | The oldest pending ticket is older than `forcedExitDelay` (proposal 3 days; devnet 1 h) **and** `bufferedAssets + exitingValidators × 32 CMU < pendingWithdrawalAssets`. The pool picks the `Staked` validators with the lowest ids; the count is `ceil(shortfall / 32 CMU)`, capped by `maxValidators` |
| Operator removal or misbehaviour | Owner (`requestValidatorExits`) | Governance decision, timelocked |
| Wind-down | Operator or owner | Pool `Closed` in the registry |
| Slashing | Beacon chain | Automatic; the oracle reports it exited |

The operator can also exit with a signed voluntary exit at any time. That only returns CMU to
the pool, so it needs no protection.

## 8. Withdrawal credentials: 0x02 (D5)

The pool builds its own credentials: `0x02 ++ 11 zero bytes ++ address(this)`
(`withdrawalCredentials()`).

**Proposal: 0x02 (EIP-7251 compounding).** Reasons:

- **Liquidity without exits.** With 0x02, EIP-7002 partial withdrawals (`amount > 0`) can pull
  excess balance above 32 CMU on demand. With 0x01 the only tool is a full exit.
- **Compounding.** Rewards stay staked and earn (effective balance up to 2048 CMU) instead of
  being swept to an idle buffer.
- **Future consolidation.** 0x02 validators can be consolidated (EIP-7251 contract,
  `0x0000BBdDc7CE488642fb579F8B00f3a590007251`, verified on the devnet) to cut the key count.
- The devnet already runs both types (validators 60 to 63 are 0x02), so both paths can be tested.

Trade-offs, and why 0x01 is a reasonable alternative:

- With 0x01, rewards are **skimmed automatically** to the pool, so the buffer refills on its own.
  With 0x02, rewards stay on the beacon chain until the operator, or the forced path, requests a
  partial withdrawal. The oracle must account for them either way.
- Slashing penalties scale with effective balance. One large 0x02 validator concentrates risk. v1
  limits this by staking **32 CMU per validator** (`stakePerValidatorGwei`); growth comes from
  compounding only.
- 0x02 depends on Electra-era features (EIP-7251, EIP-7002 partials). All are live on the devnet.

## 9. Commission (D2, D9, D14)

- `commissionBps`, in basis points of **rewards only**, never of principal.
- **High-water mark** (proposal, D14): commission is charged only on the part of the rewards that
  lifts the share price above its previous peak (`highWaterMark()`). After a slashing loss,
  rewards first rebuild the old price, without commission.
- Paid by minting new shares to `commissionRecipient()`: no CMU moves. The recipient exits
  through the normal queue.
- **Cap:** `maxCommissionBps()`, immutable per pool, set at creation from a registry-wide
  constant (proposal: 2000 = 20 %).
- **Changes:** `proposeCommission(newBps)` by the operator.
  - A decrease applies at once (`CommissionChanged`).
  - An increase waits `commissionTimelock()` (proposal: 7 days, at least the worst-case
    withdrawal time, so users can leave first; devnet: 1 h). Then anyone calls `applyCommission()`.
  - The owner can `cancelCommission()`.
- Recipient (D9): operator, treasury, or a split. A splitter contract as the recipient covers a
  split without changing this interface.

## 10. Validator registration

### 10.1 Front-running

On the beacon chain, the **first valid deposit** for a pubkey creates the validator and fixes its
withdrawal credentials. Later deposits for that pubkey are top-ups: their signature is not
checked and they keep the first credentials. Only the holder of the BLS key can sign a deposit
for other credentials, and that is the operator. So the threat is an operator (or a leak of their
key) who deposits first with their own credentials, which turns the pool's deposit into a gift.

Defences:

1. **The pool builds the deposit itself.** It builds `withdrawalCredentials()` and the
   `deposit_data_root` on-chain. The operator supplies only the pubkey and the pre-deposit
   signature, so credentials pointing anywhere else are impossible.
2. **1 CMU pre-deposit** (`MIN_DEPOSIT_AMOUNT` = 1 CMU, verified on the devnet). Only this much is
   at risk per key.
3. **Confirm before staking.** The rest is staked only after the oracle confirms (v1.1: an
   EIP-4788 proof) that the beacon validator has the pool's credentials. A front-run key is
   marked `Invalid`.
4. **Vetted key limit.** The owner caps how many keys the operator may add (`VETTED_KEY_LIMIT`).
   This bounds both the 1 CMU exposure and bad keys.

An invalid BLS signature on the pre-deposit also loses 1 CMU: the beacon chain skips the deposit.
EIP-2537 (BLS12-381 precompiles, live since Prague) would allow checking the signature in
`addValidators`, at a gas cost per key (D8).

### 10.2 Flow

```mermaid
sequenceDiagram
    participant OP as Operator
    participant P as StakingPool
    participant DC as Deposit contract
    participant O as Oracle
    OP->>P: addValidators(pubkeys, signatures over (pubkey, pool creds, 1 CMU))
    P->>P: check 48/96 bytes, no duplicate, <= vetted limit
    P-->>OP: ValidatorAdded(id, pubkey)
    OP->>P: predeposit(ids)
    P->>DC: deposit{1 CMU}(pubkey, withdrawalCredentials(), sig, root built on-chain)
    P-->>OP: ValidatorDeposited(id, pubkey, 1e9, true)
    Note over DC,O: deposit included, then processed after finality (EIP-6110 pending deposits)
    O->>P: submitReport(confirmedValidatorIds = [id])
    P-->>O: ValidatorConfirmed(id, pubkey)
    OP->>P: stake(ids)
    P->>P: require buffer after staking >= reserved + pending + target
    P->>DC: deposit{31 CMU}(pubkey, withdrawalCredentials(), sig, root built on-chain)
    P-->>OP: ValidatorDeposited(id, pubkey, 31e9, false)
```

The top-up reuses the stored signature. The deposit contract requires 96 bytes, but the beacon
chain does not check the signature of a top-up.

```mermaid
stateDiagram-v2
    [*] --> Registered: addValidators
    Registered --> Invalid: removeValidators
    Registered --> Predeposited: predeposit (1 CMU)
    Predeposited --> Confirmed: report confirms pool credentials
    Predeposited --> Invalid: report finds foreign credentials / bad deposit
    Confirmed --> Staked: stake (to 32 CMU)
    Staked --> ExitRequested: requestValidatorExits / triggerForcedExits
    ExitRequested --> ExitRequested: request again (ignored by the beacon chain)
    Staked --> Exited: report (slashed: protocol exit)
    ExitRequested --> Exited: report (balance swept)
    Exited --> [*]
    Invalid --> [*]
```

## 11. Registry and factory

`IStakingPoolRegistry`:

- `createPool(PoolParams)` (owner only in v1, D7) deploys a `BeaconProxy`, initialises it and
  lists it `Active`. It emits `PoolCreated(pool, operator, name, commissionBps)`.
- Listing status (`Active`, `Closed`, `Delisted`) is display state for the app. It is separate
  from the pool's own pause flags. `Closed` hides the deposit button. `Delisted` hides the pool
  from the default list, and users can still withdraw. To stop deposits on-chain the owner also
  pauses the pool.
- `getPools(offset, limit)` returns `PoolInfo` rows with live figures read from each pool (name,
  operator, commission, total stake, status, paused flag, validator count), plus `total` for
  pagination. `limit <= maxPageSize()`.
- `getPool(pool)`, `isPool(pool)`, `poolsOf(operator)`, `beacon()`.
- The pool name is set at creation and fixed in v1, so the registry and the pool never disagree.

## 12. Safety

### 12.1 Pause

| Function | `pauseDeposits` | `pauseReports` |
|---|---|---|
| `deposit`, `addValidators`, `predeposit`, `stake` | blocked | |
| `submitReport` (accounting, finalization) | | blocked |
| `requestWithdraw`, `claim` | **open** | **open** (new tickets wait for reports) |
| `requestValidatorExits`, `requestPartialWithdrawal`, `triggerForcedExits` | **open** | **open** |
| `proposeCommission` | open (an increase is timelocked anyway) | open |

The guardian or owner pauses; only the owner unpauses. `pauseReports` exists for a suspected
oracle compromise. It freezes the share price instead of letting a bad report through.

### 12.2 Reentrancy and external calls

| Call | Target | Guard |
|---|---|---|
| `claim` payout | The ticket owner (may be a contract) | Checks-effects-interactions plus a transient-storage reentrancy lock (`ReentrancyGuardTransient`, EIP-1153) |
| Fee refund in exit functions | `msg.sender` | Same lock; refund last |
| Beacon deposit | Deposit contract (system, fixed address) | Fixed address, value from the buffer accounting |
| Exit / partial request | EIP-7002 contract (system, fixed address) | Exact fee, failed call reverts (`ExitRequestFailed`) |

All state-changing externals share one lock. Views read no external contracts except the
registry's `getPools`, which only calls registry pools.

### 12.3 Upgradeability (D4)

The pool address can never change, because it is in the validators' credentials. A bug in an
immutable pool could lock beacon withdrawals in a broken contract forever. Moving away would
need every validator to exit and every user to re-deposit.

| Option | For | Against |
|---|---|---|
| Immutable | No upgrade-key risk | Bugs are permanent; credentials are bound to the broken code |
| UUPS proxy per pool | Can fix bugs; per-pool control | N upgrades for N pools; a bad upgrade can brick the upgrade path itself |
| **BeaconProxy per pool + one UpgradeableBeacon (proposed)** | Can fix bugs; one upgrade covers every pool; fits the factory | Same key risk as UUPS; every pool changes at once |

Mitigations for the proposed option:

- The beacon owner is a `TimelockController` with a delay of at least the worst-case
  withdrawal time (proposal: 7 days), so users can leave before an upgrade they object to.
- The guardian holds the timelock's canceller role.
- Storage follows ERC-7201 namespaces.
- Upgrades are announced through the existing announcement feed.

### 12.4 Slashing and losses

- Losses lower `clBalance`, so they lower the share price for **all** shares at once, including
  pending tickets (the `min` rule). No one can step out ahead of a reported loss.
- No commission until the price is back above the high-water mark.
- Initial slashing penalty: `effective_balance / 4096` (`MIN_SLASHING_PENALTY_QUOTIENT_ELECTRA`,
  verified on the devnet), plus the correlation penalty and lost rewards. Capping validators at
  32 CMU limits the loss per incident.
- Losses above `MAX_LOSS_BPS` in one report need the owner to raise the bound (D13).
- First-loss cover by an operator bond is out of scope for v1 (D8).

## 13. App read model (Delegate screens)

| Screen | Calls | Events |
|---|---|---|
| Pool list | `registry.getPools(offset, limit)`; filter `Delisted` | `PoolCreated`, `PoolStatusChanged` |
| Pool detail | `pool.poolSummary()`; `pool.getValidators(offset, limit)` | `ReportApplied`: share price after each report = `totalAssets / totalShares`; APR from two reports' prices and timestamps |
| My position | `pool.positionOf(account)`: shares, value, cost basis, pending shares, claimable | |
| Estimated rewards | Earned so far = `assets - costBasis` (negative after losses); projected = `assets × APR` from `ReportApplied` | `ReportApplied` |
| Pending withdrawals | `pool.withdrawalRequestIdsOf(account, offset, limit)`; `getWithdrawalRequest(id)`; `lastFinalizedRequestId()`; `lastFinalizedCumulativeMaxAssets()`; `forcedExitEligibleAt()` | `WithdrawalRequested`, `WithdrawalFinalized`, `WithdrawalClaimed` |
| History | | `Deposited(account)`, `WithdrawalRequested(owner)`, `WithdrawalFinalized(owner)`, `WithdrawalClaimed(owner)`, all with `account`/`owner` indexed |

Queue position for a ticket:
`ahead = cumulativeMaxAssets - maxAssets - lastFinalizedCumulativeMaxAssets()`.

- `ahead + maxAssets <= bufferedAssets`: the ETA is the next report
  (`lastReportTimestamp + frame`).
- Otherwise the ETA includes the exit path in section 6.3.

Cost basis: a deposit adds its amount. `requestWithdraw` lowers the cost basis by the same
fraction as the shares it escrows.

## 14. ABI distribution

The public repos (CointMU-App, CointMU-MobileApp, CointMU-CLI, all npm projects) need the ABI
without access to this private repo.

1. **Source of truth:** `src/interfaces/*.sol` here.
2. **Release:** a tag `vX.Y.Z` on `main` runs CI. CI builds with the pinned compiler and writes:
   - `abi/IStakingPool.json`, `abi/IStakingPoolRegistry.json`: plain ABI arrays from
     `out/<Name>.sol/<Name>.json` → `.abi`.
   - `abi/index.ts`: the same ABIs `as const`, for typed ethers v6 and viem calls.
   - `deployments.json`: `chainId → { registry, beacon, deployBlock }` (empty until a deployment).
   - `SHA256SUMS`.
3. **Publish:**
   - A **public npm package** (name TBD, D11) with only those files: no Solidity source, no
     tests, no scripts.
   - The same files are attached to the private repo's GitHub Release, for the internal record.
4. **Consume:** each public repo pins an exact version (`"x.y.z"`, no range) and imports the
   JSON. Upgrades arrive as normal dependency-update PRs.
5. **Versioning:** removing or changing a function, event, error or struct field is **major**.
   Adding is **minor**. Docs only is **patch**.

Publishing the ABI reveals nothing secret: function selectors and event topics are visible on-chain
from the first transaction anyway. Verifying the source on an explorer is a separate decision
(D12).

Rejected alternatives:

- A git submodule or a private git dependency: public CI cannot fetch it.
- Copying the JSON by hand: it drifts.
- A public mirror repo with release assets: it works, but it is one more repo and one more token.
  This is the fallback if npm is unwanted.

## 15. Open decisions

| # | Decision | Proposal | Why it matters |
|---|---|---|---|
| D1 | Minimum deposit | 1 CMU (parameter `MIN_DEPOSIT`) | Dust and rounding; a lower value costs nothing on-chain |
| D2 | Commission cap and timelock | Cap 2000 bps (immutable per pool); increase timelock 7 days (devnet 1 h) | Cap bounds operator greed; timelock lets users exit first |
| D3 | Oracle model | v1: 3-of-5 committee independent of the operator, plus bounds; devnet: one EOA. v1.1: EIP-4788 proofs for credential confirmation | Main trust assumption of the pool (section 5.4). Residual risk: a silent oracle stalls finalization |
| D4 | Upgradeability | BeaconProxy + UpgradeableBeacon, owner = TimelockController ≥ 7 days, guardian = canceller | Credentials bind the address forever (section 12.3) |
| D5 | Credentials | 0x02, staking 32 CMU per validator | Partial withdrawals and compounding vs automatic skims (section 8) |
| D6 | Transferable shares | No, in v1 | Transferable = ERC-20 liquid staking token: DeFi use, but cost basis and history get harder and secondary markets amplify oracle errors. Adding it later is a minor ABI change (`IERC20`) |
| D7 | Who creates pools | Registry owner only, in v1 | Permissionless pools need operator bonds and spam handling |
| D8 | Pre-deposit loss (1 CMU per key) | Accept, bounded by the vetted key limit; no bond and no on-chain BLS check in v1 | Bond or EIP-2537 check remove the loss, at the cost of complexity or gas |
| D9 | Commission recipient | Operator address, set by the owner | Operator, treasury, or a splitter contract |
| D10 | Execution-layer fee recipient | Operators set the pool address as fee recipient; the oracle flags blocks that pay elsewhere | Fees go to the pool only if the operator configures it; not enforceable on-chain |
| D11 | ABI package name | Public npm package, name TBD | Section 14 |
| D12 | License and source verification | `UNLICENSED` for now; no explorer verification decided | Public source helps users trust the pool |
| D13 | Report frame and bounds | 225 epochs frame, `MAX_REWARD_APR_BPS` 1500, `MAX_LOSS_BPS` 500, `BUFFER_TARGET_BPS` 500, `forcedExitDelay` 3 days (devnet 1 h) | Tighter bounds = safer against the oracle, slower on real losses |
| D14 | High-water mark for commission | Yes | Operator does not earn commission on recovering its own losses |

## 16. Compiler and EVM version

| | Value | Source |
|---|---|---|
| solc | `0.8.39` (latest stable, 2026-11-19) | binaries.soliditylang.org `list.json`, `latestRelease` |
| First Fusaka release | `0.8.31` (2025-12-03): "support for the new EVM features introduced by the Fusaka network upgrade", "Set default EVM Version to `osaka`" | solidity GitHub release notes |
| `evm_version` | `osaka` | Matches the devnet (Fulu/Osaka from epoch 0) |
| Pragma in interfaces | `^0.8.31` | Lets consumers compile the interfaces with any Osaka-capable compiler; this repo builds with the pin in `foundry.toml` |

The devnet's existing `CointMU-Node/devnet/contracts` uses `0.8.28` / `prague`; it is not changed.

Verified 2026-12-05: both interfaces compile with the official `solc-linux-amd64-v0.8.39+commit.ce47f2c8`
binary (sha256 `b8b0642d…c666`, matching `list.json`) and `--evm-version osaka`, with no
warnings. The ABIs have no overloaded names, so ethers v6 can call every function by name.
`forge build` itself was not run, because Foundry is not installed on the machine that wrote
this spec.

## 17. Devnet facts (read-only checks, 2026-12-05)

Read from `http://10.64.24.151:8586` (`eth_getCode`, `eth_call`) and
`http://10.64.24.151:8587/eth/v1/config/spec`. Nothing was written.

| Item | Value |
|---|---|
| Deposit contract | `0x00000000219ab540356cBB839Cbe05303d7705Fa`, code present (6358 bytes) |
| EIP-7002 withdrawal requests | `0x00000961Ef480Eb55e80D19ad83579A64c007002`, code present; current fee 1 wei |
| EIP-7251 consolidation requests | `0x0000BBdDc7CE488642fb579F8B00f3a590007251`, code present |
| EIP-4788 beacon roots | `0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02`, code present |
| EIP-2935 history | `0x0000F90827F1C53a10cb7A02335B175320002935`, code present |
| `SECONDS_PER_SLOT` / `SLOTS_PER_EPOCH` | 6 / 32 |
| `MIN_ACTIVATION_BALANCE` / `MAX_EFFECTIVE_BALANCE_ELECTRA` | 32 CMU / 2048 CMU |
| `MIN_DEPOSIT_AMOUNT` | 1 CMU |
| `MIN_VALIDATOR_WITHDRAWABILITY_DELAY` / `SHARD_COMMITTEE_PERIOD` | 256 / 256 epochs |
| `MIN_PER_EPOCH_CHURN_LIMIT_ELECTRA` / `MAX_PER_EPOCH_ACTIVATION_EXIT_CHURN_LIMIT` | 128 CMU / 256 CMU |
| `MIN_SLASHING_PENALTY_QUOTIENT_ELECTRA` | 4096 |

Testing later needs new validators deposited by the pool. The devnet's 64 genesis validators
withdraw to test account 0, not to a pool.

## 18. Next steps (not in this PR)

1. Rizki decides D1 to D14.
2. Implementation plan: pool, registry, oracle committee, with Foundry tests (deposit/withdraw
   math, report bounds, FIFO finalization, forced exits, reentrancy, upgrade storage layout).
3. Release CI for the ABI package (section 14).
4. Deploy to the devnet with a single-EOA oracle; run the full deposit → stake → report → exit →
   claim cycle.
