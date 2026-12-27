# Deploying the staking pool to the devnet (chain 19129)

> **Do not run before the maintainers ACC.** Phase N on the devnet is done; the maintainers' ACC
> is the only remaining gate. The contracts are **unaudited**. This script deploys to the CointMU
> PoS devnet (chain 19129) only and refuses any other chain. Nothing here deploys to chain 1912.

`script/DeployDevnet.s.sol` deploys, in this order (plan Task 12, spec D3/D4/D9/D13):

1. `StakingTimelock` (a `TimelockController`), delay 1 hour (A4). The maintainers multisig is proposer, executor and
   canceller (the guardian, D17). The deployer is admin only for the two calls that grant the
   canceller role and renounce the admin role.
2. The `StakingPool` implementation (genesis time and 6 s slots are immutables) and its linked
   libraries (`ValidatorLogic`, `ExitLogic`, `ReportChecks`, `WithdrawalQueue`,
   `ParameterLogic`).
3. `UpgradeableBeacon`, owned by the timelock.
4. `StakingPoolRegistry`, owned by the timelock, seed 1 CMU. Its constructor deploys the
   `CommissionSplitter` (`registry.commissionSplitter()`), bound to the registry.
5. No oracle committee: on the devnet the oracle is one EOA (D3).

No pool is created. The first pool goes through the timelock afterwards (see below).

## Prerequisites

- Foundry v1.10.1 (the version CI pins).
- A Foundry keystore **outside this repository**, for an account funded on the devnet. Create
  it with `cast wallet import <keystore name> --interactive`. Never put a private key, a
  mnemonic or a keystore file in the repo or in an environment file inside it.
