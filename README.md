# CointMU-Contracts

Smart contracts for the CointMU proof-of-stake network. The first one is the native-CMU staking
pool: users delegate CMU to a pool run by an operator, and the pool owns its validators'
withdrawal credentials.

**Status: design only.** This repo holds specs and Solidity interfaces. Nothing is implemented
or deployed yet.

## Layout

```
docs/            specs (start with docs/staking-pool-spec.md)
src/interfaces/  Solidity interfaces (the public ABI)
foundry.toml     Foundry config with the pinned compiler
```

## Build

Requires [Foundry](https://book.getfoundry.sh/). `forge` downloads the pinned compiler itself.

```bash
forge build
```

| Setting | Value | Why |
|---|---|---|
| `solc_version` | `0.8.39` | Latest stable release (2026-11-19). Fusaka support landed in 0.8.31. |
| `evm_version` | `osaka` | The CointMU PoS devnet (chain 19129) runs Fulu/Osaka (Fusaka) from genesis. |

## License

No license chosen yet. Until one is, all rights are reserved and Solidity files use
`SPDX-License-Identifier: UNLICENSED`.
