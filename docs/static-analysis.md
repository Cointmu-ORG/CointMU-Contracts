# Static analysis

CI runs slither `0.11.6` (pinned with hashes in `.github/slither-requirements.txt`) over `src/`
with `slither.config.json` and `--fail-low`. Dependencies (`lib/`), tests and scripts are filtered
out. The pool's own linked libraries (`ValidatorLogic`, `ExitLogic`, `ReportChecks`, `WithdrawalQueue`, `ParameterLogic`) are in
`src/` and follow the same rules as every other contract.

Every finding is either fixed or listed here. A listed finding of Low severity or higher is
suppressed on its line with `// slither-disable-next-line <detector> (triaged in
docs/static-analysis.md)`, and the reason is in this table. No detector is turned off globally.

## Fixed (staking pool, PR 1)

| Detector | Location | Fix |
|---|---|---|
| `reentrancy-no-eth` | `PoolReports._applyReport`, `_chargeCommission` | The splitter hook `onCommissionMinted` is now the last step of a report, after the high-water mark, validator updates, finalization and the `ReportApplied` event (checks-effects-interactions). Regression test: `test_commission_splitterHookRunsAfterAllState`. |
| `reentrancy-events` | `ExitLogic.requestPartialWithdrawal` | The event is emitted before the EIP-7002 call. |
| `uninitialized-local` | `ValidatorLogic._checkDisjoint`, `DepositData._toLittleEndian64`, `PoolGovernance.setRole`, `PoolGovernance._validateParameter` | Explicit zero initial values. |
| `arbitrary-send-eth` (partly) | `PoolWithdrawals._sendValue` | Replaced by `_sendToCaller(amount)`: the only destination is `msg.sender`. Slither still reports it; see below. |

## Fixed (oracle committee, PR 3)

| Detector | Location | Fix |
|---|---|---|
| `shadowing-local` | `IOracleCommittee.setMembers(members, quorum)` | Parameters renamed `newMembers`, `newQuorum` (same selector; ABI JSON names only). |

## Suppressed (Low or higher)

