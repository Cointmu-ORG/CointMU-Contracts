# Staking pool implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development
> (recommended) or superpowers:executing-plans to implement this plan task by task. Steps use
> checkbox (`- [ ]`) syntax for tracking.

| | |
|---|---|
| Status | **ACC by the maintainers on 2026-12-09:** A1–A3 and A5–A12 as proposed, A4 changed (see A4). Native execution. |
| Date | 2026-12-09 |
| Spec | [`docs/staking-pool-spec.md`](../staking-pool-spec.md), decisions D1 to D17 (final) |
| ABI | [`src/interfaces/`](../../src/interfaces/) |
| Audit | **None. The contracts built from this plan are unaudited.** |

**Goal:** implement `StakingPool`, `StakingPoolRegistry`, `CommissionSplitter` and `OracleCommittee`
exactly as the spec and the three interfaces describe, with Foundry unit, fuzz, invariant and
scenario tests, static analysis in CI, and a devnet-only deploy script that is not run.

**Architecture:** every pool is an OpenZeppelin `BeaconProxy` behind one `UpgradeableBeacon`
owned by a `TimelockController` (D4). The pool implementation is split into abstract modules by
responsibility (shares, withdrawals, reports, validators, exits, governance, views) over one
ERC-7201 storage struct; `StakingPool` only composes them. The registry deploys and seeds pools,
the splitter attributes commission per report (D9), and the oracle committee forwards a report
to a pool once a quorum of members posted the same report (D3).

**Tech stack:** Solidity `0.8.39`, `evm_version = "osaka"`, Foundry `v1.10.1` (already pinned in
CI), OpenZeppelin Contracts `v5.6.1`, forge-std `v1.17.0`, slither `0.11.6`.

## Global constraints

- solc `0.8.39`, `evm_version = "osaka"`; every artifact is checked in CI (existing step).
- First line of every `.sol` file: `// SPDX-License-Identifier: MIT` (existing CI check).
- `forge fmt --check` with line length 120 (existing CI step).
- The ABI in `src/interfaces/` is the contract: implementations `is` their interface, and any
  ABI change is listed in the PR as breaking or non-breaking (PR template).
- No secrets, private keys, mnemonics, internal IPs or host names in the repo. People are "the
  maintainers".
- Deploy target is the devnet, chain `19129`, only. The deploy script refuses any other chain and
  is **not run** until the maintainers ACC it after phase N of the devnet work.
- Every PR body says: **unaudited, not for production**.
- PRs go from feature branches into `main`; nothing is pushed to `main`; CI must be green.

## Dependencies

Pinned as git submodules under `lib/`, by tag and commit. Each one is listed with the reason.

| Library | Version (commit) | Used for | Why this and not own code |
|---|---|---|---|
| OpenZeppelin Contracts | `v5.6.1` (`5fd1781b1454fd1ef8e722282f86f9293cacf256`) | `TimelockController` (owner, D4), `UpgradeableBeacon` + `BeaconProxy` (D4), `Initializable` (pool initializer), `ReentrancyGuardTransient` (EIP-1153 lock, spec 12.2), `Math.mulDiv` (explicit rounding, 4.2), `SafeCast` (gwei and timestamp casts) | Audited (OpenZeppelin audit of v5.5 and v5.6 changes, February 2026, `audits/2026-02-v5.6.pdf`). `v5.6.1` only changes `draft-InteroperableAddress.sol` over `v5.6.0`, which we do not use. `v5.7.0` has no audit report in the repo yet and `v5.8.0` is a release candidate, so neither is used |
| forge-std | `v1.17.0` (`f3dae6e6ee381f25eb6a246f7da9b85c91a68219`) | Tests and the deploy script only | The Foundry standard library; never deployed |
| slither-analyzer | `0.11.6` (PyPI, installed with `--require-hashes`) | CI static analysis | Not a contract dependency |

Not used, and why:

- OZ `Address`: the spec needs its own errors (`TransferFailed`, `ExitRequestFailed`), so the two
  low-level calls are written inline with those errors.
- OZ `Ownable` / `AccessControl` in our contracts: the interfaces define `Unauthorized(address)`
  and a fixed `owner()` with no transfer function. A one-line owner check matches the ABI; the
  timelock itself uses OZ `AccessControl` internally.
- A multisig implementation: the guardian and the timelock proposer are 2-of-3 multisigs (D4,
  D17), but this repo writes no multisig code. The maintainers use an audited Safe; our
  contracts and scripts take its address (see A3).

## File structure

```
src/
  pool/
    PoolConstants.sol        system addresses, role and parameter ids, fixed numbers
    StakingPoolStorage.sol   ERC-7201 struct "cointmu.storage.StakingPool" + accessor
    PoolShares.sol           share math, totalAssets, deposit, receive() revert
    PoolWithdrawals.sol      requestWithdraw, claim, FIFO finalization
    ReportMath.sol           library: rise/loss bounds, commission shares (pure)
    PoolReports.sol          submitReport, held reports, high-water mark, commission mint
    DepositData.sol          library: SSZ deposit_data_root, credentials
    PoolValidators.sol       addValidators, removeValidators, predeposit, stake, report statuses
    PoolExits.sol            EIP-7002 exits, partial withdrawals, forced exits, fee refund
    PoolGovernance.sol       roles, pauses, parameters, commission propose/apply/cancel
    PoolViews.sol            poolSummary, positionOf, validator and request views
    StakingPool.sol          composes the modules, initialize, IStakingPool
  registry/StakingPoolRegistry.sol
  splitter/CommissionSplitter.sol
  oracle/OracleCommittee.sol
  interfaces/IOracleCommittee.sol   new ABI (A2)
script/
  DeployStaking.sol          library-style deploy logic shared by tests and the script
  DeployDevnet.s.sol         chain 19129 only, not run in this work
test/
  mocks/                     WithdrawalRequestsMock, RegistryMock, SplitterMock, Reverting*, Reentrant*
  fixtures/                  real deposit contract runtime code + README with source commit and sha256
  utils/PoolFixture.sol      deploys implementation, beacon, proxy with mocks; helpers (report builders)
  pool/*.t.sol               unit tests per module
  fuzz/*.t.sol               fuzz tests
  invariant/*.t.sol          handlers and invariants
  scenario/*.t.sol           full-system scenarios
docs/static-analysis.md      every slither finding: fixed, or explained
```

