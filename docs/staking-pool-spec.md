# CointMU staking pool: spec and ABI

| | |
|---|---|
| Status | **Design only.** No implementation, no deployment. |
| Date | 2026-12-05; decisions 2026-12-06 |
| Interfaces | [`src/interfaces/IStakingPool.sol`](../src/interfaces/IStakingPool.sol), [`src/interfaces/IStakingPoolRegistry.sol`](../src/interfaces/IStakingPoolRegistry.sol), [`src/interfaces/ICommissionSplitter.sol`](../src/interfaces/ICommissionSplitter.sol) |
| Compiler | solc `0.8.39`, `evm_version = "osaka"` (see [Compiler](#16-compiler-and-evm-version)) |
| Test chain | CointMU PoS devnet, chain `19129`, Fulu/Osaka (Fusaka) from genesis |
| Decisions | [Section 15](#15-decisions) (D1 to D18), decided by the maintainers on 2026-12-06 (D18 on 2026-12-27) |

## 1. Summary

Users deposit native CMU into a pool and receive **shares**. An **operator** runs the pool's
validators. The validators' withdrawal credentials point to the **pool contract**, so every exit
and every reward skim lands in the pool, never with the operator. The operator earns a
**commission** in basis points, taken only from rewards. A **commission splitter** shares the
commission between the operator and the team treasury. A **registry** creates pools and lists
them for the app's Delegate screens.

```
share price = totalAssets / totalShares
totalAssets = bufferedAssets + reported validator balances + deposits in flight to the beacon chain
              - value above the rise bound, not yet recognised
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

- Implementation, tests, deployment, oracle software. This document and the three interfaces
  only.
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
    TL[Owner: StakingTimelock] -- "params, roles, unpause" --> P
    TL -- "createPool / status" --> R[StakingPoolRegistry]
    TL -- "upgradeTo" --> B[UpgradeableBeacon]
    R -- "deploys" --> P
    R -- "deploys once (constructor)" --> CS
    P -. "implementation()" .-> B
    P -- "deposit()" --> DC[Deposit contract<br/>address per chain]
    P -- "exit / partial request" --> WR[EIP-7002 contract<br/>0x0000…0961Ef…c007002]
    P -- "commission shares" --> CS[CommissionSplitter]
    CS -- "CMU, operator part" --> OP
    CS -- "CMU, treasury part" --> T[Team treasury]
    TL -- "split ratio, treasury" --> CS
    CL[(Beacon chain)] -. "withdrawals, no code run<br/>(EIP-4895)" .-> P
    APP[CointMU App / Mobile / CLI] -- "views + events" --> R
    APP -- "views + events" --> P
```

Each pool is a `BeaconProxy`. Its address is fixed forever, because it is baked into the
withdrawal credentials of every validator the pool funds.

The implementation links five stateless external libraries (`ValidatorLogic`, `ExitLogic`,
`ReportChecks`, `WithdrawalQueue`, `ParameterLogic`) to stay under the EIP-170 size limit. They run by `DELEGATECALL` on the pool's
ERC-7201 storage and hold no state of their own. An upgrade deploys new libraries (if they
changed) and a new implementation linked to them, then points the beacon at it; see
[Upgrades](../README.md#upgrades) in the README.

## 3. Roles

| Role | Who (decided) | Can | Cannot |
|---|---|---|---|
| Owner | `StakingTimelock`, delay ≥ 7 days; proposer and executor = 2-of-3 maintainers multisig (D4) | Set parameters and roles, unpause, cancel a commission increase, set the commission recipient, request exits, confirm or reject a held report, create and seed pools, upgrade (via the beacon), set the splitter's ratio and treasury | Act without the timelock delay |
| Guardian | 2-of-3 maintainers multisig, no timelock (D4, D17) | `pauseDeposits`, `pauseReports`; confirm or reject a held report (5.5, D17); cancel queued timelock operations (canceller role) | Unpause, pause for more than 14 days at a time, block its own replacement, give up the canceller role by itself, move funds, change parameters |
| Operator | One per pool, chosen at creation | Add or remove keys, pre-deposit, stake, request exits and partial withdrawals, propose commission | Move CMU anywhere but the deposit contract; raise commission without the timelock or above the cap |
| Oracle | 3-of-5 committee contract, members independent of the operators (devnet: one EOA), D3. For now the maintainers run every member (5.4) | `submitReport` within bounds | Move CMU; skip the bounds |
| Commission recipient | The commission splitter (D9, section 9.1) | Receives commission as shares, attributes them per report to the operator and treasury of that moment, redeems each payee's shares through the queue like any user | Anything else |
| Anyone | | `deposit`, `requestWithdraw`, `claim` (own tickets), `applyCommission`, `triggerForcedExits` when eligible, `depositAndStake` while the queue is uncovered | |

Roles are single addresses (`owner()`, `operator()`, `oracle()`, `guardian()`). The oracle
address can be a committee contract; the pool only checks `msg.sender == oracle`.

## 4. Deposit

```mermaid
sequenceDiagram
    actor U as User
    participant P as StakingPool
    U->>P: deposit() {value: amount}
    P->>P: require !depositsPaused, no held report, amount >= minDeposit
    P->>P: shares = amount * (totalShares + V) / (totalAssets + 1), rounded down
    P->>P: require shares > 0
    P->>P: mint shares, bufferedAssets += amount, costBasis[U] += amount
    P-->>U: emit Deposited(U, amount, shares)
```

- `deposit() payable returns (uint256 shares)`. Reverts with `DepositTooSmall` below
  `minDeposit` (D1) and with `DepositsPaused` while paused.
- Shares round **down**, in favour of the pool (4.2). `V` is `virtualShares()`. Inflation and
  donation defences are in 4.1.
- The share price only moves when a report is applied. Between reports a deposit always gets
  that price, so `deposit` needs no slippage parameter.
- CMU sent with a plain transfer is rejected: the pool has no `receive()` and no `fallback()`,
  so the call reverts with empty revert data (wallets show a generic error). Use `deposit()`.
  Beacon withdrawals and fee-recipient payouts still arrive, because they run no code.
- Deposits stay in the **buffer** until the operator stakes them (section 10).

The pool is not ERC-4626: the asset is native CMU and redemption is asynchronous. ERC-7540
(asynchronous vaults) also assumes an ERC-20 asset. The view names (`convertToAssets`,
`convertToShares`) follow ERC-4626 so they are familiar.

### 4.1 Inflation and donation attacks

**The attack.** In a share vault, the first depositor mints a tiny number of shares, then
donates a large amount straight to the vault. The share price jumps, so the next depositor's
shares round down to almost nothing, and the attacker redeems part of the victim's deposit.
Example with no defences:

1. The attacker deposits 1 wei and gets 1 share.
2. The attacker donates 10 CMU.
3. A victim deposits 15 CMU and gets `floor(15 × 1 / 10) = 1` share.
4. The attacker owns half of a 25 CMU pool, withdraws 12.5 CMU, and gains 2.5 CMU.

**Why balance-based accounting makes it worse here.** The pool must accept CMU it cannot
refuse. Having no `receive()` stops none of these:

- beacon withdrawals (EIP-4895);
- block fee-recipient payouts;
- `SELFDESTRUCT` balance transfers (EIP-6780 still moves the balance);
- deposits by anyone with the pool's credentials: a top-up of a pool validator, or a new validator.

If `totalAssets` read `address(this).balance` directly, anyone could move the share price in
one transaction.

**Defences, layered:**

| # | Defence | Effect |
|---|---|---|
| 1 | **No instant recognition.** `totalAssets` never reads `address(this).balance`. Unaccounted CMU enters only through an oracle report (`elReceivedWei`, section 5) | A donation cannot change the price inside the attacker's transaction, or at all before the next report |
| 2 | **Rise bound.** A report recognises at most `MAX_REWARD_APR_BPS` of growth, prorated by time (5.5). The rest, from EL income or CL growth, waits for later reports | A donation is spread over many frames as ordinary rewards for every holder, so the step in one frame is at most the bound |
| 3 | **Dead shares.** `createPool` is `payable` and seeds the pool with `seedAssets()` (D13: 1 CMU) in the same transaction that deploys it. The seed's shares go to an unspendable address (`deadShares()`) | The pool is never empty, so there is no "first depositor". Moving the price needs a donation many times the seed, and the dead shares absorb their part of it |
| 4 | **Virtual shares.** Share math uses `totalShares + virtualShares()` and `totalAssets + 1`, the OpenZeppelin ERC-4626 offset (D13: `virtualShares() = 10**3`) | Defence in depth if the seed is ever bypassed, for example by a bug; bounds rounding loss |
| 5 | **`minDeposit` and `ZeroShares`** (D1: 1 CMU) | No dust deposits, and no deposit can round to 0 shares |

What remains: a donation is a gift to all holders and pays commission like any reward. No one
can take it back out. Defence 3 changes the registry ABI: `createPool` is `payable`,
`PoolCreated` carries `seedAssets`, and there are a `seedAssets()` view and an `InvalidSeed`
error.

### 4.2 Rounding

Every conversion rounds against the caller and in favour of the pool, which means its
remaining holders:

| Operation | Formula | Rounding |
|---|---|---|
| `deposit` → shares | `assets / price` | down; `ZeroShares` if 0 |
| `requestWithdraw` → `maxAssets` | `shares × price` | down; `ZeroAmount` if 0; `WithdrawalTooSmall` below 0.1 CMU (6.1) |
| Finalization → ticket `assets` | `min(maxAssets, shares × price)` | down |
| Commission → shares | `commissionAssets / price`, with the price after the commission is taken off | down (holders over the recipient) |
| Cost basis on `requestWithdraw` | remove `costBasis × shares / freeShares` | down. It caps an early withdrawal (6.1) |
| CL gwei → wei | `× 1e9` | exact |

`S` is `totalShares`, `A` is `totalAssets`, `V` is `virtualShares()`, `P` is `pendingWithdrawalAssets` and `E`
is the shares of all pending tickets. The price is the higher of two:

```
price = max( (A + 1) / (S + V),  (A + 1 - P) / (S + V - E) )
```

A ticket never gets more than its `maxAssets`. What the pool holds for it above that belongs to the free
shares, and the second fraction counts it for them at once, not only when the ticket is finalized. So a
deposit pays for rewards that pending tickets gave up, and finalizing a ticket does not move the price. The second
fraction counts every ticket in full, so the price never promises more than the pool has. After a loss
that tickets share, the first fraction is the higher one.

**Deposits wait while tickets share a loss.** The first fraction treats all tickets alike, but older ones can
have a lower `maxAssets` per share and bear less of the loss. The price is then below what the other shares are worth,
and a deposit would take the difference. So `deposit` reverts `TicketsNotCovered` while the price is below the highest `maxAssets` per
share of the pending tickets, until the reports finalize those tickets or rewards make up for the loss. `depositAndStake`
(6.2) stays open, since it is the way out of a queue that nothing else can pay; what it can gain is limited to the
31 CMU of each `Confirmed` key.

**Commission** is measured, minted and compared with the high-water mark at this same price. It is charged on at
most what the validators can earn since the last value report: the rise bound (5.5) of
the stake: what the validators hold (`clBalance` plus deposits in flight), up to `stakeCap`. At each applied value report
`stakeCap` becomes the stake before that report plus what it could earn since the one before, and every deposit to a
validator adds to it. The validator counts play no part, since the oracle's lists set them. So neither a large
deposit that stays for one report, nor a gift, nor a rise that a lying quorum makes up raises the stake by more than it can earn. The cost:
after a wrong loss that applied (a large one that was confirmed or reported again, or small ones in a row) the stake counts in
full again only at the speed of the rise bound, so commission, and rewards while tickets wait, stay low for that time.
The rise of the price (5.5) uses a second cap, `priceStakeCap`, which CMU that arrives also lowers: at once in the bound of
each report that leaves it out of `elReceivedWei` (the pool compares its own balance), and for good when a report passes it on.
So each CMU of an exit counts in at most one report after it arrived, whatever the reports say. The cost, only while tickets
wait: the pool cannot tell a gift from an exit. Gifts that add up to more than about a third of the stake (with a bound of 1.5 times the full rewards; less with a
lower bound) put off part of the rewards; so do gaps of more than `MAX_REPORT_GAP` between reports at a high bound. The cap grows back only at the speed of the
bound, which can take years. Below about a third to two thirds of the stake, tips and sweeps can lower it faster than
it grows, and then only new deposits to validators raise it. The giver loses the gift. CMU that arrives between the snapshot and the
report lowers the bound of that one report.
Value that was in the price once and that an early leaver gave back (5.5) pays no second commission when it is
recognised again: `chargedUnrecognised` counts it.

`convertToShares` and `convertToAssets` use the same price and round down too. A user loses at most one share's worth of wei per operation,
and the pool can never pay out more than it holds.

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
| `unrecognisedAssets` | last report, or an early leaver since | Value above the rise bound or the price limit (5.5), kept out of the price. It is ordinary CMU otherwise: it can be staked or pay withdrawals |

```
totalAssets = bufferedAssets + clBalance + inFlight - unrecognisedAssets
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
| `invalidValidatorIds` | Pre-deposited keys with foreign credentials or an invalid deposit. Also `Confirmed` ones that an earlier report listed by mistake |
| `exitedValidatorIds` | Validators whose exit is complete and whose balance has been swept (exact test: 5.8 rule 6), and slashed validators at once (5.8 rule 2) |
| `droppedExitValidatorIds` | `ExitRequested` validators still active `EXIT_REQUEST_TIMEOUT` after the request: the beacon chain dropped it (7.1). Also `Exited` ones that have not exited: an earlier report listed them by mistake |
| `finalizeUpToRequestId` | Finalize tickets up to this id, liquidity permitting, at most 30 per report; 0 = none. How the oracle chooses it: 5.8 rules 3 and 4 |

**Validator id lists.** Each of the four id lists must be strictly increasing (sorted, no
duplicates). `confirmedValidatorIds` and `invalidValidatorIds` share no id, and neither do
`exitedValidatorIds` and `droppedExitValidatorIds`. Every id must allow its transition (5.5).
A report that breaks any of these rules is **rejected as a whole**: it reverts with
`ReportOutOfBounds(keccak256("VALIDATOR_ORDER"), id, previousId)`,
`ReportOutOfBounds(keccak256("VALIDATOR_STATUS"), id, status)` or `UnknownValidator(id)`, and
nothing changes. It is never held. The oracle must sort and de-duplicate the lists before it
submits.

**Snapshot rules.** The balance fields of a report describe the whole pool at `refSlot`. The
id lists only move statuses and never enter the valuation (`totalAssets` = buffer +
`clBalanceGwei` + in-flight deposits, 5.2), so a report that lists some validators and not
others still counts every validator exactly once:

1. `clBalanceGwei` covers **every validator of the pool**: its key ever received a deposit from the pool
   (`depositedGwei > 0`, also if its slot was freed since: `removeValidators` clears the field, so the oracle
   keeps its own list from the events) and its withdrawal credentials equal `withdrawalCredentials()`. Its status in
   the pool does not matter, nor whether this report lists it. The balance of any other validator with
   these credentials reaches the pool as `elReceivedWei` when it is swept. A pre-deposited key that is
   not confirmed yet counts its 1 CMU here once the beacon chain has processed the deposit; leaving it
   out would show its 1 CMU as a loss, and confirming it later as a rise. Keys with foreign credentials (front-run, 10.1) are not pool
   validators: their processed pre-deposit is in `clProcessedDepositsGwei` and in no balance,
   which is the 1 CMU loss of D8, recognised once, whether or not the key is listed as invalid.
2. A **continuation** repeats the `clBalanceGwei` and `clProcessedDepositsGwei` of the report
   that opened its batch (the pool's stored figures) and sets `elReceivedWei` to 0. Its value
   change is exactly 0: no rise, no loss, no commission, no splitter call. CMU that arrived after
   the opening report waits for the next value report.

**Continuation rule and minimum gap.** A *value report* is any report at least one frame
(`FRAME_SLOTS` = 225 epochs = 7 200 slots) after the last value report, applied or held. Within
that frame the pool accepts only continuations: a report whose `refSlot` is below the last value
report's `refSlot` + 7 200 must carry the stored `clBalanceGwei` and `clProcessedDepositsGwei`
and `elReceivedWei` = 0, else it reverts with `ReportOutOfBounds(keccak256("SPLIT_CONTINUATION"),
refSlot, firstValueSlot)`, where `firstValueSlot` is the first slot a value report may use. A
report exactly 7 200 slots after the last value report is a value report. Continuations do not
move the frame. While a report is held (5.5), a continuation reverts with `ReportIsHeld`: the
status updates it carries wait until the guardian or the owner confirms or rejects the hold, or
a value report one frame later replaces or confirms it. So the value moves at most once per
frame, whatever the oracle sends: a loss above the bound cannot be applied in pieces by rapid
reports, and the rise bound, which scales with `refSlot` time, is never measured over a few
slots. A value report's Δt for the rise bound runs from the slot its stored CL figures describe:
the last value report's `refSlot` if that report applied, else `lastRefSlot` (the last value
report is still held, or there is none yet). Continuations move `lastRefSlot` but not the CL
figures, so a status-only continuation late in a frame does not shrink the next allowance. After a
rejected hold followed by continuations, Δt runs from the rejected slot, at least one frame after
the figures were taken: the bound is stricter than needed there, and the part of an honest rise above
it waits as unrecognised value (5.5). The frame is a constant of the `ReportChecks` library, not an owner parameter; changing
it is an implementation upgrade.

**Report age.** `submitReport` accepts a `refSlot` at most 900 slots old (90 min at 6 s slots, 3 h
at 12 s), else it reverts with `ReportOutOfBounds(keccak256("REF_SLOT_TOO_OLD"), refSlot,
oldestSlot)`. The frame and `LOSS_CONFIRM_SLOTS` are counted in `refSlot`s; the age limit ties them
to real time, to within 900 slots. After a gap in reporting the oracle takes a new snapshot instead
of filling in the missed frames. Votes for a report that got too old are void: the members move to
a new slot. The limit is a constant, like the frame.

**Snapshot after the last applied report.** `submitReport` also reverts with `StaleReport(refSlot,
landedSlot)` unless `refSlot` is after the slot of the block that applied the last report
(`lastReportTimestamp`). An older snapshot still counts CMU as unaccounted that the last report has
accounted for since. This matters most after `confirmHeldReport`, which can land long after its
`refSlot`.

**At most 300 ids per report.** The four lists together may hold at most
`MAX_VALIDATOR_UPDATES_PER_REPORT` = 300 ids; more reverts with
`ReportOutOfBounds(keccak256("VALIDATOR_COUNT"), count, 300)` before any other list check. One id
costs about 21 000 gas (status read and write, pubkey read for the event), so a report with all
1 500 keys of a pool at the vetted key ceiling would need about 31.8M gas, above the 2^24
transaction gas cap of Osaka (EIP-7825). The oracle **must split a larger batch into
consecutive reports**:

1. The **opening report** is the frame's value report at `refSlot` S, with its full snapshot
   (5.3 snapshot rules) and the first 300 ids.
2. Each **continuation** takes a later `refSlot` (the pool accepts any slot above the last
   report, not in the future and not too old; the oracle software picks it by 5.8 rule 5), repeats
   the opening report's `clBalanceGwei` and `clProcessedDepositsGwei` with `elReceivedWei` = 0, and
   carries the next 300 ids. Every continuation's `refSlot` is below S + 7 200.
3. Each id goes in exactly one report of the batch, in the list it belongs to; each list stays
   strictly increasing within its report. `finalizeUpToRequestId` may be repeated in
   continuations, but not raised above the opening report's limit (5.8 rule 3); each report
   finalizes at most 30 requests (below).
4. If the opening report is held, the continuations wait until the hold is resolved (they revert
   with `ReportIsHeld` meanwhile). Ids that do not fit before S + 7 200 go with the next frame's
   value report.

Five reports therefore move 1 500 statuses, with the same final state as one unbounded report: the
value moves once, in the opening report. Each continuation waits until its `refSlot` is final, about
10 minutes at 6 s slots.

**At most 30 finalizations per report.** One report finalizes at most
`MAX_FINALIZATIONS_PER_REPORT` = 30 withdrawal requests, in id order, from
`lastFinalizedRequestId` + 1. A `finalizeUpToRequestId` further than that stops at the cap; it
does not revert, so a long queue never stops a report from landing. One finalization costs about
50 000 gas (the request's slots, the owner's escrow, the event), so the worst forwarding vote (300
ids, 30 finalizations, a commission mint and the splitter hook, calldata included) costs about
8.12M gas, under half of 2^24. **Ruling:** continuations finalize too, at the price the opening
report set, so the oracle drains a longer queue with more continuations in the same frame; the
rest go with later reports. The cap is a constant of the `WithdrawalQueue` library, not an owner
parameter.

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
    P->>P: require !reportsPaused, refSlot > lastRefSlot, refSlot <= current slot, at most 900 slots old
    P->>P: require clProcessedDeposits in [previous, totalDeposited], elReceived <= unaccounted
    P->>P: require id lists sorted, disjoint and allowed by status, else revert (no hold)
    P->>P: within one frame of the last value report: require a continuation, not held, else revert
    P->>P: pre = totalAssets(), post = value with the report, rewards = post - pre (signed)
    alt rewards above the rise bound (5.5)
        P->>P: recognise the bound, keep the rest as unrecognisedAssets
    else loss above the loss bound
        P->>P: hold and stop, unless it confirms an earlier held loss
    end
    P->>P: apply clBalance, processedDeposits, accountedBalance += elReceived
    P->>P: mint commission shares if rewards push price above the high-water mark
    P->>P: validator status updates (confirmed / invalid / exited / dropped)
    P->>P: finalize tickets <= finalizeUpToRequestId while buffer covers them, unless a loss is unresolved
    P->>P: raise the high-water mark to the new price if that is higher
    P-->>O: emit ReportApplied(...), ValidatorConfirmed/Exited, WithdrawalFinalized...
    P->>P: last, if minted: splitter.onCommissionMinted(operator, shares) (9.1, 12.2)
```

### 5.4 Oracle models and trust (D3)

| Model | Trust | Cost | Use |
|---|---|---|---|
| A. Single reporter (EOA or multisig) | Fully trusted within the bounds | Lowest | Devnet only |
| B. N-of-M committee: members post the hash of their report for a frame; the report applies when a quorum agrees | Honest quorum; members independent of the operator | Medium: committee contract and M oracle daemons | **v1: 3-of-5, members independent of the operators** (D3) |
| C. Proofs against EIP-4788 beacon roots: SSZ Merkle proofs of validator credentials and balances, checked on-chain | Only the beacon chain | High gas for balances; proofs must use a root from the last 8191 slots (≈13.6 h on the devnet, ≈27 h at 12 s slots) | **v1.1: credential confirmation** (one proof per key, cheap), plus slashed and exit status. Details in 5.7, D15 |

The beacon-roots contract (EIP-4788) is live on the devnet (verified, section 17). So C is
available for credential checks without new infrastructure.

**Committee (`IOracleCommittee`, model B).** Each member votes once per pool and `refSlot`
under the current member set; the vote that reaches the quorum forwards the report to the pool
in the same transaction. If the pool reverts (a malformed report, 5.3, or a stale one), that
vote reverts and is not spent, so the members who have not voted can still forward a corrected
report for the same `refSlot`. Votes already spent on a bad report stay spent: with 5 members
and a quorum of 3, two votes on a malformed report leave exactly three members, and votes split
across several bad reports can leave fewer than the quorum. That `refSlot` is then unreachable,
by design: the members move to the next slot (any `refSlot` above the pool's last one, not in
the future and not too old, is a new ballot for every member). Nothing was applied at the dead `refSlot`, so the
next report is still the frame's value report and no frame is lost. A new member set
(`setMembers`, through the timelock) also voids every open vote.

**Replacing dishonest members.** The committee keeps its address, so its pools do not see
`setMembers`: a held loss, a series and the counted days (5.5) reported by the old members still
count for the new ones. When members are replaced because they reported a false loss, the owner must
put `setMembers` and `setRole(ORACLE, committee)`, once for each pool of the committee, into **one**
timelock batch. `setRole` restarts the clocks also when the address stays the same. A routine member
change does not need this; it would only delay a real loss. The contracts do not enforce it.

After replacing a dishonest oracle or its members, the guardian rejects any report still held from
before the change. The reset does not clear it, and the guardian or the owner could still confirm it.

What a dishonest or compromised oracle (quorum) can do, and what limits it:

| Attack | Effect | Limit |
|---|---|---|
| Inflate within the rise bound, every frame | Mispricing that adds up over the frames: withdrawers overpaid, commission on fake rewards | Off-chain monitors compare reports with beacon data; the guardian pauses reports; the owner replaces the oracle. Proofs (5.7) shrink this |
| Inflate above the rise bound | None beyond the row above: the price moves by the bound at most | The next honest report drops the excess. `unrecognisedAssets` in `ReportApplied` shows it to monitors at once |
| Deflate within the loss bound | Depositors buy cheap; finalizing tickets get `min(...)`, a permanent loss to them. Losses add up: 5 % in each of 14 frames halves the price, and nothing is held | Same monitoring and response: the guardian must pause reports at the first false loss. After it, honest reports raise the price only within the rise bound, which can take years at 15 %. The owner can raise `MAX_REWARD_APR_BPS` for that time |
| Deflate above the loss bound | Step change in price | Report held; applied only by a second report `LOSS_CONFIRM_SLOTS` later or by the guardian, so the guardian has that window to reject |
| Confirm a front-run key | The pool stakes 31 CMU into a validator it does not own | Confirmation by EIP-4788 proof (v1.1) removes this trust |
| Withhold reports | No finalization, so withdrawals stall (claims of already-finalized tickets still work) | Owner replaces the oracle after the timelock. **Residual risk**; see D3 |
| Wrong `elReceivedWei` | Bounded by the real unaccounted balance | On-chain check |

The operator should **not** be the oracle, because the operator benefits from an inflated price
(commission). The full threat model, across all actors, is in 12.5.

**Who runs the members today.** Independent members are the target of D3, not the current state. For
now the maintainers run every member on their own servers, one key and one instance per server. **The
pools therefore trust the maintainers** for validator balances, exits and the timing of withdrawals:

- The committee protects against a failed or misconfigured server, not against the maintainers.
- The guardian and the timelock's proposer are the maintainers too. Where this document relies on the
  oracle quorum and the guardian being different parties (5.5, 12.5, D17), that protection starts with
  members outside the maintainers.
- If the maintainers also operate a pool, the operator is not separate from the oracle either.
- The committee starts with 3 members and a quorum of 2. It grows to 5 members and a quorum of 3 when five
  servers exist, and before pools take deposits from anyone other than the maintainers.
- A member is replaced with `setMembers` and an instance run by the new member. Neither the contracts nor
  the oracle software change.

### 5.5 Sanity bounds

There are two kinds of check.

**Structural checks** reject the report (`StaleReport` or `ReportOutOfBounds`), and nothing
changes:

| Check | Rule |
|---|---|
| `refSlot` | `> lastRefSlot`, after the slot of the block that applied the last report, `<= current slot` and at most `MAX_REPORT_AGE_SLOTS` = 900 slots old (computed from the immutable genesis time and slot length). The age limit applies to `submitReport` only: a held report can be confirmed at any age |
| `clProcessedDepositsGwei` | `<= totalDepositedGwei`. It can be lower than before, to correct a report that counted deposits too early; the value bounds cover what that changes |
| `elReceivedWei` | `<= address(this).balance - accountedBalance` now |
| Validator ids | Confirmed or invalid: from `Predeposited`. Invalid also takes a `Confirmed` key that is not staked yet, to undo a wrong listing. Exited: only from `Staked` or `ExitRequested` (slashed validators exit without a request). Dropped exit: from `ExitRequested`, or from `Exited` to undo a wrong listing, and only `EXIT_REQUEST_TIMEOUT` after that status was set. Confirmed also takes an `Invalid` key that has a pre-deposit, to undo a wrong listing; a removed key never |

**Value bounds** compare `rewards = post - pre` with the pool's value before the report:

| Bound | Formula | Value (D13, to revisit after the rehearsal) |
|---|---|---|
| Maximum rise | `base × MAX_REWARD_APR_BPS × min(Δt, MAX_REPORT_GAP) / (10 000 × 365 days)`. `base` is `pre` while no ticket is pending, else see below | 1500 bps a year (15 %); devnet 106 000 bps (1 060 %), see below. At most 200 000. `MAX_REPORT_GAP` 7 days, on chain 1912 1 day, so a long silence cannot unlock a big jump |
| Maximum drop | `pre × MAX_LOSS_BPS / 10 000`, per report | 500 bps (5 %) |

On a large network staking yields a few percent a year, so 15 % leaves room for fee and MEV spikes.
On a small one it is far higher: consensus rewards per CMU grow with 1 / √(total stake), and faster
slots multiply them. With 64 validators and 6 s slots the devnet paid 706 % a year (measured over
18 h on 2026-12-23; the formula gives at most 732 %). The devnet bound is 1.5 times that. A bound below
the real rate does not stop reports, but rewards pile up as unrecognised value and leavers miss them.
The price of the high bound is a weaker limit on a dishonest oracle: up to 1.45 % per frame, and 20 %
after a 7-day gap, against 0.02 % and 0.29 % at 1500 bps. Lower it through the timelock as the total
stake grows.

**On chain 1912 `MAX_REPORT_GAP` is 1 day**, because its bound starts high (below). One day is two report frames, so one
missed report costs almost nothing. After a longer gap the rewards above the bound wait in `unrecognisedAssets`
for later reports. Reports, withdrawal requests, claims and exits work as before. Two effects are accepted:

- **A holder who requests a withdrawal before those rewards are in the price loses their part of them for good.** The
  ticket fixes `maxAssets` at the request; the rest goes to the holders who stay. In a simulation, leaving right after a gap of
  7 days paid 0.3 % less than with a limit of 7 days at a bound of 4 071 bps, 1.3 % less at 15 768 bps and 8 % less at
  111 052 bps.
- **After a loss that waiting tickets share, `deposit` can stay closed longer** (4.2), because the price can take longer to
  make up for the loss. Without a loss a long gap does not close deposits.

**The bound is set per network, never inherited.** 1500 bps fits only a stake of about 5M CMU or more
at 6 s slots. Chain 1912 starts small too, so its deployment must set `maxRewardAprBps` itself,
from the total effective stake expected when pools start:

```
full rewards (bps a year) = 64 × 10 000 × (seconds per year / seconds per epoch) / √(stake in gwei)
maxRewardAprBps           = 1.5 × full rewards
```

`DeployStaking` enforces it: on chain 1912 it reverts without `expectedStakeGwei`, and everywhere it
is set it refuses a bound outside 1 to 2 times the full rewards. There is no deploy script for
chain 1912 yet; one must go through `DeployStaking`. Measure real rewards before the deployment and
again as the stake grows.

**The bound while tickets are pending.** Tickets are capped, so a rise goes to the free shares. `base` is the
value of the free shares, or the stake of 4.2, up to `priceStakeCap`, if that is more: `min(pre, max(free value, stake))`. Stake that waits
for its exit still earns, so normal rewards are not put off. CMU that only waits in the buffer to be paid out earns nothing
and adds nothing: otherwise one large ticket could lift the price of the others above the bound. The cost: a backlog
of value above the bound is recognised more slowly while tickets wait, and commission shares minted early grow with it.

**Price limit.** Each applied value report also stores the highest price until the next one: the price before it plus
its maximum rise. A holder who leaves within 7 days of a deposit gives up rewards (6.1), and these
lift the price of the others. Above the limit they become `unrecognisedAssets` and wait for later reports.
Each request also raises the limit to the price before the report plus what the stake could earn until then, spread
over the shares that stay. So a large deposit that leaves soon does not hold back the rewards of the others. A confirmed held
report never raises the price: if leavers gave up more than the loss during the hold, the rest waits for the next value report.

**Chain 1912 refuses devnet settings.** There `DeployStaking` also reverts unless all of these hold:

| Setting | Chain 1912 | Error |
|---|---|---|
| Timelock delay | 7 days (D4). A longer one would outlast the 10-day loss series (5.5) | `TimelockDelayTooShort`, `ValueNotAllowed` |
| Oracle | A committee of at least 3 members, never a single address (D3). `OracleCommittee` itself requires a quorum above half, so at least 2, and distinct, non-zero members | `CommitteeTooSmall` |
| Proposer and guardian | Contract code at both: a Safe (D4). An EOA is refused, also one with an EIP-7702 delegation. The script cannot check the Safe's own threshold | `NotAContract` |
| Genesis time | Not zero, not in the future, and the block time is a whole number of slots after it | `InvalidGenesisTime` |
| `seedAssets` | 1 CMU (D13) | `ValueNotAllowed` |
| `commissionTimelock` | At least 14 days (D2) | `ValueNotAllowed` |
| `forcedExitDelay` | 3 days (D13) | `ValueNotAllowed` |
| `maxLossBps` | 1 to 500 (D13) | `ValueNotAllowed` |
| `maxReportGap` | 1 day (D13) | `ValueNotAllowed` |
| `vettedKeyLimit`, `bufferTargetBps`, `maxRewardAprBps` | What `createPool` accepts | `ValueNotAllowed` |
| `lossConfirmSlots` | At least 2 frames, 14 400 slots (D13) | `ValueNotAllowed` |
| `minExitAge` | (16 + 256) epochs at the chain's slot time (D13): activation, then the exit rule of section 7 | `ValueNotAllowed` |
| `exitRequestTimeout` | (5 + 225) epochs at the chain's slot time (D13): the expected exit epoch, then one frame | `ValueNotAllowed` |

The three exit timings must match exactly. A shorter one breaks a rule of section 7. A longer one makes
users wait longer before they can force an exit. If D13 changes, the limits in `DeployStaking` change
with it. They apply to the deployment only: the owner can still change parameters through the timelock.
The script cannot tell whether `depositContract` and `secondsPerSlot` are the chain's own: compare both with the
chain's config by hand.

**Monitoring.** Watch `unrecognisedAssets` in `ReportApplied` in both directions. A rise is a
top-up, a false report, or a bound that is too low. A fall is either normal recognition or a loss,
and a loss it absorbs holds nothing and leaves `rewards` at zero or above. So alert when `rewards`
plus the change in `unrecognisedAssets` since the last report is negative: that is the real loss.

A 5 %
drop in one frame means correlated slashing of a large part of the pool; ordinary offline
penalties are far smaller.

A rise never holds a report. Anyone can top up a pool validator or send CMU to the pool, so a hold
would let a stranger stop deposits and finalization.

When a bound is broken:

| Case | Result | Released by |
|---|---|---|
| Rise above the maximum, from EL income, CL balances or both | **Applied up to the maximum.** All of `elReceivedWei` enters the buffer. The excess becomes `unrecognisedAssets`, outside `totalAssets`. Every value report computes it again from the full balances, so later reports recognise it within their own maximum, and a loss uses it up before it touches the price. Continuations leave it alone | Automatic |
| Drop above the maximum | **Held** (reason `MAX_LOSS`) | Applied automatically by a later report, at least `LOSS_CONFIRM_SLOTS` (D13: 2 frames) after the first held `refSlot`, that still breaks the loss bound and exceeds the loss that opened the window by at most `MAX_LOSS_BPS` of the pool. A larger loss opens a new window, and so does a loss reported more than 3 days after the one before it. Or the guardian or owner confirms early, or rejects; a rejected loss that keeps being reported applies after 10 days (below) |

While a report is held (`poolSummary().isReportHeld`, `heldReport()`):

- `deposit` reverts with `ReportIsHeld`: with a loss pending, new depositors would overpay.
- `predeposit`, `stake` and finalization stop. `submitReport` keeps running.
- `requestWithdraw`, `claim` and exits stay open. New tickets are safe: their value is
  `min(...)`, so they also bear a loss once it is confirmed.
- A newer value report replaces the held one. A held report starts a frame like any value
  report, so the replacement comes at least one frame (7 200 slots) after it (5.3); until then
  only the guardian or the owner can resolve the hold, and continuations wait:
  - If it passes the bounds, it is applied and the hold clears (the held report was a glitch).
  - If it breaks a bound again, it becomes the held report. The loss window still counts from
    the first held `refSlot`, unless the new loss exceeds the one that opened the window by more
    than `MAX_LOSS_BPS` of the pool, or came more than 3 days after the last loss report: then a new
    window opens. A loss that grows that fast every
    frame waits for the guardian.

**A rejected loss.** A rejection can be wrong, so it settles nothing by itself:

- `deposit` stays closed (`LossUnresolved`, `poolSummary().isLossUnresolved`) until a value report
  applies. Otherwise new users could pay the old price for a pool that has lost value.
- No ticket finalizes either. Continuations still apply and move validator statuses, but skip
  finalization. Otherwise leavers could be paid the old price, at the cost of those who stay.
- The first loss above the bound opens a *series*. Rejections do not end it. If the oracle still
  reports the loss 10 days after the first report, that report applies without another hold. The
  loss may exceed the first one by at most `MAX_LOSS_BPS` of the pool; a larger one starts a new
  series.
- A series ends when any value report applies, or when more than 3 days pass between two loss
  reports. So time without reports, such as a pause, does not count towards the 10 days.
- A loss report with 42 *counted* days behind it applies whatever its size. Growing losses or sparse
  reports could otherwise restart the series for ever. Each loss report adds the time since the one
  before it, at most 7 days (`MAX_COUNTED_LOSS_GAP`). So after a long silence or a pause the next loss
  is held like any other, and reports more than 7 days apart still end the block.
- **A new oracle starts every clock again**: the 42 days, the series and the loss window of a held
  report. Its first loss report is always held, so the guardian can reject it. The loss stays
  unresolved, so deposits stay closed and nothing finalizes. The guardian or the owner can still
  confirm or reject the report that was held.

So the block ends as long as the oracle reports. Any value report that applies ends it, and finalizes
tickets in the same transaction, at the new price:

| Next value report | Applies |
|---|---|
| No loss above the bound | At once |
| Same loss, not rejected, reports at most 3 days apart | After `LOSS_CONFIRM_SLOTS`, or when the guardian or owner confirms |
| Same loss, rejected every time | 10 days after the first report |
| Same loss, rejected, with every guardian pause used | At most about 34 days after the first report |
| Growing losses, or reports more than 3 days apart | 42 counted days after the first report |
| Reports more than 7 days apart | The seventh |
| Growing losses, rejected, with every guardian pause used | About 56 days after the first report |
| After a change of oracle | The same times, from the new oracle's first loss report |

Without any report nothing finalizes, blocked or not: that is the oracle silence of 5.4, or an owner
pause.

10 days is longer than the 7-day timelock: against a lying oracle, the owner replaces it within that
time, or the guardian pauses reports, which ends the series. 10 days is shorter than the 14-day
cooldown between guardian pauses, so a guardian that rejects and pauses all it can delays a real
loss by at most about 34 days, and by less once it is replaced (12.3).

The 42 days do give a lying oracle something the 10 days do not: a loss of **any size**, where the
series allows only about the size it opened with. The defence is to replace the oracle, which takes
the 7-day timelock and restarts the count (for a committee, see 5.4). One case is left: after 35
counted days, so at least six loss reports, a long silence can be followed by a loss of any size
without a hold. Some report after a long gap must apply, or reports far apart would block withdrawals
for ever.

The guardian (the 2-of-3 maintainers multisig) confirms a held report, together with the oracle
quorum that submitted it (D17). The timelocked owner can also confirm, but only after its delay;
the guardian exists so that a real loss does not freeze finalization for
the whole timelock delay. A confirmed report therefore needs both the oracle quorum and the
guardian multisig to agree; for now both are the maintainers (5.4). Every bound value is an owner
parameter, so changing one goes through the timelock. The values are fixed for now and are to be revisited after the devnet rehearsal
(D13, section 18).

### 5.6 Worked example

The pool holds 100 CMU buffered and 320 CMU across 10 validators (clBalance), with nothing in
flight. `totalAssets = 420`, `totalShares = 400`, so the price is 1.05.

Over the frame, the validators earn 0.8 CMU (clBalance 320.8 at `refSlot`), and one 0x02 partial
withdrawal of 0.5 CMU arrives in the pool (clBalance 320.3, `elReceivedWei = 0.5`).
Before: 420. After: 100.5 + 320.3 = 420.8. Rewards = 0.8.

With a 10 % commission and the price above the high-water mark, the commission is 0.08 CMU. It
is paid as `0.08 * 400 / (420.8 - 0.08) ≈ 0.07606` new shares to the recipient. The new price
is `420.8 / 400.07606 ≈ 1.05180`.

### 5.7 Proofs against beacon roots (EIP-4788, D15)

The EIP-4788 contract stores the parent beacon block root of each of the last 8191 blocks, keyed
by timestamp. A contract can check SSZ Merkle proofs against such a root:

- `block root → state_root → validators[i]`: pubkey, withdrawal credentials, slashed, exit epoch;
- `block root → state_root → balances[i]`: the balance.

Each proof is about 50 sibling hashes: 3 for the block header, 6 for `BeaconState`, about 40
for the list and 3 for the validator container.

| Use | What is proven | Cost (estimate, not measured) | Plan (D15) |
|---|---|---|---|
| Credential confirmation | `validators[i]` pubkey and `withdrawal_credentials`, for one key | One proof, roughly 50–80k gas, once per key | **Complement, v1.1.** Takes the oracle out of the front-run check (5.4) |
| Slashed and exited status | `validators[i].slashed`, `exit_epoch` | One proof per event | Complement; anyone can trigger loss handling or exit bookkeeping |
| Balances, replacing the oracle | `balances[i]` for **every** pool validator, every frame | Linear in validators: about 5–8M gas per report at 100 validators; past a block's practical budget at a few thousand | **Not in v1.** Possible only for small pools |
| Optimistic balances | The oracle also posts a Merkle root of per-validator balances. During a window, anyone can challenge one leaf with a 4788 proof; a successful challenge rejects the report | One proof per challenge, nothing when the oracle is honest | **Option for v2.** Low cost, removes most oracle trust |

Pros:

- For whatever is proven, the only trust is in the beacon chain; no committee is needed.
- Anyone can submit a proof, so it also works when the oracle is silent.

Cons and complexity:

- **Proof verifier.** It needs an SSZ verifier (sha256 precompile) and generalized indices that
  depend on the fork's `BeaconState` layout. When a fork pushes the field count past a power of
  two, the indices change (this happened at Electra). Each such fork needs a pool upgrade before
  it activates, or proofs stop working.
- **Completeness.** A proof shows one validator's balance; it cannot cheaply show that the list
  of pool validators is complete. The pool must track the beacon validator indexes (taken from
  the credential proofs) itself.
- **Freshness.** Roots live only 8191 slots (about 13.6 h on the devnet, about 27 h at 12 s
  slots) and are looked up by timestamp. Missed slots need care.
- **Prover.** An off-chain prover needs full beacon state
  (`/eth/v2/debug/beacon/states/{id}`). Whether the devnet's read-only beacon proxy exposes
  debug endpoints was not checked.
- **Audit surface.** More code goes into the upgradeable pool.

Decision (D15): v1 uses the oracle with bounds. v1.1 adds credential and slashed/exit proofs.
Optimistic balances are decided once v1 is running.

### 5.8 Rules for the oracle software

The pool cannot check these rules: they need beacon state it does not see. The oracle software is in
[CointMU-Oracle](https://github.com/Cointmu-ORG/CointMU-Oracle). **It must follow them before a pool
takes user deposits.** Every member applies the same public rules to the same state, so honest members always build the same report hash.

1. **Snapshot.** Take `refSlot` from the finalized chain only, since a wrong `Exited` status can be undone only `EXIT_REQUEST_TIMEOUT` later.
   Submit within 900 slots (5.3). "State at `refSlot`" means the beacon state and the execution state of
   the block at `refSlot`, or of the last block before it if the slot is empty. A beacon node that is asked
   for the state of an empty slot returns a later one, with the epoch processing in between already done:
   ask for the state at that block's own slot instead. "The epoch" in these rules is the epoch of that state.
2. **A slashed validator is reported as exited at once.** List every pool validator with
   `slashed == true` in the state at `refSlot` in `exitedValidatorIds`, if its pool status is `Staked` or
   `ExitRequested`. Do not wait for its balance.
   - The beacon chain ignores an exit request for a slashed validator. Listed as exited, it is no longer
     picked by forced exits or counted as 32 CMU on its way (7.1), so healthy validators exit instead.
   - Its balance stays in `clBalanceGwei` until it is swept (5.3 snapshot rule 1).
   - List it once. A second listing, such as after the sweep, reverts the whole report (`VALIDATOR_STATUS`).
   - Never list it in `droppedExitValidatorIds`.
3. **Only tickets that exist at `refSlot`.** `finalizeUpToRequestId` is `nextRequestId() - 1` read at
   `refSlot`, or 0 when rule 4 or rule 7 says wait. A ticket created after the snapshot may react to news the
   snapshot does not show yet. An unresolved loss needs no rule: the pool itself then finalizes nothing,
   and finalizes again in the report that resolves it (5.5).
   - **In a continuation** the limit is `nextRequestId() - 1` read at the `refSlot` of the *opening*
     report, because tickets are paid at that report's price. Later tickets wait for the next value
     report. The pool does not check this: it finalizes any existing ticket up to the given id.
4. **No finalization before a large slashing penalty.** The main penalty of a slashing lands 4 096 epochs
   after it (9.1 days at 6 s slots, 18.2 days at 12 s), but its size can be estimated at once. While the
   estimate for the pool is above 0.1 % of `totalAssets()`, `finalizeUpToRequestId` is 0:

   ```text
   state, epoch  = beacon state at refSlot, and the epoch of that state
   T             = get_total_active_balance(state)                        gwei
   perIncrement  = min(3 * sum(state.slashings), T) // (T // 10^9)        gwei per 1 CMU
   projected     = sum over the pool's validators with
                     slashed and epoch + 4096 <= withdrawable_epoch
                   of perIncrement * (effective_balance // 10^9)          gwei
   wait          = projected * 10^9 * 1000 > totalAssets() at refSlot     wei
   ```

   - All divisions are integer divisions. This is `process_slashings` of the consensus specs (Electra),
     applied to the slashings known so far. 3, 4 096 (half of `EPOCHS_PER_SLASHINGS_VECTOR`) and 10^9 are
     `PROPORTIONAL_SLASHING_MULTIPLIER_BELLATRIX`, a preset value and `EFFECTIVE_BALANCE_INCREMENT`:
     check them against the chain's config, and check the formula at every fork.
   - "The pool's validators" are those of 5.3 snapshot rule 1, whatever their pool status. After
     rule 2 a slashed one is already `Exited` in the pool.
   - Every report calculates it again. More slashings on the network raise it, and the wait ends with the
     first value report whose state is past the penalty: `epoch + 4096 > withdrawable_epoch`.
   - **A continuation needs both slots clear.** It pays the price of its opening report. So
     `finalizeUpToRequestId` is 0 unless rule 4 allows finalization at the `refSlot` of the opening report
     and at its own. Otherwise a penalty that lands between the two would be missed.
   - Balances, validator lists and all other fields are reported as usual.

   Examples, one validator of 32 CMU slashed and no other slashing:

   | Active stake | Projected penalty | Finalization waits for pools below |
   |---|---|---|
   | 2 048 CMU | 1.5 CMU | 1 500 CMU |
   | 1 000 000 CMU | 0.003072 CMU | 3.072 CMU |

5. **Every member finds the same `refSlot`.** Members do not talk to each other, so the slot follows from
   on-chain state:

   ```text
   landed        = slot of the block that applied the last report (lastReportTimestamp)
   value report  : base = max(lastValueRefSlot + 7200, landed + 1)
                   before the first value report: base = lastRefSlot + 1
   continuation  : base = max(lastValueRefSlot, landed) + 1
   candidates    : base, base + 128, base + 256, ...
   ```

   - Members vote on the oldest candidate that is final and can still land within the 900 slots of 5.3,
     then on the next one, until a report lands. So a slot where the votes were split, and a time without
     reports, need no rule of their own.
   - `lastValueRefSlot` is the `refSlot` of the last value report, applied or held (5.3). A candidate for a
     continuation stays below `lastValueRefSlot` + 7 200.
   - The snapshot is always later than the block that applied the last report, so the pool's state in it
     already includes that report. The pool enforces this (5.3): votes for an older snapshot are void.
6. **Every member builds the same lists.**
   - Each validator gets at most one outcome. A slashed one follows rule 2.
   - **Confirmed** looks at the credentials only. A key that is already exiting or slashed is confirmed too.
   - **Exited** without a slashing: `withdrawable_epoch <= epoch`, with the epoch of the snapshot's state
     (rule 1), and one of these is true in that state:
     - the validator's balance is below 16 CMU (16 * 10^9 gwei);
     - `withdrawable_epoch + 1 + len(state.validators) // 256 <= epoch` (integer division), whatever the
       balance is.

     Do not test for a balance of 0: a deposit by anyone, or a sync committee reward, can leave a balance
     after the sweep. That balance stays in `clBalanceGwei` until it is swept. 256 is 32 slots x 8
     withdrawals, the places that pending partial withdrawals leave free in a payload: check it at every fork.
   - **Dropped** means the beacon chain has no exit for the validator: `exit_epoch` is `FAR_FUTURE_EPOCH`. An
     exit that waits in the queue has an `exit_epoch`, so it is not dropped, although the validator is
     still active. Also `updatedAt + EXIT_REQUEST_TIMEOUT <= timestamp` of the snapshot's execution block,
     with the validator's `updatedAt` in the pool at that block.
   - **Undo.** A validator whose pool status is `Exited` although it is not slashed and its `exit_epoch` is
     `FAR_FUTURE_EPOCH` is listed as dropped, with the same timeout. An `Invalid` key with a pre-deposit
     whose beacon validator has the pool's credentials is listed as confirmed. A `Confirmed` key whose beacon
     validator has other credentials is listed as invalid. If the operator stakes that key before the report lands,
     the report reverts, and the members make a new one at a later `refSlot`. `clProcessedDepositsGwei` follows the beacon state too, also
     when it is lower than in the last report.
   - With more than 300 ids, a report takes the lowest 300 ids, counted over the four lists together.
   - A continuation lists the ids that belong in the same list both at the opening report's `refSlot` and at
     its own. Ids that became due later wait for the next value report.
7. **No finalization while a pre-deposit is known to be lost.** The pool counts a pre-deposit in full until
   the beacon chain has processed it. `finalizeUpToRequestId` is 0 while the state at `refSlot` shows,
   for a pool key whose pre-deposit is not in `clProcessedDepositsGwei` yet, that the pool will not get
   that 1 CMU back:
   - a validator with that pubkey exists and its credentials are not `withdrawalCredentials()`; or
   - no such validator exists, and an earlier entry for the pubkey in `pending_deposits` has a valid
     signature and other credentials; or
   - no such validator exists, no earlier entry with a valid signature exists, and the pool's own
     signature is invalid.

   The wait ends with the first value report that has the deposit processed: that report shows the loss, and
   every ticket bears its part. The pool does not check this rule. A deduction on-chain for every pre-deposit
   in flight would let an operator lower honest tickets at no cost.

What rule 4 costs, and what it leaves open:

- Tickets wait up to about 9.1 days (18.2 days at 12 s slots) after a slashing, longer if more validators
  are slashed meanwhile. They bear the penalty like every other share. Claims of finalized tickets stay
  open. Each slashing extends the wait at most once, and a validator can be slashed only once, but an
  operator that gets its validators slashed one after another can prolong it. The owner then replaces the
  operator and exits the remaining validators.
- **Deposits stay open at a price without the penalty.** The guardian should pause deposits while rule 4
  applies. Its pause lasts 14 days at most, so at 12 s slots the owner must schedule a pause as well.
- Up to 0.1 % of the pool can still be avoided by leaving early. So can the attestation penalties a
  slashed validator pays every epoch until it is withdrawable: they show up report by report, like
  offline penalties, and are not in the estimate.
- A dishonest quorum can ignore the rules. Anyone can recalculate them from public state, so monitors
  must compare each report with them (12.5).

## 6. Withdrawals

### 6.1 Flow

```mermaid
sequenceDiagram
    actor U as User
    participant P as StakingPool
    participant O as Oracle
    U->>P: requestWithdraw(shares)
    P->>P: move shares to escrow, maxAssets = convertToAssets(shares), capped at their cost basis within 7 days of U's last deposit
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
    Pending --> Pending: report pays a part, claim takes it
    Finalized --> Claimed: claim by owner
    Claimed --> [*]
```

Rules:

- **Value is `min(value at request, value at finalization)`.** A pending ticket stops earning
  rewards at once but still bears losses until finalized. This stops a holder who sees a
  slashing coming from leaving at the old price. The rewards a ticket gives up stay with the
  remaining holders.
- **Leaving within 7 days pays at most the deposit.** Until 7 days after the account's last deposit
  (`EARLY_EXIT_WINDOW`), `maxAssets` is also at most the cost basis of the requested shares, and at most what they were worth
  when the window began plus the deposits since. The second limit matters for an account with a loss:
  its cost basis is above the value of its shares, which would leave room for rewards. Losses
  still count. The rewards given up stay with the remaining holders. Without this rule a large deposit
  could take most of the rewards that were earned before it but recognised after it (5.5), and leave.
  - The window belongs to the account, not to each deposit: **a top-up restarts it for all of the
    account's shares**, older rewards included. Nothing is lost by waiting. The app must warn before a
    top-up and before an early withdrawal (`positionOf().fullValueFrom`, and `withdrawableAssets` for
    what a request for all shares is worth now).
  - A further deposit inside the window restarts its time, but not the limit: rewards since the window
    began stay out until it ends.
  - Shares are not transferable (D6), so the window cannot be avoided by moving them. If that ever
    changes, cost basis and window must move with the shares.
  - Commission shares have no deposit behind them, so the splitter is never capped.
- **A partial request is worth at least 0.1 CMU** (`MIN_WITHDRAWAL`, else `WithdrawalTooSmall`), so
  filling the queue ties up real CMU. A request for all free shares has no minimum, so nobody is left
  with shares that cannot leave. Shares without a cost basis (commission) are exempt; the splitter
  queues a payee's whole share at once, so it cannot be used to fill the queue.
- Tickets finalize **in id order** (FIFO) and only in `submitReport`. This avoids pricing a
  ticket against a stale report.
- After a slashing that costs the pool more than 0.1 %, the oracle finalizes nothing until the main
  penalty has landed (5.8 rule 4).
- **A ticket can be paid in parts.** If the buffer covers only a part of the oldest ticket (at least 0.1
  CMU), the report finalizes that part (`WithdrawalPartlyFinalized`) and the ticket stays `Pending` for
  the rest. Shares and `maxAssets` fall by the same fraction, so the rest is worth what it was, still
  bears losses, and keeps its place and age. The owner can `claim` each part at once. So one large ticket
  does not keep CMU idle, and a pool that winds down pays out all it has.
- Otherwise finalization needs `bufferedAssets >= assets`. CMU in `reservedAssets` belongs to its ticket
  and is out of `totalAssets`.
- `requestWithdraw` and `claim` are **never paused**.
- `claim` pays the ticket owner only.

### 6.2 Buffer

The buffer is the unstaked part of the pool. Its CMU is spent in this order:

1. `reservedAssets` (finalized tickets): untouchable.
2. Pending tickets (`pendingWithdrawalAssets`).
3. The buffer target: `BUFFER_TARGET_BPS` of totalAssets (D13: 500 = 5 %), so small
   withdrawals finalize at the next report without any exit.
4. Only the excess may be staked. `stake` reverts with `InsufficientBuffer` otherwise.

**Keys with only a pre-deposit.** A key with 1 CMU never becomes active, so the beacon chain cannot exit
it, and `stake` may not spend CMU that the queue needs. `depositAndStake(ids)` is the way out: while the
queue is uncovered (7.1 rule 4), anyone can deposit the missing 31 CMU of `Confirmed` keys. The depositor gets
shares like for any deposit, and the CMU goes straight to the keys. Later their exit returns 32 CMU each. The depositor
carries the usual risk of the pool for that time.

### 6.3 Waiting times

Times in epochs; the devnet has 6 s slots (an epoch is 192 s), shown next to 12 s slots for
comparison. CointMU production slot time is not decided.

| Step | Epochs | Devnet (6 s) | 12 s slots |
|---|---|---|---|
| Buffer covers the ticket: wait for the next report | ≤ 1 frame (`REPORT_FRAME_EPOCHS`, D13: 225) | ≤ 12 h (devnet test frame can be 10 epochs ≈ 32 min) | ≤ 24 h |
| Operator notices the shortfall and requests an exit | ≤ 1 frame (operator SLA) | | |
| Exit queue: `exit_epoch` ≥ current + 1 + `MAX_SEED_LOOKAHEAD` (4), plus churn (devnet: min churn 128 CMU/epoch = 4 validators/epoch) | ≥ 5 | ≥ 16 min | ≥ 1 h |
| `MIN_VALIDATOR_WITHDRAWABILITY_DELAY` | 256 | 13.65 h | 27.3 h |
| Withdrawal sweep reaches the validator (≤ 16 withdrawals per block) | < 1 for small sets | minutes | minutes to days on a big chain |
| Next report finalizes the ticket | ≤ 1 frame | | |
| Only after a slashing above 0.1 % of the pool: wait for the main penalty (5.8 rule 4) | ≤ 4 096, more after further slashings | ≤ 9.1 days | ≤ 18.2 days |

With exits and without a slashing, the worst case on the devnet is about 1 day, and about 3 days at 12 s slots, longer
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
contract keeps any overpayment, so the pool sends exactly the current fee. Who pays, and how
spam is kept in check, is in 7.1.
The beacon chain **silently ignores** a request it cannot apply: the validator is not active
long enough, already exiting, or (for partials) not 0x02 or without excess balance. The pool
cannot see that. So `ExitRequested` validators may be requested again, and the oracle reports
actual exits.

When an exit is triggered:

| Trigger | Caller | Condition |
|---|---|---|
| Normal liquidity | Operator (`requestValidatorExits`) | Pending tickets exceed the buffer and exits already in flight. Operator SLA: within one frame |
| Forced liquidity | **Anyone** (`triggerForcedExits`) | The oldest pending ticket is older than `forcedExitDelay` (D13: 3 days; devnet 1 h) **and** `bufferedAssets + exitingValidators × 32 CMU < pendingWithdrawalAssets`. The pool picks the `Staked` validators with the lowest ids that were staked at least `MIN_EXIT_AGE` ago; the count is `forcedExitCount()` = `ceil(shortfall / 32 CMU)`, capped by `maxValidators` |
| Operator removal or misbehaviour | Owner (`requestValidatorExits`) | Governance decision, timelocked |
| Wind-down | Operator or owner | Pool `Closed` in the registry |
| Slashing | Beacon chain | Automatic; the oracle reports it exited at once, before its balance arrives (5.8 rule 2) |

The operator can also exit with a signed voluntary exit at any time. That only returns CMU to
the pool, so it needs no protection.

### 7.1 Exit request fees and spam

The EIP-7002 fee is dynamic: `fee = fake_exponential(1 wei, excess, 17)`. `excess` counts queued
requests above the target of 2 per block, and it is updated once per block. Each extra queued
request raises the fee by about 6 %. The fee is normally 1 wei, but anyone can push it up by
flooding the contract with requests for their own validators. Once the flood stops, the excess
drains by 2 requests per block.

Rules:

1. **The caller always pays, from `msg.value`. Pool funds never pay a fee.**
   - The pool reads the fee (`exitRequestFee()`) and requires `fee × count <= msg.value`
     (`InsufficientFeeValue`).
   - It forwards exactly `fee` per request and refunds the rest to `msg.sender`, last and under
     the reentrancy lock.
   - `msg.value` is never added to `accountedBalance`. A failed refund reverts the whole call
     instead of leaking CMU into rewards.
2. **The caller sets a ceiling.** `maxFeePerRequest` (`ExitFeeAboveLimit`) protects a caller whose
   transaction lands after the fee was pushed up.
3. **No reimbursement (D16).** `triggerForcedExits` never pays fees back from the pool, so exits
   cannot drain it. The caller is usually a user waiting in the queue, and at normal fees the
   cost is negligible.
4. **Spam exits nothing extra.** The forced path runs only once the oldest ticket is older than
   `forcedExitDelay`. It exits at most `forcedExitCount()` validators:
   `ceil((pendingWithdrawalAssets - bufferedAssets - exitingValidators × 32 CMU) / 32 CMU)`.
   `ExitRequested` validators already count towards the shortfall, so calling again exits
   nothing more. A call with nothing to do reverts (`ForcedExitNotAllowed`). An attacker only
   wastes their own gas and fees.
5. **No wasted requests.** The forced path skips validators the beacon chain would ignore:
   those staked less than `MIN_EXIT_AGE` ago (activation plus `SHARD_COMMITTEE_PERIOD`,
   256 epochs), and those still in the partial cooldown (rule 8). If a request is dropped
   anyway, the oracle reports the validator in `droppedExitValidatorIds` after
   `EXIT_REQUEST_TIMEOUT`, counted from the first request: a repeat request does not restart it.
   It returns to `Staked`: it no longer counts as an exit in flight, so
   it counts towards the shortfall again. The pool counts the drops of each validator, because the
   beacon chain may ignore the same one every time. The forced path takes only validators with the fewest drops
   (`test_forced_picksTheFewestDropsFirst`), so one call may exit fewer than allowed; the next call takes the others.
   It waits for one of them that is in the partial cooldown, but not for one that is only too young. So every validator
   gets its turn, however many others never exit. `stake` starts again at 0 drops.
   The wait is bounded: after `forcedExitDelay`, at most `24.3 + (k - 1) × 36 + 15.4` hours (6 s slots, a value report
   every 12 h) for `k > 0`, where `k` is the number of requests that the beacon chain ignores first: for each such validator,
   the drops of the next validator that can exit, plus 1, minus its own drops.
   Undoing a wrong `Exited` listing adds no drop. The pool does not expire an `ExitRequested`
   validator on its own: on-chain, a slow real exit (exit churn plus 256 epochs to withdrawable)
   looks the same as a dropped one. Only the oracle sees the beacon state (`exit_epoch`), so
   only the oracle reports a drop.
6. **Bounded gas.** `maxValidators` caps the work in one call.
7. **Operator and owner exits** (`requestValidatorExits`, `requestPartialWithdrawal`) follow
   rules 1, 2 and 6, and are limited to those roles. An operator who exits without need only
   returns CMU to the pool, which they could also do with a voluntary exit signed by the BLS key.
   **Partial withdrawals are refused while the queue is uncovered**
   (`pendingWithdrawalAssets > bufferedAssets + exitingValidators × 32 CMU`, error
   `WithdrawalQueueUncovered`). The beacon chain ignores a full exit while the validator has a
   pending partial withdrawal (about 256 epochs). Without this rule, an operator could request a
   small partial and then an exit on every validator: the exits would count towards the
   shortfall (rule 4) yet never happen, so forced exits would stay off. A partial requested
   before a shortfall is handled by rules 8 and 9.
8. **Partial cooldown.** The pool records the slot of each validator's last partial request. For
   `PARTIAL_EXIT_COOLDOWN_SLOTS` after it, the forced path skips that validator and picks
   another one with as few drops, or waits if there is none (rule 5). The cooldown is a constant: (`MIN_VALIDATOR_WITHDRAWABILITY_DELAY` 256 +
   exit-epoch lookahead 5 + margin 27) epochs × 32 slots = **9 216 slots** (15.4 h at 6 s
   slots). It is not a parameter, because it follows beacon constants that are fixed per chain.
   A partial can stay pending longer when the exit churn is congested; the dropped-exit path
   (rule 5) is the fallback for that. If every candidate is too young, or those with the fewest drops are still cooling down,
   `triggerForcedExits` reverts `ForcedExitNotAllowed(eligibleAt)`, with `eligibleAt` the
   earliest time (Unix seconds) one of them becomes selectable, or 0 if there is no `Staked`
   validator. After the owner raises `MIN_EXIT_AGE` the time can be too early; then call again.
   An operator can request a partial just before a timelocked exit by the owner, and the beacon chain then ignores
   that exit. So the owner replaces the operator first, and runs the exits at least 9 216 slots later, as a separate operation.
9. **Only a request that can work counts.** `requestValidatorExits` sends the request for every listed
   validator, but the validator becomes `ExitRequested`, and counts as 32 CMU on its way, only if it
   passes the two checks of rule 5 and no report has dropped its exit before. Otherwise it stays `Staked`: the forced path can pick it once it is
   ready, and partials stay refused while the queue is uncovered. If the beacon chain does act on such a
   request, the oracle reports the validator as exited from `Staked`. Until then `forcedExitCount()` does not see
   that exit, so the forced path can exit one more validator than needed. That costs rewards, not principal.
10. **An `Exited` validator can be requested again.** Its status does not change. So a batch prepared in
    the timelock does not revert because one validator exited first, and the owner or operator can still
    exit a validator that a report listed as exited by mistake.

What remains: a flooder can raise the global EIP-7002 fee for everyone, their own requests
included, for as long as they keep paying exponentially more.

## 8. Withdrawal credentials: 0x02 (D5)

The pool builds its own credentials: `0x02 ++ 11 zero bytes ++ address(this)`
(`withdrawalCredentials()`).

**Decided: 0x02 (EIP-7251 compounding), 32 CMU per validator (D5).** Reasons:

- **Liquidity without exits.** With 0x02, EIP-7002 partial withdrawals (`amount > 0`) can pull
  excess balance above 32 CMU on demand. With 0x01 the only tool is a full exit.
- **Compounding.** Rewards stay staked and earn (effective balance up to 2048 CMU) instead of
  being swept to an idle buffer.
- **Future consolidation.** 0x02 validators can be consolidated (EIP-7251 contract,
  `0x0000BBdDc7CE488642fb579F8B00f3a590007251`, verified on the devnet) to cut the key count.
- The devnet already runs both types (validators 60 to 63 are 0x02), so both paths can be tested.

Trade-offs against 0x01, the alternative:

- With 0x01, rewards are **skimmed automatically** to the pool, so the buffer refills on its own.
  With 0x02, rewards stay on the beacon chain until the operator, or the forced path, requests a
  partial withdrawal. The oracle must account for them either way.
- Slashing penalties scale with effective balance. One large 0x02 validator concentrates risk. v1
  limits this by staking **32 CMU per validator** (`stakePerValidatorGwei`); growth comes from
  compounding only.
- 0x02 depends on Electra-era features (EIP-7251, EIP-7002 partials). All are live on the devnet.

## 9. Commission (D2, D9, D14)

- `commissionBps`, in basis points of **rewards only**, never of principal. **Default 1000
  (10 %)** (D2): the value the owner passes to `createPool` unless there is a reason not to.
- **High-water mark** (D14): commission is charged only on the part of the rewards that
  lifts the share price above its previous peak (`highWaterMark()`). After a slashing loss,
  rewards first rebuild the old price, without commission. The mark is taken at the end of every
  report, after finalization: the rewards a finalized ticket gives up lift the price too.
- Paid by minting new shares to `commissionRecipient()`: no CMU moves. The recipient exits
  through the normal queue.
- **Cap:** `maxCommissionBps()`, immutable per pool, set at creation from a registry-wide
  constant: 2000 = 20 % (D2).
- **Changes:** `proposeCommission(newBps)` by the operator.
  - A decrease applies at once (`CommissionChanged`).
  - An increase waits `commissionTimelock()`: 14 days, more than the worst-case withdrawal time,
    so users can leave first, and 7 days more than the timelock, so the owner has 7 days to schedule
    `cancelCommission()`; devnet: 1 h (D2). Then anyone calls `applyCommission()`, within
    14 days: after that the proposal has expired (`CommissionProposalExpired`) and needs a new one, so an
    old proposal cannot surprise people who deposited later.
  - The owner can `cancelCommission()`.
  - Replacing the operator cancels a pending increase: the new operator proposes again and waits.
- **Recipient** (D9): the commission splitter (9.1), for every pool.

### 9.1 Commission splitter (D9)

The commission is split like the protocol fee of ETH pooled staking (for example Lido, where
the fee is shared between node operators and the DAO treasury). Interface:
[`ICommissionSplitter`](../src/interfaces/ICommissionSplitter.sol).

| | |
|---|---|
| Deployment | One splitter for all pools, deployed by the registry's constructor (`commissionSplitter()`). `createPool` refuses any other `commissionRecipient` (`InvalidCommissionRecipient`) |
| Split | `operatorShareBps()` to the pool's operator, the rest to `treasury()`. Starts at 5000: **50 % operator, 50 % team treasury** |
| Owner | The governance `StakingTimelock`. `setOperatorShareBps` and `setTreasury` wait for the timelock delay |
| Attribution | **Per report.** The operator, ratio and treasury in effect when a report mints the commission decide who owns it, for good |

**Earned commission is never changed by a later change.** When a report mints commission shares
to the splitter, the pool calls `onCommissionMinted(operator(), shares)` in the same
transaction. The splitter reads its current ratio and treasury and records the shares at once:
`shares × operatorShareBps / 10 000` (rounded down) to that operator, the rest to that treasury
(`CommissionAttributed`). From then on they are that payee's shares:

- A replaced operator keeps everything attributed while they were the operator, and the new
  operator gets nothing of it.
- A new ratio or treasury applies only to commission minted after the change.
- Until redeemed, each payee's shares earn rewards and bear losses like any other shares, so
  each payee carries the result of its own shares only.

The amounts are recorded in **shares**, not CMU: the commission only becomes CMU when it is
redeemed through the queue, days later, and its value moves in between. Recording a CMU amount
at mint time would promise CMU the shares might not be worth after a loss.

Option chosen: **(a) attribute per report**, not **(b) settle first** (settle all pending
commission with the old values inside every change):

| | (a) Per report (chosen) | (b) Settle first |
|---|---|---|
| Hooks | One: pool → splitter at each report that mints commission | Two: the pool's operator change must call the splitter, and the splitter's setters must settle |
| Ratio or treasury change | Nothing to do | Settle every pool in the governance transaction: a loop whose gas grows with the pool count, and one failing pool blocks the change |
| Unattributed commission | Never exists | Exists between changes; correctness depends on no change path forgetting to settle |
| Cost | Fixed, a few storage writes per report | Per change, proportional to the pools |

Shares are not transferable in v1 (D6), so the splitter cannot hand shares on. It redeems each
payee's shares like any user:

```mermaid
sequenceDiagram
    actor Y as Payee
    actor A as Anyone
    participant S as CommissionSplitter
    participant P as StakingPool
    P->>S: report mints commission shares to S
    P->>S: onCommissionMinted(operator, shares)
    S->>S: attribute: operator shares × bps / 10 000, treasury the rest
    Y->>S: requestRedeem(pool, payee)
    S->>P: requestWithdraw(shares attributed to payee)
    Note over P: ticket finalizes like any other (section 6)
    A->>S: claimRedeem(pool, requestId)
    S->>P: claim(requestId)
    P->>S: assets
    S->>S: credit all assets to the request's payee
    A->>S: release(payee)
    S->>S: send the credited CMU to the payee, never to the caller
```

Rules:

- The splitter accepts only pools of the registry (`UnknownPool`), as callers of
  `onCommissionMinted` and as arguments.
- `onCommissionMinted` only writes storage (its only call is `registry.isPool`), so it cannot
  revert for a registry pool. A revert there would block the pool's reports (12.5).
- Only the payee can call `requestRedeem`: queued shares stop earning, so the moment is the payee's
  choice. A payee must therefore be an account that can make calls, such as a Safe.
- Anyone can call `claimRedeem` and `release`. Each one can only move CMU along the fixed path
  pool → splitter → payee, so open calls cost nothing but the caller's gas.
- The operator's part rounds down; the treasury gets the remainder, so no share is left
  unattributed. Invariant: per pool, the shares attributed to all payees plus the shares in the
  splitter's open requests equal the splitter's shares in that pool.
- Payees **pull** with `release`. A payee that cannot receive CMU blocks only its own payout, never
  the other payee's.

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
4. **Vetted key limit.** The owner caps how many keys the operator may have (`VETTED_KEY_LIMIT`).
   Exited keys do not count, so a pool that turns its stake over does not run out of keys.
   Removing a key that never got a deposit frees its slot: the next key added takes over its id, so
   indexers must follow `ValidatorAdded`. A new operator can thus clear the keys the old one left. A key
   that lost its pre-deposit keeps its slot for good. An `Exited` key keeps it for 60 days
   (`EXITED_KEY_RETENTION`), so a later report can undo a wrong listing (5.5) and the balance of a slashed
   validator is normally swept first; then the operator can
   remove it. Raise the limit in small steps, as keys are used, never
   straight to the maximum: an operator can waste every slot it is given, at 1 CMU of the pool each.
   This bounds both the 1 CMU exposure and bad keys. It also bounds the forced-exit scan
   (7.1), so `setParameter` and `initialize` refuse more than **1 500** keys
   (`MAX_VETTED_KEY_LIMIT`), and `addValidators` refuses more than 1 500 slots, `Exited` keys included. The worst-case `triggerForcedExits` (every key but the last in
   the partial cooldown) costs about 6 000 gas per key: 6 329 388 gas at 1 000 keys and 9 395 298 gas at 1 500 keys. With a different number of drops for each key it is 9 458 183 gas at 1 500 keys. With Osaka the binding limit is
   the EIP-7825 transaction gas cap, 2^24 = 16 777 216, which is below the block gas limit
   (devnet 60M; mainnet genesis 30M). At 1 500 keys the worst case is 56 % of the
   transaction cap, which leaves room for gas repricing.

An invalid BLS signature on the pre-deposit also loses 1 CMU: the beacon chain skips the deposit.
EIP-2537 (BLS12-381 precompiles, live since Prague) would allow checking the signature in
`addValidators`, at a gas cost per key. v1 does not: the maintainers accept the 1 CMU
pre-deposit risk, bounded by the vetted key limit (D8).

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
    ExitRequested --> Exited: report (balance swept, or slashed)
    Exited --> Staked: report undoes a wrong listing
    Invalid --> Confirmed: report undoes a wrong listing (keys with a pre-deposit)
    Confirmed --> Invalid: report undoes a wrong listing
    Exited --> Invalid: removeValidators, 60 days later
    Exited --> [*]
    Invalid --> Registered: addValidators reuses the id (removed keys only)
    Invalid --> [*]
```

## 11. Registry and factory

`IStakingPoolRegistry`:

- `createPool(PoolParams)` is `payable`, owner only in v1 (D7). In one transaction it deploys a
  `BeaconProxy`, initialises it, seeds it with `msg.value == seedAssets()` as dead shares (4.1)
  and lists it `Active`. It emits `PoolCreated(pool, operator, name, commissionBps, seedAssets)`.
- Listing status (`Active`, `Closed`, `Delisted`) is display state for the app. It is separate
  from the pool's own pause flags. `Closed` hides the deposit button. `Delisted` hides the pool
  from the default list, and users can still withdraw. To stop deposits on-chain the owner also
  pauses the pool, but only once no `Confirmed` key is left: a pause also stops `stake` and `depositAndStake`,
  the only ways to get the pre-deposit of such a key back.
- `getPools(offset, limit)` returns `PoolInfo` rows with live figures read from each pool (name,
  operator, commission, total stake, status, paused flag, validator count), plus `total` for
  pagination. `limit <= maxPageSize()`.
- `getPool(pool)`, `isPool(pool)`, `poolsOf(operator)`, `beacon()`, `commissionSplitter()`.
- **Commission recipient.** The registry's constructor deploys the commission splitter (9.1),
  bound to this registry, and keeps its address as an immutable `commissionSplitter()`.
  `createPool` reverts with `InvalidCommissionRecipient(recipient, expected)` unless
  `params.commissionRecipient` is that splitter. Pools created later by the owner Safe through
  the timelock, without the deploy script, get the same check. Registry and splitter are
  therefore deployed, and replaced, together.
- The constructor rejects `seedAssets == 0` (`InvalidSeed(0, 0)`); D13 sets 1 CMU.
- The pool name is set at creation and fixed in v1, so the registry and the pool never disagree.

## 12. Safety

### 12.1 Pause

| Function | `pauseDeposits` | `pauseReports` |
|---|---|---|
| `deposit`, `addValidators`, `predeposit`, `stake` | blocked | |
| `submitReport` (accounting, finalization), `confirmHeldReport` | | blocked |
| `rejectHeldReport` | open | open |
| `requestWithdraw`, `claim` | **open** | **open** (new tickets wait for reports) |
| `requestValidatorExits`, `requestPartialWithdrawal`, `triggerForcedExits` | **open** | **open** |
| `proposeCommission` | open (an increase is timelocked anyway) | open |

The guardian or owner pauses; only the owner unpauses. `pauseReports` exists for a suspected
oracle compromise. It freezes the share price instead of letting a bad report through.

**A guardian pause is limited.** It ends by itself after 14 days, twice the 7-day timelock, so
governance has time to replace a bad oracle. It cannot be extended, and the guardian may pause the
same thing again only 14 days after it ended. An owner pause has no end. `unpauseDeposits` and
`unpauseReports` end both kinds, and the guardian's cooldown then starts at once. A new guardian ends
the old one's pauses and starts without a cooldown. `guardianPauseEnds()` gives the end times; no
event marks an end. The flags in `poolSummary()` cover both kinds.

**The owner's ways out of a guardian pause:**

| Situation | Way out | Time |
|---|---|---|
| The guardian cooperates | Timelock operation `unpauseReports` | 7 days |
| The guardian cancels every operation | `StakingTimelock.replaceGuardian` (12.3), which also ends the pause | 7 days |
| Nobody acts | The pause ends | 14 days at most |

`confirmHeldReport` is blocked during a pause for the owner too. To confirm a held loss without
reopening reports, the owner schedules one batch: `unpauseReports`, `confirmHeldReport`,
`pauseReports`.

A held report (5.5) has the same effect as `pauseDeposits` on deposits and staking, and also
stops finalization. It clears when the report is confirmed, rejected or replaced. Withdrawal
requests, claims and exits stay open in every case.

### 12.2 Reentrancy and external calls

| Call | Target | Guard |
|---|---|---|
| `claim` payout | The ticket owner (may be a contract) | Checks-effects-interactions plus a transient-storage reentrancy lock (`ReentrancyGuardTransient`, EIP-1153) |
| Fee refund in exit functions | `msg.sender` | Same lock; refund last |
| Beacon deposit | The chain's deposit contract (`depositContract()`), an immutable of the implementation. The constructor refuses any code but the official contract's | No role can change it; only an upgrade can. Value from the buffer accounting |
| Exit / partial request | EIP-7002 contract (system, fixed address) | Exact fee, failed call reverts (`ExitRequestFailed`) |
| `onCommissionMinted` in a report | The commission splitter (`commissionRecipient`): the registry's own splitter at creation (11); only the timelocked owner can change it later | Called after the shares are minted; the splitter only writes its own storage and cannot call back into the pool (9.1) |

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
| **BeaconProxy per pool + one UpgradeableBeacon (decided, D4)** | Can fix bugs; one upgrade covers every pool; fits the factory | Same key risk as UUPS; every pool changes at once |

Mitigations for the chosen option:

- The beacon owner is a `StakingTimelock` with a delay of at least the worst-case
  withdrawal time (at least 7 days), so users can leave before an upgrade they object to.
- The timelock's proposer and executor is the 2-of-3 maintainers multisig.
- The guardian holds the timelock's canceller role.
- The guardian cannot block its own replacement. The timelock is a `StakingTimelock`: the proposer calls
  `proposeGuardianReplacement(old, new, pools)`, and after the normal delay the executor calls
  `replaceGuardian` with the same arguments. It is not a timelock operation, so `cancel` does not
  reach it; only the proposer can withdraw it. It moves the canceller role and sets the new guardian
  in the listed pools. It must run within 14 days of becoming ready, and only while `old` still
  holds the canceller role. So an old proposal cannot undo a later one, unless `old` became guardian
  again within that time: withdraw the old proposal first.
- The canceller role cannot be renounced (`CancellerCannotRenounce`). Otherwise the guardian could leave
  the role just before its replacement, which would then revert, and keep its powers in the pools for
  another delay. The role ends only through `replaceGuardian` or a timelock operation that calls
  `revokeRole`. Other roles can still be renounced; the deployer gives up its admin role this way.
- No contract keeps a default guardian: `createPool` takes one per pool. After a replacement, pools
  not in the list need a normal `setRole` operation, and a `createPool` operation scheduled before it
  still names the old guardian: cancel it and schedule it again.
- The price: a compromised proposer can remove the guardian after 7 days and then push an upgrade
  nobody cancels, after 14 days in total. `GuardianReplacementProposed` is the alarm to watch.
- Storage follows ERC-7201 namespaces.
- Upgrades are announced through the existing announcement feed.

### 12.4 Slashing and losses

- Losses lower `clBalance`, so they lower the share price for **all** shares at once, including
  pending tickets (the `min` rule). No one can step out ahead of a reported loss, and tickets wait for
  a slashing penalty that is known but not charged yet (5.8 rule 4).
- No commission until the price is back above the high-water mark.
- Initial slashing penalty: `effective_balance / 4096` (`MIN_SLASHING_PENALTY_QUOTIENT_ELECTRA`,
  verified on the devnet), plus the correlation penalty and lost rewards. Capping validators at
  32 CMU limits the loss per incident.
- A loss above `MAX_LOSS_BPS` in one report is held. It is then applied by a confirming report,
  or by the guardian or owner (5.5).
- First-loss cover by an operator bond is out of scope for v1 (D8).

### 12.5 Threat model

At risk: user CMU (buffer, beacon chain, tickets), the share price, and whether withdrawals
keep working.

While the maintainers run every oracle member (5.4), the oracle quorum, the guardian and the owner in this
table are the same party.

| Actor | Attack | Impact | Mitigation | Residual |
|---|---|---|---|---|
| Anyone | First-depositor or donation inflation (4.1) | Steal part of the next deposit | No instant recognition, rise bound, dead shares, virtual shares, `minDeposit` | None known |
| Anyone | Forced CMU transfer (`SELFDESTRUCT`, coinbase, validator with pool credentials) | Move the price | Recognised only through a bounded report (4.1) | A gift to holders |
| User | Deposit just before a positive report, withdraw after | One frame of rewards without staking | Leaving within 7 days pays at most the deposit (6.1); tickets stop earning at request; rise bound | A deposit that stays 7 days still shares in value recognised late |
| User | Request a withdrawal ahead of a known loss | Leave at the old price | `min(request, finalization)` value; the oracle finalizes nothing before a slashing penalty above 0.1 % of the pool (5.8 rule 4) | Up to 0.1 % of the pool, and the slashed validators' attestation penalties |
| User | Deposit between a slashing and its main penalty | The depositor bears part of an older loss | The guardian pauses deposits (5.8) | Depositors overpay if nobody pauses |
| Operator | Get validators slashed one after another | Withdrawals wait for each main penalty | The owner replaces the operator and exits the validators | About 9.1 days per slashing (18.2 at 12 s slots) |
| Removed operator | Stake its old `Confirmed` keys with own CMU (`depositAndStake`) and get them slashed one after another | Withdrawals wait for each main penalty, as above | Only while the queue is uncovered, and the attacker loses CMU each time. The guardian pauses deposits when an operator with `Confirmed` keys is replaced in a dispute; the owner can keep them paused | About 9.1 days per key (18.2 at 12 s slots) while deposits are open |
| Anyone | Spam forced exits or flood EIP-7002 | Exit too many validators; drain the pool through fees | Count sized to the shortfall; caller pays from `msg.value`; no reimbursement (7.1) | Can raise the global 7002 fee while paying for it |
| Anyone | Reenter through a `claim` payout or a fee refund | Double payout | Checks-effects-interactions plus a transient lock (12.2) | None known |
| Operator | Front-run their own key with foreign credentials | Steal the pre-deposit | 1 CMU pre-deposit, confirmation before staking, vetted key limit (10.1) | 1 CMU per key (D8). Trust in the oracle's confirmation until proofs (D15) |
| Operator | Go offline, refuse to exit | Penalties; withdrawals stall | Forced exits by anyone; the owner can exit validators and replace the operator | Penalties until the exits complete |
| Operator | Pending partial withdrawals so that exits are ignored, keeping forced exits off | Withdrawals stall | No partials while the queue is uncovered (7.1 rule 7); the forced path skips validators in the partial cooldown (rule 8) | If every validator with the fewest drops is cooling down, forced exits wait up to `PARTIAL_EXIT_COOLDOWN_SLOTS` (about 15 h on the devnet), and again after each dropped request; the total is bounded (7.1 rule 5). An operator exit on a cooling validator does not count as in flight (rule 9) |
| Operator | Redirect fee-recipient rewards | Users lose EL rewards | Oracle flags it (D10) | Not enforceable on-chain |
| Operator | Raise commission | Takes more of the rewards | Cap, timelock, owner can cancel (9) | Up to the cap |
| Oracle quorum | Misreport within the bounds, every frame | Mispricing that adds up, downwards by up to 5 % of the pool per frame. While most shares wait in the queue, the free shares bear a loss first, so their price can fall by more without a hold. Commission is taken on a false rise, at most 20 % of the rise that the bound allows. False losses also lower the stake that counts (4.2) for a long time | Monitoring, guardian pauses reports, owner replaces the oracle | Up to the bound per frame until noticed; proofs reduce it (D15) |
| Oracle quorum | Send rapid reports to apply a loss above the bound in pieces, or to clear a hold | Step change in price without a hold | At most one value report per frame; within a frame only continuations, which move no value and revert while a report is held (5.3) | None known |
| Anyone | Withdrawal-request spam: split a deposit into thousands of small requests ahead of honest ones | Honest tickets behind the spam wait longer for finalization; the oracle pays for more continuations | A report finalizes at most 30 requests (5.3), so its gas stays bounded and every report lands; a partial request is worth at least 0.1 CMU (6.1), so 1 000 requests need 100 CMU; the spammer pays a new ticket's storage per request, and its shares stay escrowed until it claims; FIFO keeps the order fair | Delay only: about one continuation (3 committee votes) per 30 spam requests; no CMU is mispriced |
| Oracle quorum | Only ever send partial batches: leave some confirmed, invalid, exited or dropped ids out, frame after frame | Confirmed keys wait to be staked (the buffer earns nothing); exited validators still count as `ExitRequested` or `Staked`, so the forced-exit shortfall (7.1) counts their 32 CMU as still coming and forced exits trigger late or pick an exited key (the caller's fee is wasted); dropped exits are not retried | Balances are pool-wide (5.3 snapshot rules), so value stays exact whatever the lists hold; monitors compare each report's lists with the beacon chain; the guardian pauses reports and the owner replaces the oracle | Liveness only, like withholding reports; no CMU is mispriced |
| Operator | Leave while pre-deposits it front-ran are still in the deposit queue | The leaver skips its part of that loss | The oracle finalizes nothing while such a loss is known (5.8 rule 7) | 1 CMU per key; trust in the oracle |
| User or oracle quorum | Use one large ticket or a short large deposit to lift the price of other shares above the bound | Leavers overpaid | Tickets do not add to the bound; a rise counts as stake only up to what the stake could earn (4.2); the price limit holds between value reports (5.5) | What the stake can earn per report, spread over the free shares: more per share while most shares wait. Each CMU of an exit still counts in one report after it arrived, for the time since the last applied value report, up to `MAX_REPORT_GAP`. Held reports and pauses do not stop that time. **At a high `MAX_REWARD_APR_BPS` this is large:** if 290 of 292 validators leave and 100 CMU stay, one report can lift their price by 3.8 % after a day and 33 % after 7 days at 1500 bps, but by 271 % and 2 345 % at 106 000 bps, the size of bound a small network needs (5.5). Chain 1912 counts at most 1 day. Each report before the CMU arrives allows a rise on the full stake too |
| Operator with a large depositor | Deposit about the pool's size for one report while few shares are free | Commission is minted at a price that the deposit lowered, and rises when the depositor leaves early | Commission only on what the stake can earn (4.2); the rate is at most 20 % | Commission up to a few times the rate, only while almost all shares wait in the queue; negligible once 10 % are free |
| Large depositor | Deposit for one report just after a large tip | The rise bound grows with the deposit, the commission cap does not, so part of the tip pays no commission | None: holders do not lose | The operator loses that commission |
| Anyone | Queue a ticket before a real loss | `deposit` can stay closed after the short tickets are paid, until the ticket that was newest at that time is paid too | Two stored prices stand for the whole queue (4.2); new tickets do not extend it | About one pass of the queue; withdrawals stay open |
| Nobody (a market state) | Almost all shares wait in the queue while their stake earns, then a small loss | The few free shares rise far and fall again, so the high-water mark stays far above the price | None on-chain; no holder loses from it. Open a new pool if the price stays far below the mark | The operator earns no commission until the price passes the mark |
| Oracle quorum | List healthy validators as exited | Forced exits cannot pick them | The owner or operator can still request their exit (7.1 rule 10); the next oracle lists them as dropped, `EXIT_REQUEST_TIMEOUT` later (5.8 rule 6) | Exits by the forced path wait until then |
| Oracle quorum | Finalize before a main slashing penalty, against 5.8 rule 4 | Leavers skip the penalty; the others pay it | Anyone can recalculate the rule from public state; the guardian pauses reports and the owner replaces the oracle | Up to the buffer, until noticed |
| Oracle quorum (or a real hold) | A held report blocks continuations | Status updates (confirmations, exits, dropped exits) wait; staking of confirmed keys and the forced-exit count lag | The guardian confirms or rejects at once; otherwise a value report one frame later replaces or confirms the hold (5.3, 5.5) | **Accepted cost:** updates wait up to one frame, or `LOSS_CONFIRM_SLOTS` for a held loss the guardian leaves alone. No value is lost |
| Oracle quorum | Large fake rise | Same as a misreport within the bounds | Recognised only up to the bound per frame (5.5); the next honest report drops the rest | As above |
| Oracle quorum | Hide a slashing: keep the lost CMU in `clBalance` | Leavers are overpaid, and the lost stake still counts in the bound of 5.5 | None in the pool: the CMU never arrives, so only a proof of the beacon state shows it (D15). Monitors compare each report with the beacon chain; the guardian pauses reports and the owner replaces the oracle | The loss, and the rises on it, until noticed |
| Oracle quorum | Large fake loss | Step change in price | Held (5.5); the guardian rejects it | A fake loss applies if a second fake report lands `LOSS_CONFIRM_SLOTS` later and the guardian has not acted, or if the quorum repeats it for 10 days, or reports losses of any size for 42 counted days, and governance neither replaces it nor pauses reports (5.5). A member change alone restarts nothing (5.4) |
| Oracle quorum | Confirm a front-run key | 31 CMU staked into a foreign validator | Vetted key limit; credential proofs (D15) | Until v1.1 |
| Oracle quorum | Stop reporting | No finalization; withdrawals stall | Owner replaces the oracle (timelock) | Stall for the timelock delay (D3) |
| Guardian | Confirm a fake held report together with a compromised oracle | Step change in price | Needs both to collude; owner replaces both | Collusion (D17) |
| Guardian | Reject every report of a real loss | Withdrawals wait | Deposits stay closed and nothing finalizes at the old price; the loss applies after 10 days of reports, or 42 counted days at the latest (5.5) | Withdrawals wait at most that long |
| Guardian | Pause deposits or reports, and cancel every timelock operation | Liveness only | The pause ends after 14 days, with a 14-day cooldown (12.1); the guardian cannot block its replacement, not even by renouncing its role, and the replacement ends the pause (12.3); withdrawal requests, claims and exits are never paused | Finalization stalls for up to 7 days after governance reacts, 14 at most, and the guardian can repeat it after the cooldown until it is replaced |
| Proposer Safe | Replace the guardian, then schedule a malicious operation | Total loss | Each step waits 7 days, both are public (12.3) | Users have 14 days to leave |
| Owner / timelock | Malicious upgrade or parameter change | Total loss | Delay of at least the worst-case withdrawal time, guardian cancels, public announcement (12.3) | Users who cannot exit within the delay |
| Owner / timelock | Change the splitter's ratio or treasury | Moves commission between operator and treasury; user CMU is not affected | Timelock delay; applies only to commission minted after the change, never to commission already earned (9.1) | None for users. A treasury replaced after a key leak keeps the shares attributed to it, so the treasury should be a multisig |
| Owner / timelock | Replace an operator to redirect commission they already earned | The old operator loses earned commission | Commission is attributed per report to the operator of that report; a replacement only affects later reports (9.1) | An operator replaced for misconduct also keeps what it earned before (no clawback) |
| Owner / timelock | Create a pool with a commission recipient other than the splitter, by mistake or on purpose | Commission bypasses the operator/treasury split; a recipient whose hook reverts (or an EOA) blocks reports that mint commission | `createPool` refuses any recipient but the registry's own splitter (`InvalidCommissionRecipient`, 11), for pools created at deploy time and later | None at creation; a later change goes through the row below |
| Owner / timelock | Point `commissionRecipient` at a contract whose `onCommissionMinted` reverts | Reports that mint commission revert; finalization stalls | Timelock delay; the splitter's hook only writes storage (9.1) | Stall until the owner sets a working recipient (timelock delay) |
| Anyone | Call the splitter's open functions | Move commission to another account | Only the payee starts a redemption; CMU only moves pool → splitter → the payee the shares are attributed to; payees pull (9.1) | None known |
| Anyone | Call `onCommissionMinted` directly | Attribute shares the splitter never received | Only registry pools may call (`UnknownPool`) | None known |
| Beacon chain | Slashing, penalties | Loss | Shared pro rata; no commission below the high-water mark; 32 CMU per validator | Inherent to staking |

## 13. App read model (Delegate screens)

| Screen | Calls | Events |
|---|---|---|
| Pool list | `registry.getPools(offset, limit)`; filter `Delisted` | `PoolCreated`, `PoolStatusChanged` |
| Pool detail | `pool.poolSummary()` (show a banner when `isReportHeld` or `isLossUnresolved`; deposits are closed in both cases); `pool.getValidators(offset, limit)` | `ReportApplied`: share price after each report = `totalAssets / totalShares`; APR from two reports' prices and timestamps. `unrecognisedAssets` (also in `poolSummary()`): show it apart, as value not yet in the share price. `ReportHeld`, `HeldReportConfirmed`, `HeldReportRejected` |
| My position | `pool.positionOf(account)`: shares, value, cost basis, pending shares, claimable. Before `fullValueFrom` a withdrawal of everything pays `withdrawableAssets`: show that amount and the date | |
| Estimated rewards | Earned so far = `assets - costBasis` (negative after losses); projected = `assets × APR` from `ReportApplied` | `ReportApplied` |
| Pending withdrawals | `pool.withdrawalRequestIdsOf(account, offset, limit)`; `getWithdrawalRequest(id)`; `lastFinalizedRequestId()`; `lastFinalizedCumulativeMaxAssets()`; `forcedExitEligibleAt()`. For a "speed up" button: `forcedExitCount()` and `exitRequestFee()` (the cost is `count × fee`, paid by the user) | `WithdrawalRequested`, `WithdrawalFinalized`, `WithdrawalClaimed` |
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
without building this repo.

1. **Source of truth:** `src/interfaces/*.sol` here.
2. **Release:** a tag `vX.Y.Z` on `main` runs CI. CI builds with the pinned compiler and writes:
   - `abi/IStakingPool.json`, `abi/IStakingPoolRegistry.json`, `abi/ICommissionSplitter.json`,
     `abi/IOracleCommittee.json`:
     plain ABI arrays from `out/<Name>.sol/<Name>.json` → `.abi`.
   - `abi/index.ts`: the same ABIs `as const`, for typed ethers v6 and viem calls.
   - `deployments.json`: `chainId → { registry, beacon, commissionSplitter, deployBlock }` (empty
     until a deployment).
   - `SHA256SUMS`.
3. **Publish:**
   - A **public npm package, `@cointmu/contracts-abi`** (D11), with only those files: no
     Solidity source, no tests, no scripts.
   - **Prerequisite:** the scope `@cointmu` needs an npm organization named `cointmu`. The
     maintainers must create it on npmjs.com before the first release, and give release CI a
     publish token scoped to that package.
   - The same files are attached to this repo's GitHub Release, for the record.
   - **Secrets:** the npm publish token is the only CI secret. Only the release workflow gets
     it, through a protected `release` environment limited to `main` and tags `v*`. Pull
     request workflows (forks included) get no secrets and a read-only token; no workflow uses
     `pull_request_target`.
4. **Consume:** each public repo pins an exact version (`"x.y.z"`, no range) and imports the
   JSON. Upgrades arrive as normal dependency-update PRs.
5. **Versioning:** removing or changing a function, event, error or struct field is **major**.
   Adding is **minor**. Docs only is **patch**.

Publishing the ABI reveals nothing secret: function selectors and event topics are visible on-chain
from the first transaction anyway. The source itself is public in this repo under the MIT
license; explorer verification follows at deployment, once the explorer supports it (D12).

Rejected alternatives:

- A git submodule or a private git dependency: public CI cannot fetch it.
- Copying the JSON by hand: it drifts.
- A public mirror repo with release assets: it works, but it is one more repo and one more token.
  This is the fallback if npm is unwanted.

## 15. Decisions

Decided by the maintainers on **2026-12-06**.

| # | Decision | Decided | Why it matters |
|---|---|---|---|
| D1 | Minimum deposit | 1 CMU (parameter `MIN_DEPOSIT`) | Dust and rounding; a lower value costs nothing on-chain |
| D2 | Commission cap, timelock and default | Cap 2000 bps (immutable per pool); increase timelock 14 days (devnet 1 h; 7 days until 2026-12-27); default commission 1000 bps (10 %) | Cap bounds operator greed; timelock lets users exit first |
| D3 | Oracle model | v1: 3-of-5 committee independent of the operators, plus bounds; devnet: one EOA. **Interim (2026-12-25):** the maintainers run every member, 2-of-3 until five servers exist, then 3-of-5; independent members come later (5.4). v1.1 adds EIP-4788 credential proofs | Main trust assumption of the pool (section 5.4). Residual risk: a silent oracle stalls finalization |
| D4 | Upgradeability and governance | BeaconProxy + UpgradeableBeacon; owner = StakingTimelock (a TimelockController) with a delay of exactly 7 days at deployment on chain 1912 (at least 7 days until 2026-12-28), since a longer one would outlast the 10-day loss series (5.5); proposer and executor = 2-of-3 maintainers multisig; guardian = canceller, replaceable without its consent (12.3) | Credentials bind the address forever (section 12.3) |
| D5 | Credentials | 0x02, staking 32 CMU per validator | Partial withdrawals and compounding vs automatic skims (section 8) |
| D6 | Transferable shares | No, in v1 | Transferable = ERC-20 liquid staking token: DeFi use, but cost basis and history get harder and secondary markets amplify oracle errors. Adding it later changes the ABI (`IERC20`) and must carry cost basis and the 7-day window along (6.1) |
| D7 | Who creates pools | Registry owner only, in v1 | Permissionless pools need operator bonds and spam handling |
| D8 | Pre-deposit loss (1 CMU per key) | Accepted, bounded by the vetted key limit; since 2026-12-28 `Exited` keys do not count in the limit and their slot is free after 60 days, while keys that lost their pre-deposit still count (10.1); no bond and no on-chain BLS check in v1 | Bond or EIP-2537 check remove the loss, at the cost of complexity or gas |
| D9 | Commission recipient | A splitter contract, like ETH pooled staking (for example Lido): 50 % operator, 50 % team treasury. The ratio is an owner parameter, so it changes only through the timelock (section 9.1, `ICommissionSplitter`) | Operators and the treasury both earn from the pool; one contract for all pools |
| D10 | Execution-layer fee recipient | Operators set the pool address as fee recipient; the oracle flags blocks that pay elsewhere | Fees go to the pool only if the operator configures it; not enforceable on-chain |
| D11 | ABI package name | `@cointmu/contracts-abi` on npm. The maintainers must create the npm organization `cointmu` first | Section 14 |
| D12 | License and source verification | **Decided 2026-12-06: MIT**, applied now (`LICENSE`, SPDX `MIT`; the repo is public). Explorer verification at deployment, once the explorer supports it | Public source helps users trust the pool |
| D13 | Report frame, bounds and exit timings | Keep the values below for now. **To revisit after the rehearsal** (section 18). Frame 225 epochs; `MAX_REWARD_APR_BPS` 1500 (devnet 106 000, 1.5 times measured rewards; chain 1912 must set its own from the expected stake, 5.5); `MAX_REPORT_GAP` 7 days on the devnet, 1 day on chain 1912, where the deployment accepts no other value (since 2026-12-29; 7 days before). Accepted effects of a longer gap there: who requests a withdrawal before the held-back rewards are in the price loses their part of them, and after a loss that tickets share, deposits can stay closed longer (5.5); `MAX_LOSS_BPS` 500; `LOSS_CONFIRM_SLOTS` 2 frames; `BUFFER_TARGET_BPS` 500; `forcedExitDelay` 3 days (devnet 1 h); `MIN_EXIT_AGE` activation + 256 epochs; `EXIT_REQUEST_TIMEOUT` 1 frame after the expected exit epoch; `seedAssets` 1 CMU; `virtualShares` 10**3 | Tighter bounds are safer against the oracle but hold more real events |
| D14 | High-water mark for commission | Yes. Since 2026-12-28 on the price of the free shares; commission at most on what the stake can earn, and once on value that early leavers give back (4.2) | Operator does not earn commission on recovering its own losses |
| D15 | Proofs against beacon roots (EIP-4788) | v1: oracle plus bounds. v1.1: credential and slashed/exit proofs. Optimistic balance challenges are decided after v1 | Section 5.7: less trust, against gas, fork maintenance and prover infrastructure |
| D16 | Fee reimbursement for forced exits | None: the caller pays from `msg.value` | A reimbursement would open a drain path on the pool |
| D17 | Who confirms a held report | The guardian (2-of-3 maintainers multisig), together with the oracle quorum that submitted it. The timelocked owner can also confirm after its delay. A held loss also applies after a confirming report | A real loss does not freeze finalization for the timelock delay; a fake one needs the oracle quorum and the guardian to collude (for now both are the maintainers, 5.4) |
| D18 | Review before the first launch | **Decided 2026-12-27:** no external audit for a limited first launch, because there is no budget for one. An AI and tool review replaces it: static analysis, long fuzzing and independent review passes, with exit criteria for findings, fuzzing time, a devnet trial and low starting limits. The contracts stay marked as unaudited | This finds less than an external audit, so the starting limits must keep a total loss affordable |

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
warnings. On 2026-12-06 the same held for all three interfaces, `ICommissionSplitter` included.
The ABIs have no overloaded names, so ethers v6 can call every function by name.

CI (`.github/workflows/ci.yml`) runs on every pull request and push to `main`, with Foundry
`v1.10.1` and actions pinned by commit SHA:

1. `forge fmt --check`;
2. `forge build --sizes` (solc and EVM version from `foundry.toml`);
3. a check that every artifact's metadata says solc `0.8.39` and EVM `osaka`.

The same `forge fmt --check` and `forge build` also passed locally with the Foundry v1.10.1
release binary (its sha256 matches the release digest).

## 17. Devnet facts (read-only checks, 2026-12-05)

Read from the devnet host: its execution-layer JSON-RPC (`eth_getCode`, `eth_call`) and its
beacon API (`/eth/v1/config/spec`). Nothing was written.

| Item | Value |
|---|---|
| Deposit contract | `0x00000000219ab540356cBB839Cbe05303d7705Fa`, code present (6358 bytes). Other chains can have it elsewhere: chain 1912 does |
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

1. The maintainers create the npm organization `cointmu` for `@cointmu/contracts-abi` (D11).
2. Implementation plan: pool, registry, commission splitter and oracle committee, with Foundry
   tests for:
   - deposit and withdraw math and rounding;
   - inflation and donation scenarios;
   - report bounds, unrecognised value and held reports;
   - FIFO finalization;
   - forced exits and fee refunds;
   - commission attribution per report, rounding, redeem and release; a change of operator,
     ratio or treasury leaves commission already attributed unchanged;
   - reentrancy;
   - upgrade storage layout.
3. Release CI for the ABI package (section 14).
4. **Rehearsal:** deploy to the devnet with a single-EOA oracle and the 1 h devnet timelocks; run
   the full deposit → stake → report → exit → claim cycle, and a commission split.
5. Oracle software that follows 5.8, tested against a slashing on the devnet, before any pool takes user
   deposits.
6. Revisit the D13 bound and timing values with what the rehearsal shows.
7. At deployment: verify the source on the explorer once the explorer supports it (D12). The
   MIT `LICENSE` and SPDX headers are already in place.