| Detector | Location | Why it stays |
|---|---|---|
| `arbitrary-send-eth` | `PoolWithdrawals._sendToCaller` | Sends only to `msg.sender`: a claimant (`claim` checks the ticket owner) or a fee payer getting their own excess `msg.value` back. Runs under the reentrancy lock, after all state changes. A failed send reverts the whole call (`TransferFailed`), so no CMU leaks into rewards. |
| `calls-loop` | `ExitLogic._request` | Calls only the EIP-7002 system contract (fixed address, not user-controlled) once per validator id in a caller-sized batch. A failure reverts the batch with `ExitRequestFailed(id)`; nothing can block other users. |
| `arbitrary-send-eth` | `ValidatorLogic._beaconDeposit` | Slither sees the deposit contract as a parameter. Its only two callers, `PoolValidators.predeposit` and `stake`, pass the implementation's immutable, whose code hash the constructor checked. No caller can choose the address. |
| `calls-loop` | `ValidatorLogic._beaconDeposit` | Calls only the beacon deposit contract (an immutable, code hash checked at construction) once per validator in an operator-sized batch. A failure reverts the batch. |
| `reentrancy-events` | `ExitLogic.requestExits` | Inside the loop, each event is emitted before its own EIP-7002 call; slither flags it against the previous iteration's call. The target is the fixed system contract, and every entry point runs under the pool's reentrancy lock. |
| `arbitrary-send-eth`, `missing-zero-check` | `CommissionSplitter.release` | Pull payment (spec 9.1): sends a payee only its own credit, never to the caller, after zeroing it. `payee` cannot be zero with a credit: operators and treasuries are never zero, and a request's payee is set only by `requestRedeem`. A rejected send reverts (`TransferFailed`) and blocks only that payee. Re-entry finds a zero credit (`test_release_reentryPaysOnce`). |
| `missing-zero-check` | `CommissionSplitter.claimRedeem` (`_claimingPool = pool`) | `pool` has just passed `registry.isPool`, which is never true for the zero address. |
| `reentrancy-benign`, `reentrancy-events` | `CommissionSplitter.requestRedeem`, `claimRedeem` | The request id and the claimed assets are return values of the pool call, so they are recorded after it. The callee is a registry pool (checked with `isPool`): the `StakingPool` implementation behind the beacon, whose `requestWithdraw` and `claim` run under its reentrancy lock and call nothing back except the plain CMU transfer, which the splitter's `receive` only accepts. |
| `calls-loop` | `StakingPoolRegistry._info` (in `getPools`), `poolsOf` | Views that read registry pools only (`poolSummary`, `operator`), one call per row; `getPools` is capped at 100 rows. Pools are created by the owner only (D7). |
| `calls-loop` | `StakingTimelock.replaceGuardian` | One `setRole` call per pool, in a list the proposer fixed when it proposed the replacement. A revert undoes the whole replacement; the proposer can propose another list. |
| `timestamp` | `StakingTimelock.proposeGuardianReplacement`, `replaceGuardian` (timelock delay, 14-day window), `PoolShares._areDepositsPaused`, `_areReportsPaused`, `PoolGovernance._guardianPauseEnd` (14-day guardian pause and cooldown), `WithdrawalQueue.request`, `PoolShares._isInExitWindow` (7-day early-exit window) | The limits are days long; a validator can shift a block by seconds at most. |
| `timestamp` | `StakingPoolRegistry.isPool` | False positive: the comparison is on the listing status enum; `createdAt` shares its storage slot. |
| `timestamp` | `PoolReports._applyReport` | False positive: the comparison is between the share price and the high-water mark; no time is involved. |
| `timestamp` | `ExitLogic.selectForcedExits` (`MIN_EXIT_AGE`, partial cooldown of 9 216 slots), `PoolExits._forcedExitCount` (`forcedExitDelay`), `PoolGovernance.applyCommission` (commission timelock, 14-day window), `ValidatorLogic.checkUpdates` (`EXIT_REQUEST_TIMEOUT`), `ValidatorLogic.removeValidators` (60-day retention), `ExitLogic.requestExits` (as `selectForcedExits`) | Delays of hours to days (devnet 1 h, D13). A proposer can move `block.timestamp` by a few seconds at most, which changes nothing that matters at that scale. |

## Informational (do not fail CI)

| Detector | Location | Why it stays |
|---|---|---|
| `assembly` | `StakingPoolStorage._layout` | Standard ERC-7201 storage pointer (`memory-safe`). |
| `assembly` | `DepositData._words` | Reads the three 32-byte words of a 96-byte signature already in memory (`memory-safe`). |
| `assembly` | `ExitLogic.selectForcedExits` | Shrinks the result array to the number of ids found (`memory-safe`). |
| `low-level-calls` | `ExitLogic._request` | EIP-7002 is called with raw calldata `pubkey ++ uint64 amount` (spec 7); it has no Solidity ABI. The result is checked. |
| `low-level-calls` | `PoolExits._exitFee` | The EIP-7002 fee read is a `staticcall` with empty calldata; the result must be one 32-byte word. |
| `low-level-calls` | `PoolWithdrawals._sendToCaller` | Plain CMU transfer with all gas, result checked (see `arbitrary-send-eth`). |
| `assembly` | `StakingPoolRegistry.poolsOf` | Shrinks the result array to the number of matches (`memory-safe`). |
| `low-level-calls` | `CommissionSplitter.release` | Plain CMU transfer with all gas, result checked (see `arbitrary-send-eth`). |
| `naming-convention` | `StakingPoolStorage.GENESIS_TIME`, `SECONDS_PER_SLOT`, `DEPOSIT_CONTRACT` | Immutables are named like constants (UPPER_CASE) throughout this codebase. |
