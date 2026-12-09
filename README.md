# CointMU-Contracts

Smart contracts for the CointMU proof-of-stake network. The first one is the native-CMU staking
pool: users delegate CMU to a pool run by an operator, and the pool owns its validators'
withdrawal credentials.

> [!WARNING]
> **Unaudited. Not deployed. Not for production.** This repo holds a design spec and Solidity
> interfaces only. Nothing here has been implemented, audited or deployed to any network. Do not
> send funds to any address that claims to be a CointMU staking pool built from this repo.

## Layout

```
docs/            specs (start with docs/staking-pool-spec.md) and plans
src/interfaces/  Solidity interfaces (the public ABI)
src/             contracts (work in progress, unaudited)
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

## Security

Please do not report vulnerabilities in public issues. Use GitHub private vulnerability
reporting: [Report a vulnerability](https://github.com/Cointmu-ORG/CointMU-Contracts/security/advisories/new)
(Security tab → "Report a vulnerability"). See [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) (decision D12, 2026-12-06). Every Solidity file carries
`SPDX-License-Identifier: MIT`.
