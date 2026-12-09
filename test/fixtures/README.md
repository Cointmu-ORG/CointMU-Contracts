# Test fixtures

## `deposit_contract.creation.hex`

Creation bytecode of the official beacon-chain deposit contract (the contract at
`0x00000000219ab540356cBB839Cbe05303d7705Fa` on Ethereum mainnet and on the CointMU devnet).
Tests deploy it and copy its code and initial storage to the canonical address, so every pool
deposit is checked by the real contract, including its own `deposit_data_root` check.

| | |
|---|---|
| Source | `ethereum/consensus-specs`, `solidity_deposit_contract/deposit_contract.json`, field `bytecode` |
| Commit | `e4a9c5fa29def20c4264cd860868f131d6f40e72` (last change to the file; it moved to its own repo in `af4a776`) |
| sha256 of the source JSON | `fbb573648e4fe96a6b731768cbf5165f5037d7bd29f43359c5316eeb9edc78e6` |
| sha256 of this file | `4f99135ff09215bfa37ba11f1bb5583a2c1614dd1320ad200504b24e5258c1c1` |
| Runtime size | 6358 bytes, the size read from the devnet (spec section 17); a test checks it |