Contract size: the pool runs as one implementation and must stay under the EIP-170 limit
(24 576 bytes; Osaka does not raise it). The optimizer is turned on (`optimizer = true`,
`optimizer_runs = 200`). `forge build --sizes` in CI fails the build above the limit. If the
implementation is too big, `ReportMath`, `DepositData` and the forced-exit selection become
external (linked) libraries; the deploy logic then deploys and links them. Decided by measuring
at the end of Task 5, not before.

## A. Questions for the maintainers (ACC needed)

The spec decides the behaviour. These are the gaps it leaves, with the proposed answer. The
implementation starts only after the maintainers ACC this list (or change items).

| # | Gap | Proposal |
|---|---|---|
| A1 | OpenZeppelin version | `v5.6.1`, the newest release covered by a published OZ audit (see Dependencies) |
| A2 | The oracle committee has no interface; `setParameter` has no error for an unknown name or a bad value | Add `src/interfaces/IOracleCommittee.sol` (Task 8) and two errors to `IStakingPool`: `UnknownParameter(bytes32 parameter)` and `InvalidParameter(bytes32 parameter, uint256 value)`. Both are **non-breaking ABI additions** (minor version) |
| A3 | Who provides the 2-of-3 multisigs | An audited Safe created by the maintainers; contracts and scripts take its address. For the devnet: a Safe if the maintainers deploy one there, otherwise plain addresses supplied at deploy time, marked devnet-only |
| A4 | Timelock delay on the devnet | **Changed by the maintainers:** the `TimelockController` delay is a deploy parameter. Devnet (19129): 1 hour (spec 18.4), so the rehearsal does not take a week per parameter change. Mainnet (1912): at least 7 days; the deploy logic refuses a shorter delay on chain 1912, with a test. The commission increase timelock and `forcedExitDelay` follow D2/D13 |
| A5 | The pool cannot see activation or exit epochs | Measure on-chain from the pool's own timestamps: `MIN_EXIT_AGE` from `stake()`, default (256 + 16) epochs in seconds; `EXIT_REQUEST_TIMEOUT` from the last exit request, default (5 + 225) epochs in seconds (expected exit epoch + 1 frame, D13). `LOSS_CONFIRM_SLOTS` = 2 frames = 14 400 slots |
| A6 | Spec 10.2 says "buffer after staking >= reserved + pending + target", but `bufferedAssets` already excludes `reservedAssets` | Rule for `stake` and `predeposit`: `bufferedAssets - amount >= pendingWithdrawalAssets + target`, so reserved CMU is not counted twice. `predeposit` follows the same rule (spec 6.2: only the excess may leave the buffer) |
| A7 | Loss window after a MAX_RISE hold | `firstHeldRefSlot` carries over only when the replaced held report was also a MAX_LOSS hold; a loss always gets its own full window |
| A8 | Owners have no transfer function in the ABI | Pool owner is set once at `initialize` (the registry owner, the timelock); registry, splitter and committee owners are constructor immutables. Moving governance to a new timelock needs a beacon upgrade (pools) or a new deployment (others) |
| A9 | Values the ABI exposes but the spec does not fix | `maxNameLength` 64 bytes, `maxPageSize` 100, committee maximum 16 members, `commissionTimelock` fixed per pool at creation (not a `setParameter` name) |
| A10 | `vettedKeyLimit` default | A deploy-time default: 16 on the devnet; production value is the maintainers' call before mainnet. Raised later per pool through the timelock |
| A11 | Forced-exit selection cost | A linear scan from id 0 over `Staked` validators. Gas grows with the key count, which the vetted key limit bounds; a gas test at 1 000 keys pins it. A cursor is added only if that test shows a problem |
| A12 | Plan in a public repo | This file lives in `docs/plans/`, so the PR shows it. It names no people, hosts or keys |

## Review focus

Failure modes the spec implies that are easy to miss. Each one has a named test in its task.

1. A report with `refSlot` at or below a **held** report's `refSlot` must revert `StaleReport`,
   not replace it (Task 4, `test_submitReport_revertsAtOrBelowHeldRefSlot`).
2. The same validator id twice in one report, or in two lists of one report, must reject the
   report and change nothing (Task 5, `test_report_duplicateIdRejectsWholeReport`).
3. A claim or a fee refund to a contract that rejects CMU must revert the whole call with
   `TransferFailed` and leave the ticket `Finalized` and the pool state unchanged (Task 3
   `test_claim_rejectingReceiverRevertsAndKeepsTicket`, Task 6
   `test_exit_rejectedRefundRevertsEverything`).
4. Every user leaving (only dead shares remain) must keep the price sane, so the next depositor
   gets fair shares (Task 2/3, `test_lastUserLeaves_nextDepositFair`).
5. A commission recipient whose hook reverts blocks only reports that mint commission; reports
   at or below the high-water mark still apply (Task 4,
   `test_revertingRecipient_onlyBlocksMintingReports`).

---

## PR 1: tooling and the core pool (`feat/staking-pool-core`)

### Task 1: dependencies, Foundry profile, CI test, coverage and slither

**Files:**
- Create: `.gitmodules`, `lib/openzeppelin-contracts`, `lib/forge-std`, `remappings.txt`,
  `slither.config.json`, `.github/slither-requirements.txt` (pinned with hashes),
  `docs/static-analysis.md`
- Modify: `foundry.toml`, `.github/workflows/ci.yml`, `README.md` (layout + test commands)

- [ ] **Step 1:** `forge install OpenZeppelin/openzeppelin-contracts@v5.6.1 foundry-rs/forge-std@v1.17.0`;
  check each submodule HEAD equals the commit in the Dependencies table.
- [ ] **Step 2:** `remappings.txt`: `@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/`,
  `forge-std/=lib/forge-std/src/`.
- [ ] **Step 3:** `foundry.toml`: `optimizer = true`, `optimizer_runs = 200`; `[fuzz] runs = 1000`;
  `[invariant] runs = 256, depth = 100, fail_on_revert = false`; `[profile.ci.fuzz] seed` fixed so CI
  is deterministic; `[fmt] line_length = 120` kept.
- [ ] **Step 4:** CI `build` job: checkout with `submodules: recursive`; add `forge test -vvv`
  (profile `ci`); extend the artifact check loop from `src/interfaces/*.sol` to every
  `src/**/*.sol` file.
