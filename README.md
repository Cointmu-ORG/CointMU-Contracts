# CointMU-Contracts

Smart contracts for the CointMU proof-of-stake network. The first one is the native-CMU staking
pool: users delegate CMU to a pool run by an operator, and the pool owns its validators'
withdrawal credentials.

> [!WARNING]
> **Unaudited. Not deployed. Not for production.** The staking pool is work in progress. Nothing
> here has been audited or deployed to any network. Do not send funds to any address that claims
> to be a CointMU staking pool built from this repo.

## Layout

```
docs/            specs (start with docs/staking-pool-spec.md) and plans
src/interfaces/  Solidity interfaces (the public ABI)
src/pool/        staking pool: StakingPool, its modules and linked libraries (unaudited)
test/            Foundry tests
lib/             pinned dependencies (git submodules): OpenZeppelin Contracts v5.6.1, forge-std v1.17.0
foundry.toml     Foundry config with the pinned compiler
```

## Build

Requires [Foundry](https://book.getfoundry.sh/). `forge` downloads the pinned compiler itself.

```bash
git submodule update --init --recursive
forge build
forge test
forge coverage --no-match-coverage '(test|script)/'
```

CI also runs slither `0.11.6` (see [docs/static-analysis.md](docs/static-analysis.md)).

| Setting | Value | Why |
|---|---|---|
| `solc_version` | `0.8.39` | Latest stable release (2026-11-19). Fusaka support landed in 0.8.31. |
| `evm_version` | `osaka` | The CointMU PoS devnet (chain 19129) runs Fulu/Osaka (Fusaka) from genesis. |

## Upgrades

Every pool is a `BeaconProxy` pointing at one `UpgradeableBeacon`. The beacon's owner is the
governance `StakingTimelock`. The implementation (`StakingPool`) is deployed once and links
five external libraries: `ValidatorLogic`, `ExitLogic`, `ReportChecks`, `WithdrawalQueue` and
`ParameterLogic`.

- **Where state lives.** All pool state sits in one ERC-7201 namespace,
  `cointmu.storage.StakingPool` (`StakingPoolStorage.Layout`). The libraries have no storage
  and no immutables. Each call reaches them by `DELEGATECALL`, with the pool's `Layout` passed by
  reference, so they read and write the pool's storage and balance only. A direct call to a
  state-changing library function reverts (Solidity's library call protection;
  `test/pool/LibraryCallProtection.t.sol`).
- **Where library addresses live.** The compiler writes them into the implementation's bytecode
  at link time. They are not in storage, so a pool cannot point at a different library by
  itself.
- **Upgrade steps.**
  1. Deploy the libraries that changed. Unchanged libraries can be reused at their current
     address.
  2. Deploy the new implementation, linked to those addresses (`forge create --libraries
     src/pool/ValidatorLogic.sol:ValidatorLogic:<address> ...`). Its constructor disables
     initializers. Pass the same genesis time, slot length and deposit contract as before, and compare
     `depositContract()` of the old and the new implementation: the constructor checks the code at that
     address, not which copy of it the beacon chain uses.
  3. The timelock calls `UpgradeableBeacon.upgradeTo(newImplementation)`. Every pool switches at
     once; pool addresses, and so withdrawal credentials, do not change.
- **Before the first release** the layout still changes in ways these rules forbid. Never upgrade a
  test deployment of an older commit: deploy the system again.
- **Layout rules.**
  - Only append fields to the end of `Layout`. Never reorder, remove or retype a field: another
    field's offset would move. One exception keeps every offset: a small field may go right
    after the last member of a packed slot when it fits in that slot's unused bytes (as
    `lastValueRefSlot` does next to `firstHeldRefSlot`); it reads as 0 in pools upgraded to it.
  - `params` (`PoolDefaults`) is the last field on purpose. It may grow at its end only while
    no field follows it. Once a field is appended after it, add new parameters as new fields.
  - Never change `IStakingPool.Validator`. It is an array element, so a different size moves
    every validator after the first.
  - `WithdrawalRequest` and `ExitClock` are mapping values: they may only grow at their end.
  - `test/pool/Upgrade.t.sol` puts a value in every field, then pins every offset (mapping and
    array slots included) before and after an upgrade. It also checks that every view reads
    the same afterwards.
  - New library code must use the same `Layout`. Because a library is called by the
    implementation it is linked into, an old implementation never runs a new library.
- **Size.** CI fails if any deployable contract in `src/`, the libraries included, reaches the
  EIP-170 limit of 24 576 bytes.

## Security

Please do not report vulnerabilities in public issues. Use GitHub private vulnerability
reporting: [Report a vulnerability](https://github.com/Cointmu-ORG/CointMU-Contracts/security/advisories/new)
(Security tab → "Report a vulnerability"). See [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) (decision D12, 2026-12-06). Every Solidity file carries
`SPDX-License-Identifier: MIT`.
