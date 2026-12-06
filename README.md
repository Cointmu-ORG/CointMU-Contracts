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

The maintainers chose MIT (decision D12, 2026-12-06). It takes effect at deployment: the source
is published then, and verified on the CointMU explorer once the explorer supports it.

Until deployment, this repo stays private, all rights are reserved, and Solidity files keep
`SPDX-License-Identifier: UNLICENSED`. At deployment, add a `LICENSE` file and switch the
SPDX lines to `MIT`.