- The addresses, all non-zero, on the devnet:
  - the 2-of-3 maintainers multisig (proposer, executor, canceller, every pool's guardian).
    **On the devnet only**, `DEVNET_MULTISIG` may be an EOA: the script does not require code
    at it. On chain 1912 `DeployStaking` requires contract code there and refuses an EOA (spec 5.5).
    It must be a 2-of-3 Safe (D4). Any other non-devnet deploy script must check this too;
  - the team treasury (the splitter's first treasury, D9);
  - the devnet oracle EOA (D3).

  Write each address in its EIP-55 checksummed form, as `cast to-check-sum-address <address>`
  prints it. The script refuses a mixed-case address whose checksum does not match, and it also
  refuses an all-lowercase or all-uppercase address, since neither form carries a checksum
  (`InvalidAddressChecksum(variable)`, naming the environment variable).
- The devnet's RPC endpoint (written `<devnet-host>` below; never commit the real address).

### Pre-deploy checklist

The script reverts with a named error when one of its own checks fails. It compares the
genesis time and slot time with values pinned in the script, not with the beacon chain, so the
beacon node must be checked by hand.

- [ ] `cast chain-id --rpc-url http://<devnet-host>:<rpc-port>` prints `19129`
      (else `WrongChain`).
- [ ] The devnet's beacon genesis time is `1797407848` (`MIN_GENESIS_TIME` 1797407788 +
      `GENESIS_DELAY` 60; re-genesis of 2026-12-16). Read it from the beacon node, which the
      script cannot do:
      `curl -s http://<beacon-host>:<beacon-port>/eth/v1/beacon/genesis | jq -r .data.genesis_time`
      must print `1797407848`. If it does not, the devnet was re-genesised: stop, and do not
      change the pinned value without a new review.
- [ ] `DEVNET_GENESIS_TIME` is `1797407848` and `DEVNET_SECONDS_PER_SLOT` is `6`. The script
      refuses 0 (`ZeroGenesisTime`), a time in the future (`GenesisTimeInFuture`), any value
      but the pinned one (`GenesisTimeMismatch`) and slots other than 6 s
      (`WrongSecondsPerSlot`). As a partial check against the chain itself, it also refuses a
      chain whose latest block time is not genesis + a whole number of 6 s slots
      (`ChainClockOffSlotGrid`); a re-genesised chain can still pass this by chance.
- [ ] Code exists at the deposit contract `0x00000000219ab540356cBB839Cbe05303d7705Fa` and at
      the EIP-7002 withdrawal request contract `0x00000961Ef480Eb55e80D19ad83579A64c007002`
      (else `MissingSystemContract`). The pool's constructor also refuses a deposit contract with other
      code (`InvalidDepositContract`): `cast codehash <address> --rpc-url <rpc>` must print
      `0x6c029a231254fadb724d63be769f75eedd66362df034a3e663252b49d062a666`.
- [ ] The beacon node uses the same deposit contract: `DEPOSIT_CONTRACT_ADDRESS` in
      `/eth/v1/config/spec` is the address above. The script cannot check this.
- [ ] The pool's constants match the devnet beacon config (`/eth/v1/config/spec` on the
      devnet's beacon node; `test_poolConstantsMatchDevnetBeaconConfig` pins them):

      | Pool constant | Value | Beacon config |
      |---|---|---|
      | `SLOTS_PER_EPOCH` | 32 | `SLOTS_PER_EPOCH` (mainnet preset) |
      | `MIN_VALIDATOR_WITHDRAWABILITY_DELAY_EPOCHS` | 256 | `MIN_VALIDATOR_WITHDRAWABILITY_DELAY` |
      | `FRAME_SLOTS` | 225 epochs × 32 = 7 200 | D13 oracle frame, in slots |
      | seconds per slot | 6 | `SLOT_DURATION_MS` 6000 |

      **Before any chain 1912 deploy, re-check these values against chain 1912's beacon
      config.** They are compiled into the pool and its libraries. Also set `maxRewardAprBps` from
      the stake expected there (spec 5.5): `DeployStaking` refuses a chain 1912 deployment without
      `expectedStakeGwei`, or with a bound that does not fit it. It also refuses the devnet's
      settings there: the single-address oracle, the one-hour delays and exit timings for another
      slot time (the full list is in spec 5.5).
- [ ] `forge test` passes on the commit you deploy, including `test/script/DeployDevnet.t.sol`.

## The command

Set the inputs (no secrets among them; the three addresses EIP-55 checksummed, see Prerequisites):

```bash
export DEVNET_GENESIS_TIME=1797407848
export DEVNET_SECONDS_PER_SLOT=6
export DEVNET_MULTISIG=<maintainers multisig address>
export DEVNET_TREASURY=<treasury address>
export DEVNET_ORACLE=<devnet oracle EOA address>
```

Simulate first (nothing is sent without `--broadcast`):

```bash
forge script script/DeployDevnet.s.sol:DeployDevnet \
  --rpc-url http://<devnet-host>:<rpc-port> \
  --account <keystore name> \
  --sender <deployer address>
```

Read the prepared sequence: the library deployments come first, then the contracts above. Then
deploy:

```bash
forge script script/DeployDevnet.s.sol:DeployDevnet \
  --rpc-url http://<devnet-host>:<rpc-port> \
  --account <keystore name> \
  --sender <deployer address> \
  --broadcast \
  --slow
```

`--slow` sends each transaction after the previous one succeeded. `--sender` must be the
keystore's address; it fixes the library addresses between simulation and broadcast.

## What to check after the deploy

The script already reverts the whole run if any of these fail (`DeployStaking.checkWiring`,
`WiringMismatch(what)`). Check them again on the chain, from the addresses in
`broadcast/DeployDevnet.s.sol/19129/run-latest.json`:

- [ ] `beacon.owner()` and `registry.owner()` are the timelock.
- [ ] `beacon.implementation()` is the deployed `StakingPool`.
- [ ] `registry.commissionSplitter()` is non-zero, and `splitter.registry()` is the registry,
      `splitter.owner()` the timelock, `splitter.treasury()` the treasury.
- [ ] `registry.seedAssets()` is `1000000000000000000` (1 CMU).
- [ ] `timelock.getMinDelay()` is `3600` (1 hour).
- [ ] The deployer holds no timelock role: `hasRole(role, <deployer>)` is false for
      `DEFAULT_ADMIN_ROLE`, `PROPOSER_ROLE`, `EXECUTOR_ROLE` and `CANCELLER_ROLE`.
- [ ] The multisig holds `PROPOSER_ROLE`, `EXECUTOR_ROLE` and `CANCELLER_ROLE`.
- [ ] No committee was deployed; pools take the oracle EOA as `oracle`. (With a committee,
      `committee.members()` and `committee.quorum()` must equal the config; the script checks
      that too.)
- [ ] Record the addresses in the maintainers' deployment notes, not in this repo.

## Creating the first pool (through the timelock)

Only the timelock can call `registry.createPool`. The multisig schedules the call, waits the
1 hour delay, then executes it with the 1 CMU seed. `commissionRecipient` must be the registry's
splitter (`registry.commissionSplitter()`), else `createPool` reverts with
`InvalidCommissionRecipient`.

1. Build the calldata:

   ```bash
   cast calldata "createPool((string,address,address,address,address,uint16,uint256))" \
     "(\"<pool name>\",<operator>,<devnet oracle EOA>,<maintainers multisig>,<registry.commissionSplitter()>,1000,1000000000000000000)"
   ```

   Fields: name, operator, oracle, guardian (the multisig), commission recipient (the splitter),
   commission 1000 bps (10 %, at most 2000), minimum deposit 1 CMU.

2. From the multisig, call
   `timelock.schedule(<registry>, 1000000000000000000, <calldata>, 0x00…00, <salt>, 3600)`.
3. After at least 1 hour, from the multisig, call
   `timelock.execute(<registry>, 1000000000000000000, <calldata>, 0x00…00, <salt>)` with a value
   of 1 CMU. An earlier call reverts.
4. Check `registry.poolCount()` is 1 and, on `registry.poolAt(0)`: `owner()` is the timelock,
   `oracle()` the oracle EOA, `commissionRecipient()` the splitter, `totalAssets()` 1 CMU,
   `commissionTimelock()` and `forcedExitDelay()` 3600.

`test_firstPoolThroughTimelockAfterOneHour` runs these steps on a local chain.