- [ ] **Step 5:** CI `coverage` job: `forge coverage --report lcov --no-match-coverage '(test|script)/'`,
  then fail below the target: **lines ≥ 95 %, branches ≥ 90 %, functions 100 %** for `src/`.
- [ ] **Step 6:** CI `slither` job (read-only token, Python 3.12, `pip install --require-hashes -r
  .github/slither-requirements.txt`): `slither . --config-file slither.config.json --fail-low`.
  Config filters `lib/`, `test/`, `script/`. A finding is fixed, or suppressed inline with
  `// slither-disable-next-line <detector>` **plus** a reason in the same comment and a row in
  `docs/static-analysis.md` (detector, location, why it is a false positive or accepted). No
  detector is turned off globally without a row there.
- [ ] **Step 7:** Run locally with the sha256-checked Foundry `v1.10.1` release binary:
  `forge fmt --check && forge build --sizes && forge test` → all pass (no tests yet besides the
  build). Commit: `build: pin openzeppelin v5.6.1 and forge-std v1.17.0, add test, coverage and slither ci`.

### Task 2: storage, constants, share math and deposit

**Files:**
- Create: `src/pool/PoolConstants.sol`, `src/pool/StakingPoolStorage.sol`, `src/pool/PoolShares.sol`,
  `test/utils/PoolFixture.sol`, `test/utils/PoolHarness.sol` (test-only contract over the modules
  built so far, with `exposed_*` setters and calls for state the later tasks own; it grows with
  each task and is replaced by the real `StakingPool` in Task 7's fixture),
  `test/mocks/RegistryMock.sol`, `test/pool/PoolShares.t.sol`, `test/pool/StorageLayout.t.sol`

**Interfaces:**
- Produces: `PoolConstants` — `DEPOSIT_CONTRACT = 0x00000000219ab540356cBB839Cbe05303d7705Fa`,
  `WITHDRAWAL_REQUESTS = 0x00000961Ef480Eb55e80D19ad83579A64c007002`, `DEAD_SHARES_HOLDER =
  0x000000000000000000000000000000000000dEaD`, `VIRTUAL_SHARES = 1e3`, `BPS = 10_000`,
  `GWEI = 1e9`, `PREDEPOSIT_GWEI = 1e9`, `STAKE_PER_VALIDATOR_GWEI = 32e9`,
  `MAX_COMMISSION_BPS = 2000`, `YEAR_SECONDS = 365 days`, role ids `keccak256("OPERATOR" | "ORACLE" | "GUARDIAN")`,
  parameter ids `keccak256("MIN_DEPOSIT")` … `keccak256("EXIT_REQUEST_TIMEOUT")` (the ten names
  in `ParameterChanged`), reasons `keccak256("MAX_RISE" | "MAX_LOSS")`, check ids
  `keccak256("REF_SLOT_IN_FUTURE" | "PROCESSED_DEPOSITS" | "EL_RECEIVED" | "VALIDATOR_STATUS")`.
- Produces: `StakingPoolStorage.Layout` (all pool state, spec 5.2 terms named as in the spec:
  `accountedBalance`, `reservedAssets`, `clBalanceGwei`, `totalDepositedGwei`,
  `clProcessedDepositsGwei`, …) and `_layout() internal pure returns (Layout storage)` at slot
  `keccak256(abi.encode(uint256(keccak256("cointmu.storage.StakingPool")) - 1)) & ~bytes32(uint256(0xff))`.
- Produces (internal, `PoolShares`): `_totalAssets()`, `_bufferedAssets()`, `_toShares(assets)`,
  `_toAssets(shares)` (both `Math.mulDiv`, round down, formulas of spec 4.2), `_mint(to, shares)`,
  `_seed(uint256 assets)` (mints `_toShares(assets)` to `DEAD_SHARES_HOLDER`, records `deadShares`,
  sets the initial `highWaterMark = (A + 1) * 1e18 / (S + V)`).
- Produces (external): `deposit()`, `receive()` (reverts, points to `deposit`), `totalAssets`,
  `totalShares`, `sharesOf`, `convertToAssets`, `convertToShares`, `minDeposit`, `deadShares`,
  `virtualShares`.

- [ ] **Step 1: failing tests** in `PoolShares.t.sol`:
  - `test_deposit_mintsSharesRoundedDown`: after the 1 CMU seed, deposit 1 CMU → shares ==
    `1e18 * (S + 1e3) / (A + 1)`; `Deposited(user, 1e18, shares)`; `costBasis == 1e18`;
    `bufferedAssets` up by 1e18.
  - `test_deposit_revertsBelowMinDeposit` (`DepositTooSmall(1e18 - 1, 1e18)`),
    `test_deposit_revertsWhenPaused` (`DepositsPaused`, flag set through the harness until Task 7
    adds `pauseDeposits`), `test_deposit_revertsOnZeroShares` (min deposit lowered to 1 wei
    through the harness, price pushed above 1 wei per share). The `ReportIsHeld` case is tested
    in Task 4, where holds exist.
  - `test_receive_reverts`; `test_donation_doesNotMovePrice` (`vm.deal` +10 CMU → `totalAssets`
    and `convertToAssets(1e18)` unchanged).
  - `test_storageSlot_matchesErc7201Formula` in `StorageLayout.t.sol`.
- [ ] **Step 2:** `forge test --match-contract 'PoolShares|StorageLayout'` → FAIL (contracts missing).
- [ ] **Step 3:** implement the three files. `deposit` is `nonReentrant`, checks pause, held
  report, `minDeposit`, `ZeroShares`; updates `accountedBalance`, `costBasis`.
- [ ] **Step 4:** tests pass. Commit `feat(pool): add storage, share math and deposit`.

### Task 3: withdrawal queue and claims

**Files:**
- Create: `src/pool/PoolWithdrawals.sol`, `test/pool/PoolWithdrawals.t.sol`,
  `test/mocks/RejectingReceiver.sol`, `test/mocks/ReentrantClaimer.sol`

**Interfaces:**
- Consumes: Task 2 internals.
- Produces (external): `requestWithdraw(shares) → requestId` (ids start at 1; `0` in a report
  means "finalize none"), `claim(requestId) → assets`, `getWithdrawalRequest`,
  `withdrawalRequestIdsOf(account, offset, limit)` (newest first, `PageLimitTooLarge` above 100),
  `lastFinalizedRequestId`, `lastFinalizedCumulativeMaxAssets`, `nextRequestId`.
- Produces (internal): `_finalizeUpTo(uint256 upToId)` — FIFO from `lastFinalizedRequestId + 1`;
  per ticket `assets = min(maxAssets, _toAssets(shares))`; stops at the first ticket that
  `bufferedAssets` cannot cover; burns shares, `reservedAssets += assets`,
  `pendingWithdrawalAssets -= maxAssets`. Called only from report application (Task 4).

- [ ] **Step 1: failing tests:**
  - `test_requestWithdraw_escrowsSharesAndFixesMaxAssets`: free shares down, escrow up,
    `maxAssets == shares * (A + 1) / (S + V)`, `cumulativeMaxAssets` accumulates, cost basis
    lowered by `costBasis * shares / freeShares` (rounded down), event fields.
  - `test_requestWithdraw_reverts`: `ZeroAmount` (0 shares, and shares worth 0 wei),
    `InsufficientShares(available, requested)`.
  - `test_requestWithdraw_and_claim_workWhilePaused` (both pause flags set through the harness;
    the held-report variant is in Task 4). Tickets are finalized with
    `PoolHarness.exposed_finalizeUpTo` until reports exist.
  - `test_claim_paysOwnerOnly` (`NotRequestOwner`), `test_claim_revertsWhenPending`
    (`InvalidRequestStatus(id, Pending)`), `test_claim_revertsUnknown` (`UnknownRequest`),
    `test_claim_twiceReverts` (`InvalidRequestStatus(id, Claimed)`).
  - `test_claim_rejectingReceiverRevertsAndKeepsTicket` (Review focus 3).
  - `test_claim_reentrancyBlocked`: `ReentrantClaimer` re-enters `claim` and `deposit` from
    `receive` → `ReentrancyGuardReentrantCall`.
  - `test_lastUserLeaves_nextDepositFair` (Review focus 4): all users withdraw and claim; a
    new 1 CMU deposit is worth ≥ `1e18 - 1` wei right after.
- [ ] **Step 2:** run → FAIL. **Step 3:** implement (`claim`: effects before the call, own
  low-level call, `TransferFailed`). **Step 4:** pass. Commit
  `feat(pool): add withdrawal queue and claims`.

### Task 4: oracle reports, bounds, held reports, commission

**Files:**
- Create: `src/pool/ReportMath.sol`, `src/pool/PoolReports.sol`, `test/mocks/SplitterMock.sol`,
  `test/mocks/RevertingSplitter.sol`, `test/pool/PoolReports.t.sol`, `test/fuzz/ReportMath.t.sol`

**Interfaces:**
- Consumes: Task 3 `_finalizeUpTo`; validator status hook `_applyValidatorUpdates(report)`
  (declared `internal virtual` here, implemented in Task 5).
- Produces (`ReportMath`, pure): `maxRise(pre, aprBps, elapsed, maxGap) = pre * aprBps * min(elapsed,
  maxGap) / (BPS * YEAR_SECONDS)`; `maxLoss(pre, lossBps) = pre * lossBps / BPS`;
  `commissionAssets(post, rewards, hwm, sharesPlusVirtual, bps)` = `bps` × the part of `rewards`
  that lifts `post` above `hwm * (S + V) / 1e18`, rounded down; `commissionShares(commission, A, SV)
  = commission * SV / (A + 1 - commission)`, rounded down (spec 4.2).
- Produces (external): `submitReport`, `confirmHeldReport`, `rejectHeldReport`, `heldReport`,
  `highWaterMark`.
- Algorithm of `submitReport` (the part the signature does not fix):
  1. Structural checks, revert on failure (`ReportsPaused`, `Unauthorized`, `StaleReport` against
     `max(lastRefSlot, heldRefSlot)`, `ReportOutOfBounds` for future slot via immutable
     `GENESIS_TIME`/`SECONDS_PER_SLOT`, processed deposits, `elReceivedWei`).
  2. `pre = totalAssets()`; `post` with the new CL figures and `elReceivedWei`; `rewards = post - pre`
     (signed).
  3. Rise above `maxRise`: if `elReceivedWei` covers the excess, defer it (clamp, report
     `deferredElWei`); otherwise hold (`MAX_RISE`) and return.
  4. Loss above `maxLoss`: if the current hold is `MAX_LOSS` and `refSlot >= firstHeldRefSlot +
     lossConfirmSlots`, apply and emit `HeldReportConfirmed(refSlot, msg.sender)`; otherwise hold
     (`MAX_LOSS`, window per A7) and return.
  5. Apply: accounting, `lastRefSlot`, `lastReportTimestamp`, clear the hold; commission (mint,
     then `onCommissionMinted(operator, shares)`), raise `highWaterMark` to the new price if
     higher; `_applyValidatorUpdates`; `_finalizeUpTo`; emit `ReportApplied`.
  `confirmHeldReport` (guardian or owner) re-runs step 1, checks the hash
  (`HeldReportMismatch`), skips 3 and 4, then runs 5.

- [ ] **Step 1: failing tests** (values from spec 5.5 and 5.6):
  - `test_report_workedExample_5_6`: pool 100 CMU buffered + 320 CMU CL, 400 shares, 10 %
    commission → after the report `totalAssets == 420.8e18`, commission shares ≈ `0.07606e18`
    (exact value from `ReportMath`), price ≈ 1.05180.
  - `test_report_riseClampedByDeferringEl`: `deferredElWei == excess`, `rewards == maxRise`, the
    deferred wei is recognised by the next report.
  - `test_report_riseFromClHeld`: `ReportHeld(refSlot, hash, keccak256("MAX_RISE"), value, limit)`,
    state unchanged except the hold; deposits revert `ReportIsHeld(refSlot)`; finalization
    stops; `requestWithdraw` and `claim` still work.
  - `test_report_lossHeldThenConfirmedAfterWindow`: second loss report at
    `firstHeldRefSlot + 14400` applies; one slot earlier it replaces the hold instead.
  - `test_report_newerPassingReportClearsHold`; `test_confirmHeldReport_guardianAndOwner`;
    `test_confirmHeldReport_hashMismatch`; `test_rejectHeldReport_clears`;
    `test_held_byOthers_unauthorized`.
  - `test_submitReport_revertsAtOrBelowHeldRefSlot` (Review focus 1).
  - `test_commission_onlyAboveHighWaterMark`: loss of 5 CMU, then +5 CMU → 0 commission
    shares; +1 more → commission on that 1 CMU only (D14).
  - `test_commission_callsSplitterWithCurrentOperator` (mock records `(operator, shares)`).
  - `test_revertingRecipient_onlyBlocksMintingReports` (Review focus 5).
  - `test_finalization_fifoStopsAtFirstUncovered`, `test_finalization_minOfRequestAndNow`
    (a loss between request and finalization lowers `assets`; a gain does not raise it).
  - Fuzz in `ReportMath.t.sol`: `testFuzz_maxRise_capsAtMaxGap`, `testFuzz_commissionShares_priceNeverBelowHwm`
    (after minting, `(A + 1) * 1e18 / (S + V + m) >= hwmBefore`), `testFuzz_commission_zeroAtOrBelowHwm`.
- [ ] **Step 2:** run → FAIL. **Step 3:** implement. **Step 4:** pass. Commit
  `feat(pool): add oracle reports, sanity bounds and high-water mark commission`.

### Task 5: validators and beacon deposits

**Files:**
- Create: `src/pool/DepositData.sol`, `src/pool/PoolValidators.sol`, `test/fixtures/README.md`,
  `test/fixtures/deposit_contract.runtime.hex`, `test/pool/PoolValidators.t.sol`,
  `test/fuzz/DepositData.t.sol`

**Interfaces:**
- Produces (`DepositData`, pure): `credentials(address pool) → bytes32` (`0x02 ++ 11 zero bytes
  ++ pool`); `dataRoot(pubkey, credentials, signature, amountGwei) → bytes32` (SSZ
  `DepositData` hash tree root with `sha256`, amount as little-endian `uint64`).
- Produces (external): `addValidators`, `removeValidators`, `predeposit`, `stake`,
  `withdrawalCredentials`, `stakePerValidatorGwei`, `validatorCount`, `getValidator`,
  `getValidators(offset, limit)`.
- Produces (internal): `_applyValidatorUpdates(OracleReport calldata)` (overrides Task 4's hook)
  with the status rules of spec 5.5, `VALIDATOR_STATUS` check id on failure; counters
  `stakedValidators`, `pendingValidators`, `exitingValidators`.
- Fixture: runtime code of the official deposit contract, taken from the `ethereum/consensus-specs`
  repo at a pinned commit; the README records the commit, path and sha256. Tests `vm.etch` it at
  `DEPOSIT_CONTRACT`, so every deposit is checked by the real contract's own root check.

- [ ] **Step 1: failing tests:**
  - `test_addValidators_checksLengthsDuplicatesAndLimit`: `InvalidKeyData(i)` for 47-byte key or
    95-byte signature, `DuplicatePubkey`, `VettedKeyLimitExceeded(limit)`, operator only,
    blocked by `pauseDeposits`.
  - `test_predeposit_sendsOneCmuWithPoolCredentials`: real deposit contract accepts it;
    `DepositEvent` carries `withdrawalCredentials()`; `ValidatorDeposited(id, pubkey, 1e9, true)`;
    `totalAssets` unchanged (buffer → in flight).
  - `test_stake_topsUpToThirtyTwo` (`31e9`, `isPredeposit == false`),
    `test_stake_respectsBufferRule` (A6: `InsufficientBuffer(available, needed)`),
    `test_stake_onlyConfirmed`, `test_stake_blockedWhenHeldOrPaused`.
  - `test_report_statusTransitions` (confirmed, invalid, exited from Staked and ExitRequested,
    dropped exit only after `EXIT_REQUEST_TIMEOUT`).
  - `test_report_duplicateIdRejectsWholeReport` (Review focus 2).
  - Fuzz `testFuzz_dataRoot_acceptedByRealDepositContract` (random 48-byte key, 96-byte
    signature, amount ≥ 1 CMU).
- [ ] **Step 2:** run → FAIL. **Step 3:** implement. **Step 4:** pass; run `forge build --sizes`
  and record the pool implementation size in the PR (size decision, see File structure).
  Commit `feat(pool): add validator registration and beacon deposits`.

### Task 6: exits through EIP-7002

**Files:**
- Create: `src/pool/PoolExits.sol`, `test/mocks/WithdrawalRequestsMock.sol` (settable fee,
  records calldata, can fail), `test/pool/PoolExits.t.sol`

**Interfaces:**
- Produces (external): `requestValidatorExits(ids, maxFeePerRequest)`,
  `requestPartialWithdrawal(id, amountGwei, maxFee)`, `triggerForcedExits(maxValidators,
  maxFeePerRequest)`, `exitRequestFee`, `forcedExitEligibleAt`, `forcedExitDelay`,
  `forcedExitCount`.
- Rules (spec 7, 7.1): calldata `pubkey ++ uint64 amount (big-endian)`, exact fee per request,
  refund last under the lock, `msg.value` never added to `accountedBalance`;
  `forcedExitCount = ceil((pending - buffered - exiting * 32 CMU) / 32 CMU)`, capped by
  `maxValidators`; candidates are `Staked` with `stakedAt + minExitAge <= now`, lowest ids first.

- [ ] **Step 1: failing tests:**
  - `test_exit_payloadAndExactFee` (mock sees 56-byte calldata, amount 0, value == fee),
    `test_exit_refundsExcess`, `test_exit_revertsAboveMaxFee` (`ExitFeeAboveLimit`),
    `test_exit_revertsShortValue` (`InsufficientFeeValue`), `test_exit_failedCall`
    (`ExitRequestFailed(id)`), `test_exit_operatorOrOwnerOnly`, `test_exit_reRequestAllowed`.
  - `test_exit_rejectedRefundRevertsEverything` (Review focus 3).
  - `test_exit_poolBalanceNeverPaysFee` (pool balance and `accountedBalance` unchanged).
  - `test_partial_amountNonZeroAndStakedOnly`.
  - `test_forced_notBeforeDelay` (`ForcedExitNotAllowed(eligibleAt)`),
    `test_forced_countMatchesShortfall`, `test_forced_secondCallReverts`,
    `test_forced_skipsYoungValidators`, `test_forced_droppedExitCanBePickedAgain`,
    `test_forced_worksWhilePausedAndHeld`.
  - `test_forced_gasAtThousandKeys` (A11; records gas in the PR).
- [ ] **Step 2:** run → FAIL. **Step 3:** implement. **Step 4:** pass. Commit
  `feat(pool): add eip-7002 exits and forced exits`.

### Task 7: governance, views, composition, upgrade test, invariants

**Files:**
- Create: `src/pool/PoolGovernance.sol`, `src/pool/PoolViews.sol`, `src/pool/StakingPool.sol`,
  `test/pool/PoolGovernance.t.sol`, `test/pool/PoolViews.t.sol`, `test/pool/Upgrade.t.sol`,
  `test/mocks/StakingPoolV2Mock.sol`, `test/fuzz/PoolRoundTrip.t.sol`,
  `test/invariant/PoolHandler.sol`, `test/invariant/PoolInvariants.t.sol`
- Modify: `src/interfaces/IStakingPool.sol` (two errors, A2)

**Interfaces:**
- Produces: `StakingPool(uint64 genesisTime, uint64 secondsPerSlot)` constructor (immutables;
  `_disableInitializers()`), `initialize(PoolParams params, PoolDefaults defaults, address owner)
  external payable initializer` (seeds from `msg.value`), `struct PoolDefaults { uint64
  commissionTimelock; uint64 forcedExitDelay; uint16 bufferTargetBps; uint32 vettedKeyLimit;
  uint16 maxRewardAprBps; uint16 maxLossBps; uint64 maxReportGap; uint64 lossConfirmSlots;
  uint64 minExitAge; uint64 exitRequestTimeout; }` (in `StakingPoolStorage.sol`, not in the ABI).
- Produces (external): every remaining `IStakingPool` function (pauses, `setRole`,
  `setParameter`, `setCommissionRecipient`, commission propose/apply/cancel, `poolSummary`,
  `positionOf`, role and flag getters, `registry`).

- [ ] **Step 1: failing tests:**
  - Governance: guardian or owner pause, owner only unpause; `setRole` for the three roles,
    `ZeroAddress`, unknown role; `setParameter` for each of the ten names with
    `ParameterChanged`, `UnknownParameter`, `InvalidParameter` (bps above 10 000, zero gap or
    delay); commission decrease at once, increase after `commissionTimelock`
    (`CommissionTimelockActive(eta)`), `CommissionAboveCap(bps, 2000)`, `NoPendingCommission`,
    owner cancel.
  - Views: `poolSummary` and `positionOf` field by field after a scripted history
    (deposit, stake, report, request, finalize).
  - `test_upgrade_keepsStateAndAddress`: upgrade the beacon to `StakingPoolV2Mock`; all
    balances, shares, tickets and validators read the same; `withdrawalCredentials` unchanged.
  - `test_initialize_onlyOnce`, `test_implementation_cannotBeInitialized`.
  - Fuzz `testFuzz_depositThenWithdraw_neverReturnsMore`: deposit `x`, request all shares,
    finalize → `assets <= x`.
  - Invariants (handler: deposit, requestWithdraw, claim, report with bounded random rewards and
    losses, donations, warps; ghost sums):
    - `invariant_assetsMatchTerms`: `totalAssets == buffered + clBalance + inFlight`;
      `address(pool).balance >= accountedBalance >= reservedAssets`.
    - `invariant_sharesConserved`: `totalShares == Σ free shares + Σ escrowed` (dead and
      recipient included).
    - `invariant_reservedEqualsFinalizedUnclaimed`.
    - `invariant_noOneWithdrawsMoreThanTheirShare`: every claim `<= maxAssets` and `<=` the value
      at finalization; total paid `<=` total deposited + recognised rewards.
    - `invariant_commissionOnlyAboveHighWaterMark`: high-water mark never decreases; commission
      shares are minted only by a report whose post price exceeded the previous mark.
    - `invariant_inflationAttackFails`: attacker ghost profit (paid − deposited − donated) `<= 0`;
      every victim deposit is worth at least `deposit - 1 - pricePerShare` wei at once.
- [ ] **Step 2:** run → FAIL. **Step 3:** implement. **Step 4:** `forge test`, `forge coverage`
  (targets met), slither clean or triaged in `docs/static-analysis.md`. Commit
  `feat(pool): add governance, views and the composed staking pool`; open PR 1 for review.

## PR 2: registry and commission splitter (`feat/staking-registry-splitter`)

### Task 8: `StakingPoolRegistry`

**Files:** create `src/registry/StakingPoolRegistry.sol`, `test/registry/Registry.t.sol`.

**Interfaces:**
- Produces: `constructor(address owner, address beacon, uint256 seedAssets, PoolDefaults
  defaults)`; everything in `IStakingPoolRegistry`. `createPool` deploys
  `new BeaconProxy{value: msg.value}(beacon, abi.encodeCall(StakingPool.initialize, (params,
  defaults, owner)))`. `getPools` and `getPool` read live pool figures; `poolsOf` filters by
  each pool's live `operator()` so an operator change is reflected.

- [ ] **Step 1: failing tests:** owner-only `createPool`; `InvalidSeed(sent, 1e18)`;
  `InvalidName(0, 64)` and `InvalidName(65, 64)`; `ZeroAddress` for each role;
  `CommissionAboveCap(2001, 2000)`; `PoolCreated(pool, operator, name, 1000, 1e18)`; the new pool
  has `deadShares > 0`, `owner() == registry owner`, credentials with its own address;
  `setPoolStatus` transitions and `InvalidStatus(None)`; `getPools` pagination and
  `PageLimitTooLarge(101, 100)`; `poolsOf` after `setRole(OPERATOR)`.
- [ ] **Step 2–4:** fail, implement, pass. Commit `feat(registry): add pool factory and directory`.

### Task 9: `CommissionSplitter`

**Files:** create `src/splitter/CommissionSplitter.sol`, `test/splitter/Splitter.t.sol`,
`test/invariant/SplitterInvariants.t.sol`.

**Interfaces:**
- Produces: `constructor(address owner, address registry, address treasury)` with
  `operatorShareBps = 5000`; everything in `ICommissionSplitter`. `receive()` accepts CMU only
  from the pool whose `claim` is in progress (transient storage slot set by `claimRedeem`).

- [ ] **Step 1: failing tests:** `onCommissionMinted` from a non-pool → `UnknownPool`; 50/50
  split with odd shares (operator rounds down, treasury gets the rest);
  `test_ratioChange_doesNotTouchEarned`; `test_treasuryChange_doesNotTouchEarned`;
  `test_operatorChange_oldOperatorKeepsEarned` (end to end with a real pool);
  `requestRedeem` → pool ticket, `ZeroAmount` when nothing is attributed; `claimRedeem` credits
  the request's payee whoever calls; `release` pays only the payee, `NothingToRelease`;
  a payee that rejects CMU blocks only itself; plain CMU sent to the splitter reverts;
  `setOperatorShareBps(10_001)` → `InvalidShareBps`.
  Invariant: per pool, Σ attributed shares + Σ shares in open splitter requests == the splitter's
  shares in that pool (free + escrowed).
- [ ] **Step 2–4:** fail, implement, pass. Commit `feat(splitter): add per-report commission splitter`;
  open PR 2.

## PR 3: oracle committee, governance wiring and scenarios (`feat/staking-oracle-governance`)

**Maintainer adjustments (2026-12-11), done as the first commits of PR 3:**

- **Gas.** A report listing all 1 500 keys costs about 31.8M gas in `submitReport` alone (about
  21 000 per id), above the 2^24 transaction gas cap of Osaka (EIP-7825). Before Task 10:
  1. **Continuation rule** (`ReportChecks`, no pool code): a report less than one frame
     (`FRAME_SLOTS` = 7 200) after the last value report, applied or held, must repeat the
     stored CL figures with `elReceivedWei` = 0, and reverts `ReportIsHeld` while a report is
     held. This also closes a gap on `main`: two 3 % losses one slot apart applied without a
     hold. Spec 5.3 states the snapshot rules, the rule and the minimum gap.
  2. **Per-report id cap** of 300 ids across the four lists (`ValidatorLogic.checkUpdates`,
     `ReportOutOfBounds("VALIDATOR_COUNT")`). Spec 5.3 says how the oracle splits a batch.
  `StakingPool` must not grow (it stays 23 837 bytes).
- **Committee.** Validator ids must be strictly increasing; a malformed report is rejected,
  never held. Tests: the forwarding vote reverts on a malformed report; unvoted members forward a
  corrected one for the same `refSlot`; a `refSlot` made unreachable by spent votes recovers at
  the next slot (spec 5.4). The forwarding vote at the cap is pinned under half of 2^24
  (`test_forward_gasAt*`, skipped by the coverage job).
- **Deploy order** changed in PR 2: the registry deploys its own splitter (Task 11 below).
- **Finalization cap** (amendment before merge): a report finalizes at most
  `MAX_FINALIZATIONS_PER_REPORT` = 30 requests (new linked library `WithdrawalQueue`); a further
  `finalizeUpToRequestId` stops at the cap without reverting, and continuations finalize too.
  The worst forwarding vote (300 ids, 30 finalizations, commission and splitter hook, calldata)
  is pinned under half of 2^24 (`test_forward_gasAtIdCapAndFinalizationCap`).

### Task 10: `IOracleCommittee` and `OracleCommittee`

**Files:** create `src/interfaces/IOracleCommittee.sol`, `src/oracle/OracleCommittee.sol`,
`test/oracle/OracleCommittee.t.sol`; add the interface to the ABI list in the spec (section 14).

**Interfaces (new ABI, A2):**
- `submitReport(address pool, IStakingPool.OracleReport calldata report)`: member only; one vote
  per member per `(pool, refSlot)`; the vote counts for `keccak256(abi.encode(pool, report,
  membersVersion))`; the vote that reaches `quorum()` calls `pool.submitReport(report)` and a
  revert there reverts the vote.
- `setMembers(address[] members, uint8 quorum)`: owner (timelock) only; `quorum > members / 2`,
  at most 16 members, no zero or duplicate member; bumps `membersVersion`, which voids open votes.
- Views: `members()`, `quorum()`, `membersVersion()`, `votes(pool, reportHash)`, `registry()`,
  `owner()`.
- Events: `ReportVoted(pool, refSlot, member, reportHash, votes)`,
  `ReportForwarded(pool, refSlot, reportHash)`, `MembersSet(members, quorum, membersVersion)`.
- Errors: `Unauthorized(caller)`, `UnknownPool(pool)`, `AlreadyVoted(member, pool, refSlot)`,
  `InvalidQuorum(quorum, memberCount)`, `InvalidMember(member)`.
- As built, also: `ZeroAddress()`, `TooManyMembers(count, max)`, `hasVoted(pool, refSlot,
  member)`, `maxMembers()`; `setMembers(newMembers, newQuorum)`. `reportHash` is
  `keccak256(abi.encode(report))`, the pool's held-report hash; the tally key adds the pool and
  `membersVersion`.

- [ ] **Step 1: failing tests:** 3-of-5 forwards on the third matching vote, not the second;
  two different reports for the same slot never mix votes; `AlreadyVoted`; non-member;
  non-registry pool; member change voids open votes; `InvalidQuorum(2, 5)`; the forwarded call
  hits the pool's own checks (stale report bubbles up).
- [ ] **Step 2–4:** fail, implement, pass. Commit `feat(oracle): add n-of-m oracle committee`.

### Task 11: deploy logic, timelock and guardian wiring, scenarios

**Files:** create `script/DeployStaking.sol`, `test/scenario/Base.t.sol`,
`test/scenario/Governance.t.sol`, `test/scenario/Slashing.t.sol`, `test/scenario/HeldReport.t.sol`,
`test/scenario/OracleOffline.t.sol`, `test/scenario/ForcedExit.t.sol`,
`test/scenario/OperatorChange.t.sol`.

**Interfaces:**
- Produces: `DeployStaking.deploy(DeployConfig memory) internal returns (Deployment memory)` with
  `DeployConfig { address deployer; uint64 genesisTime; uint64 secondsPerSlot; uint256
  timelockDelay; address proposer; address guardian; address treasury; address oracle; address[]
  committeeMembers; uint8 committeeQuorum; uint256 seedAssets; PoolDefaults defaults; }` and
  `Deployment { timelock, implementation, beacon, registry, splitter, committee, poolOracle }`.
  The oracle is set exactly one way: committee members (then `committee` is deployed and is the
  pools' oracle) or a single `oracle` address with no members (the devnet case of D3, `committee`
  zero); anything else reverts `InvalidOracleConfig`. **Order (changed in PR 2):** timelock
  (`deployer` is the temporary admin, grants `CANCELLER_ROLE` to the guardian, then renounces
  admin), implementation, beacon (owner timelock), registry (owner timelock; its constructor takes
  `treasury` and deploys the CommissionSplitter), committee (owner timelock, bound to the
  registry). `Deployment.splitter` is read from `registry.commissionSplitter()`. After deploying,
  `checkWiring` asserts beacon owner and implementation, registry owner, beacon and seed, splitter
  bound to the registry with the timelock as owner and the configured treasury, committee bound to
  the registry, the timelock's roles (proposer = executor = multisig, guardian = canceller only,
  self-administered) and that the deployer holds no role; a mismatch reverts `WiringMismatch`.
  On chain 1912 it reverts when `timelockDelay < 7 days` (`TimelockDelayTooShort(delay,
  minimum)`, A4); tested with `vm.chainId(1912)` at 7 days − 1 s (reverts) and 7 days (passes).
  The devnet 1 h delay is PR 4's script.

- [ ] **Step 1: failing tests:**
  - Governance: after deploy, the deployer holds no timelock role; a parameter change through
    the timelock executes only after 7 days; the guardian cancels a scheduled operation; the
    guardian pauses at once but cannot unpause; an upgrade through the timelock reaches every
    pool.
  - Slashing: a 6 % loss is held; pending tickets are finalized only after the confirming
    report and get the lower value; no commission until the price passes the old mark.
  - Held report: a third-party top-up (CL rise) is held; guardian confirms; guardian rejects;
    a newer passing report replaces the hold.
  - Oracle offline: no reports for 10 days; `requestWithdraw` and claims of finalized tickets
    work; forced exits work; the guardian cannot replace the oracle; the owner replaces it after
    the timelock delay.
  - Forced exit: the operator disappears; after `forcedExitDelay` a user pays the fee, gets the
    refund, the right count exits; a second call reverts; a dropped exit is picked again.
  - Operator change through the timelock: commission before the change stays with the old
    operator in the splitter, after it goes to the new one; the old operator loses all operator
    functions.
- [ ] **Step 2–4:** fail, implement, pass; coverage targets still met. Commit
  `test: add full-system governance and scenario tests`; open PR 3.

## PR 4: devnet deploy script (`feat/staking-devnet-deploy`)

### Task 12: `DeployDevnet.s.sol` (not run)

**Files:** create `script/DeployDevnet.s.sol`, `test/script/DeployDevnet.t.sol`,
`docs/deploy-devnet.md`.

- [ ] **Step 1: failing tests:** `test_refusesOtherChains` (`block.chainid != 19129` →
  `WrongChain(chainid)`); `test_dryRunOnLocalChain19129` (`vm.chainId(19129)`, mocks etched at the
  system addresses): the wiring matches `DeployConfig`, the deployer holds no role, the timelock
  delay is 1 hour (A4).
- [ ] **Step 2:** implement: reads `DEVNET_GENESIS_TIME`, the multisig, treasury and oracle
  addresses from the environment (`vm.envAddress`, `vm.envUint`) and validates them (non-zero,
  genesis time in the past); timelock delay 1 h (A4); D13 devnet defaults (commission timelock 1 h, forced exit delay 1 h,
  frame 225 epochs of 6 s slots, vetted key limit 16, A10); one EOA oracle (D3). The deployer
  key is never read from a file in the repo: the doc uses `forge script ... --account <keystore
  name>` with a Foundry keystore outside the repo.
- [ ] **Step 3:** `docs/deploy-devnet.md`: prerequisites, the exact command, what to check
  after, and **"do not run before the maintainers ACC, after phase N on the devnet is done"**.
- [ ] **Step 4:** tests pass, CI green. Commit `feat(script): add devnet-only deploy script`;
  open PR 4. **The script is not run.**

**Changed in PR 4 (maintainers' adjustments, 2026-12-11):** the script calls
`DeployStaking.deploy` (order timelock, implementation, beacon, registry with its splitter, no
committee for the EOA oracle). Inputs `DEVNET_GENESIS_TIME`, `DEVNET_SECONDS_PER_SLOT`,
`DEVNET_MULTISIG` (proposer, executor and guardian, D4/D17), `DEVNET_TREASURY`, `DEVNET_ORACLE`.
Before deploying it reverts on another chain (`WrongChain`), genesis time 0
(`ZeroGenesisTime`), in the future (`GenesisTimeInFuture`) or other than the devnet's pinned
beacon genesis 1796392432 (`GenesisTimeMismatch`), slots other than 6 s
(`WrongSecondsPerSlot`), a zero address (`DeployStaking.ZeroAddress`), and missing code at the
deposit contract or the EIP-7002 contract (`MissingSystemContract`). `checkWiring` also compares
the committee's `members()` and `quorum()` with the config (deferred from PR 3). Extra tests:
pool constants vs the devnet beacon config (`SLOTS_PER_EPOCH` 32,
`MIN_VALIDATOR_WITHDRAWABILITY_DELAY` 256, `FRAME_SLOTS` 7 200), the first pool through the
timelock, and a fuzz test pinning WithdrawalQueue's share math to `PoolShares._toAssets`.
Docs: `docs/deploy-devnet.md`. Phase N on the devnet is done; the maintainers' ACC is the only
gate before a run.

**Requirement for the future chain 1912 deploy script (maintainers, PR #7 amendment):**
`DEVNET_MULTISIG` may be an EOA on the devnet only. Any non-devnet deploy script must require
contract code at the multisig address (the 2-of-3 Safe, D4) and refuse an EOA, and must re-check
`SLOTS_PER_EPOCH`, `MIN_VALIDATOR_WITHDRAWABILITY_DELAY` and `FRAME_SLOTS` against chain 1912's
beacon config. The devnet script also gained `ChainClockOffSlotGrid` (the chain's block time
must sit on the pinned genesis' 6 s slot grid) after the fresh review.

## Execution order and gates

1. Maintainers ACC section A (done 2026-12-09, A4 changed). If the pool implementation is over
   24 KiB after Task 5, the library split is reported to the maintainers before it is done.
2. PR 1 (Tasks 1–7) → review → merge.
3. PR 2 (Tasks 8–9), PR 3 (Tasks 10–11), PR 4 (Task 12), each after the previous one merged.
4. Running the deploy script: a separate task, after a maintainer ACC (phase N on the devnet is done).
5. Before any non-devnet deployment: the AI and tool review with its exit criteria (spec D18, changed
   2026-12-27; before that, an external audit). The contracts stay marked as unaudited.
