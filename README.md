# CarbonLock

Carbon credit staking protocol built on the Stacks blockchain. Lock verified carbon offsets for yield without compromising the environmental retirement commitment — credits remain permanently retired on-chain while stakers earn rewards paid from a separate reward pool.

---

## Table of Contents

- [Overview](#overview)
- [Design Principles](#design-principles)
- [Features](#features)
- [Lock Tiers](#lock-tiers)
- [Contract Reference](#contract-reference)
  - [Owner / Admin Functions](#owner--admin-functions)
  - [Staking Functions](#staking-functions)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Protocol Architecture](#protocol-architecture)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

CarbonLock allows holders of verified carbon credits (Verra VCS, Gold Standard, and similar registries) to stake their retired offsets and earn STX-denominated yield. The contract enforces that every credit batch must carry a permanent retirement flag before it can be staked, ensuring environmental integrity is never sacrificed for financial return.

Yield accrues continuously at a rate determined by the chosen lock tier and can be claimed at any time. The principal (carbon tonnes) is released only after the lock period expires.

---

## Design Principles

- **Immutable retirement flag.** Credits are marked `retired: true` at registration and the flag is never cleared, regardless of staking activity.
- **Separated reward token.** Yield is paid in STX from a pre-funded reward pool — not in the carbon credit itself — so the environmental accounting of each tonne is never diluted.
- **Tiered incentives.** Four lock tiers reward longer commitments with progressively higher APY.
- **Owner-controlled credit registration.** Only the contract deployer may register verified credit batches, preventing unverified or fraudulent offsets from entering the system.
- **Non-custodial yield claims.** Stakers can claim accrued yield at any block without unstaking.
- **Emergency pause.** The owner can halt all state-changing operations via a circuit-breaker flag.

---

## Features

- Register verified carbon credit batches with registry name, serial number, vintage year, and retirement note
- Four time-lock tiers: Bronze (90 days), Silver (180 days), Gold (365 days), Diamond (730 days)
- Continuous on-chain yield accrual computed per block
- Mid-period yield claims without touching the staked principal
- Automatic final yield payout on unstake
- Per-staker statistics: total tonnes staked, total yield claimed, active stake count
- Up to 20 concurrent stakes per address
- Owner-managed STX reward pool with deposit and withdrawal controls
- Protocol-level statistics readable by any caller
- UI-friendly yield estimator and tier info read-only helpers

---

## Lock Tiers

| Tier    | ID | Duration  | Lock Blocks | APY    |
|---------|----|-----------|-------------|--------|
| Bronze  | 1  | 90 days   | 12,960      | 3.00%  |
| Silver  | 2  | 180 days  | 25,920      | 6.00%  |
| Gold    | 3  | 365 days  | 52,560      | 10.00% |
| Diamond | 4  | 730 days  | 105,120     | 18.00% |

Block durations assume 10-minute Stacks blocks (144 blocks per day). Yield rates are fixed at the time of staking and stored in the stake record.

Yield formula:

```
yield = (tonnes * yield_bps * elapsed_blocks) / (52560 * 10000)
```

---

## Contract Reference

### Owner / Admin Functions

---

#### `set-paused`

```clarity
(set-paused (paused bool))
```

Activates or deactivates the emergency circuit breaker. When `paused` is `true`, all public state-changing functions revert with `ERR-CONTRACT-PAUSED`. Read-only functions remain accessible.

| Parameter | Type | Description |
|-----------|------|-------------|
| `paused`  | bool | `true` to pause, `false` to resume |

**Returns:** `(ok true)`  
**Access:** Contract owner only

---

#### `deposit-reward-pool`

```clarity
(deposit-reward-pool (amount uint))
```

Transfers STX from the owner's wallet into the contract's reward pool. This pool is the sole source of yield payments to stakers. The pool must hold sufficient balance before stakers can claim.

| Parameter | Type | Description |
|-----------|------|-------------|
| `amount`  | uint | Amount of STX (in microSTX) to deposit |

**Returns:** `(ok true)`  
**Access:** Contract owner only

---

#### `withdraw-reward-pool`

```clarity
(withdraw-reward-pool (amount uint))
```

Withdraws unused STX from the reward pool back to the owner's address. Cannot withdraw more than the current pool balance.

| Parameter | Type | Description |
|-----------|------|-------------|
| `amount`  | uint | Amount of STX (in microSTX) to withdraw |

**Returns:** `(ok true)`  
**Access:** Contract owner only

---

#### `register-credit`

```clarity
(register-credit
  (registry        (string-ascii 64))
  (serial-number   (string-ascii 128))
  (vintage-year    uint)
  (tonnes          uint)
  (retirement-note (string-ascii 256)))
```

Registers a new verified carbon credit batch. The batch is immediately flagged as `retired: true`. `vintage-year` must be greater than 1990. `tonnes` must be greater than zero. Once registered, the credit ID is auto-incremented and returned.

| Parameter         | Type                  | Description |
|-------------------|-----------------------|-------------|
| `registry`        | string-ascii (64)     | Registry name, e.g. `"Verra VCS"` or `"Gold Standard"` |
| `serial-number`   | string-ascii (128)    | Registry-issued serial or issuance ID |
| `vintage-year`    | uint                  | Year the emission reduction occurred (must be > 1990) |
| `tonnes`          | uint                  | Total CO2e tonnes in this batch |
| `retirement-note` | string-ascii (256)    | Retirement beneficiary, project name, or reason |

**Returns:** `(ok credit-id)` where `credit-id` is the assigned uint identifier  
**Access:** Contract owner only

---

### Staking Functions

---

#### `stake`

```clarity
(stake (credit-id uint) (tonnes uint) (tier uint))
```

Stakes a specified number of tonnes from a registered and retired credit batch under the chosen lock tier. Reserves the tonnes in the credit batch (reduces `remaining`) and creates a stake record with the current block height as the start and the computed unlock height. The yield rate is locked in at staking time.

| Parameter   | Type | Description |
|-------------|------|-------------|
| `credit-id` | uint | ID of the registered carbon credit batch |
| `tonnes`    | uint | Number of CO2e tonnes to stake (must be <= `remaining` in the batch) |
| `tier`      | uint | Lock tier: `1` (Bronze), `2` (Silver), `3` (Gold), `4` (Diamond) |

**Returns:** `(ok stake-id)` where `stake-id` is the assigned uint identifier  
**Access:** Any principal (contract must not be paused; credit must exist and be retired; address must not exceed 20 active stakes)

---

#### `claim-yield`

```clarity
(claim-yield (stake-id uint))
```

Claims all accrued but unclaimed yield for the given stake and transfers it to the staker in STX. The stake remains active; only the `claimed-yield` counter in the stake record is updated. Reverts if no yield has accrued since the last claim or if the reward pool is insufficient.

| Parameter  | Type | Description |
|------------|------|-------------|
| `stake-id` | uint | ID of the active stake to claim yield from |

**Returns:** `(ok claimable)` — the amount of STX transferred  
**Access:** Stake owner only

---

#### `unstake`

```clarity
(unstake (stake-id uint))
```

Releases the staked principal and pays out any remaining unclaimed yield after the lock period has expired. Marks the stake as inactive and returns the tonnes to the credit batch's `remaining` supply. Reverts with `ERR-STILL-LOCKED` if called before the `unlock-height`.

| Parameter  | Type | Description |
|------------|------|-------------|
| `stake-id` | uint | ID of the stake to close |

**Returns:** `(ok { tonnes: uint, final-yield: uint })`  
**Access:** Stake owner only (lock period must have elapsed)

---

### Read-Only Functions

---

#### `get-credit`

```clarity
(get-credit (credit-id uint))
```

Returns the full carbon credit batch record for the given ID, or `none` if it does not exist.

**Returns:** `(optional { registry, serial-number, vintage-year, tonnes, remaining, owner, retired, retirement-note })`

---

#### `get-stake`

```clarity
(get-stake (stake-id uint))
```

Returns the full stake record for the given ID, or `none` if it does not exist.

**Returns:** `(optional { staker, credit-id, tonnes, tier, lock-height, unlock-height, yield-bps, claimed-yield, active })`

---

#### `get-staker-stakes`

```clarity
(get-staker-stakes (staker principal))
```

Returns the list of stake IDs associated with the given principal.

**Returns:** `{ stake-ids: (list 20 uint) }`

---

#### `get-staker-stats`

```clarity
(get-staker-stats (staker principal))
```

Returns aggregate statistics for the given principal.

**Returns:** `{ total-tonnes-staked: uint, total-yield-claimed: uint, active-stake-count: uint }`

---

#### `get-pending-yield`

```clarity
(get-pending-yield (stake-id uint))
```

Computes the unclaimed yield for a stake at the current block height without modifying state. Useful for UI display.

**Returns:** `(ok uint)` — pending yield in microSTX, or `ERR-STAKE-NOT-FOUND`

---

#### `get-protocol-stats`

```clarity
(get-protocol-stats)
```

Returns protocol-level aggregate statistics.

**Returns:**
```
{
  total-staked:        uint,
  total-yield-paid:    uint,
  reward-pool-balance: uint,
  next-credit-id:      uint,
  next-stake-id:       uint,
  paused:              bool
}
```

---

#### `estimate-yield`

```clarity
(estimate-yield (tonnes uint) (tier uint) (blocks uint))
```

Calculates the expected yield for a hypothetical stake over a given number of blocks. Intended for UI previews before committing to a stake.

| Parameter | Type | Description |
|-----------|------|-------------|
| `tonnes`  | uint | Number of CO2e tonnes to simulate |
| `tier`    | uint | Lock tier to use for the yield rate |
| `blocks`  | uint | Number of blocks to project over |

**Returns:** `(ok uint)` — estimated yield in microSTX, or `(err ERR-INVALID-TIER)`

---

#### `get-tier-info`

```clarity
(get-tier-info (tier uint))
```

Returns the lock duration and APY for a given tier ID.

**Returns:** `(ok { tier: uint, lock-blocks: uint, yield-bps: uint })` or `(err ERR-INVALID-TIER)`

---

#### `can-unstake`

```clarity
(can-unstake (stake-id uint))
```

Checks whether a stake is currently eligible for unstaking (active and past its unlock height).

**Returns:** `(ok bool)` or `(err ERR-STAKE-NOT-FOUND)`

---

## Error Codes

| Code | Constant                 | Triggered When |
|------|--------------------------|----------------|
| u100 | `ERR-NOT-OWNER`          | Caller is not the contract owner |
| u101 | `ERR-ALREADY-REGISTERED` | Credit batch already exists (reserved) |
| u102 | `ERR-CREDIT-NOT-FOUND`   | No credit found for the given ID |
| u103 | `ERR-NOT-STAKER`         | Caller does not own the stake |
| u104 | `ERR-ALREADY-STAKED`     | Duplicate stake condition (reserved) |
| u105 | `ERR-STAKE-NOT-FOUND`    | No stake found or stake is inactive |
| u106 | `ERR-STILL-LOCKED`       | Unstake called before unlock height |
| u107 | `ERR-INVALID-TIER`       | Tier ID is not 1, 2, 3, or 4 |
| u108 | `ERR-INVALID-AMOUNT`     | Amount is zero, exceeds available tonnes, or vintage year <= 1990 |
| u109 | `ERR-INSUFFICIENT-REWARD`| Reward pool does not hold enough STX |
| u110 | `ERR-CREDIT-RETIRED`     | Operation disallowed on a retired credit (reserved) |
| u111 | `ERR-CREDIT-NOT-RETIRED` | Attempting to stake a non-retired credit |
| u112 | `ERR-CONTRACT-PAUSED`    | Contract is paused |
| u113 | `ERR-ZERO-YIELD`         | No yield available to claim |

---

## Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for integration tests)
- [Stacks CLI](https://docs.hiro.so/stacks-cli) (optional, for mainnet deployment)
- A funded Stacks wallet for deployment and reward pool seeding

---

## Installation

**1. Install Clarinet**

On macOS via Homebrew:

```bash
brew install clarinet
```

On Linux or Windows (via prebuilt binary), download the latest release from the [Clarinet releases page](https://github.com/hirosystems/clarinet/releases) and add it to your PATH.

Verify the installation:

```bash
clarinet --version
```

**2. Clone the repository**

```bash
git clone https://github.com/your-org/carbonlock.git
cd carbonlock
```

**3. Initialise the Clarinet project (if starting from scratch)**

```bash
clarinet new carbonlock
cd carbonlock
```

Place the contract source at `contracts/carbonlock.clar`.

**4. Validate the contract**

```bash
clarinet check
```

A clean output with no errors confirms the contract syntax and type annotations are valid.

---

## Running Tests

**Start the Clarinet console for interactive exploration:**

```bash
clarinet console
```

Inside the console you can call any public or read-only function directly:

```clarity
(contract-call? .carbonlock get-protocol-stats)

(contract-call? .carbonlock register-credit
  "Verra VCS"
  "VCS-2024-001-XYZ"
  u2022
  u500
  "Retired on behalf of Acme Corp sustainability program")

(contract-call? .carbonlock deposit-reward-pool u10000000)

(contract-call? .carbonlock stake u1 u100 u3)

(contract-call? .carbonlock get-pending-yield u1)

(contract-call? .carbonlock claim-yield u1)
```

**Run the automated test suite:**

```bash
clarinet test
```

Integration tests live in the `tests/` directory and use the Clarinet Deno testing framework.

---

## Deployment

### Testnet (Stacks Testnet)

**1. Configure your deployer account**

Add your testnet private key to `settings/Testnet.toml`:

```toml
[network]
name = "testnet"

[accounts.deployer]
mnemonic = "your twelve word mnemonic phrase here ..."
```

Obtain testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

**2. Deploy the contract**

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

Note the deployed contract address printed to stdout, for example:
`ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM.carbonlock`

**3. Seed the reward pool**

Using the Clarinet console pointed at testnet, or via the Stacks Explorer sandbox, call:

```clarity
(contract-call? 'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM.carbonlock
  deposit-reward-pool u50000000)
```

Replace the address with your actual deployed contract address. The amount is in microSTX (1 STX = 1,000,000 microSTX).

### Mainnet

**1. Configure your mainnet deployer account**

```toml
[network]
name = "mainnet"

[accounts.deployer]
mnemonic = "your mainnet mnemonic ..."
```

Ensure the account holds enough STX to cover deployment fees and the initial reward pool.

**2. Generate and review the deployment plan**

```bash
clarinet deployments generate --mainnet
```

Review the generated plan in `deployments/` before applying.

**3. Deploy**

```bash
clarinet deployments apply --mainnet
```

**4. Register your first credit batch**

```clarity
(contract-call? 'SP<YOUR-ADDRESS>.carbonlock
  register-credit
  "Verra VCS"
  "VCS-2023-00123"
  u2023
  u1000
  "Retired on behalf of <beneficiary>. Project: <project name>.")
```

**5. Seed the reward pool**

```clarity
(contract-call? 'SP<YOUR-ADDRESS>.carbonlock
  deposit-reward-pool u100000000)
```

---

## Protocol Architecture

```
Owner
  |
  |-- register-credit()      Adds a retired credit batch (tonnes available to stake)
  |-- deposit-reward-pool()  Funds the STX pool that pays staker yield
  |-- withdraw-reward-pool() Reclaims unallocated STX from the pool
  |-- set-paused()           Emergency circuit breaker
  |
Staker
  |
  |-- stake(credit-id, tonnes, tier)
  |     Reserves tonnes from a credit batch; creates a time-locked stake record.
  |     Yield rate is fixed at the chosen tier's BPS.
  |
  |-- claim-yield(stake-id)
  |     Transfers accrued STX yield to the staker without unstaking.
  |
  |-- unstake(stake-id)
        Closes the stake after the lock period; pays out remaining yield
        and restores tonnes to the credit batch's available supply.

Data Maps
  carbon-credits  { credit-id }  -> batch metadata + remaining tonnes
  stakes          { stake-id }   -> stake record per position
  staker-stakes   { staker }     -> list of stake IDs (max 20)
  staker-stats    { staker }     -> aggregate lifetime statistics
```

---

## Security Considerations

- **Owner key security.** The contract owner controls credit registration and the reward pool. Compromise of the owner key allows pool drainage. Use a hardware wallet or multi-sig scheme for the deployer account on mainnet.
- **Reward pool solvency.** Yield claims and unstakes will revert if the pool balance is insufficient. Monitor the pool balance and top it up before it approaches zero, especially ahead of large unlock events.
- **No oracle dependency.** Yield is computed from block height progression only. There is no price feed or external dependency that could be manipulated.
- **Retirement integrity.** The `retired` flag is set at registration and never modified by any function. Staking, claiming, and unstaking operations all assert `retired: true`, so a credit that was not retired at registration can never be staked.
- **Stake list cap.** Each address is limited to 20 simultaneous stakes (`MAX-STAKES-PER-USER`). Attempting to exceed this limit reverts with `ERR-INVALID-AMOUNT`.
- **Integer precision.** Yield is computed with integer division. Small stakes over short periods may accrue zero yield due to truncation. This is expected behaviour — yield accumulates more meaningfully over longer durations.
- **Block time assumption.** Lock durations are expressed in Stacks block heights assuming 10-minute blocks (144 per day). Network-level changes to block times would affect real-world lock durations but not the on-chain block-height logic.

---

## License

MIT License. See `LICENSE` for details.