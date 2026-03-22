# FXVault

Currency exchange escrow on Stacks — atomic two-sided settlement ensuring neither party in a forex trade walks away empty-handed. Both sides deposit before any funds move.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Architecture](#architecture)
  - [Deal State Machine](#deal-state-machine)
  - [Data Structures](#data-structures)
- [Contract Functions](#contract-functions)
  - [Public Functions](#public-functions)
  - [Read-Only Functions](#read-only-functions)
  - [Admin Functions](#admin-functions)
- [Error Codes](#error-codes)
- [Protocol Fee](#protocol-fee)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

FXVault is a Clarity smart contract deployed on the Stacks blockchain that acts as a trustless escrow for bilateral foreign exchange trades. A trade involves two legs:

- **Leg A (initiator):** Deposits STX and expects a SIP-010 fungible token in return.
- **Leg B (counterparty):** Deposits a SIP-010 fungible token and expects STX in return.

Settlement is atomic: either both transfers complete or neither does. No party can withdraw until both sides have deposited. If a deal expires before settlement, each side is fully refunded.

---

## Features

- **Atomic two-sided settlement.** STX and the SIP-010 token are swapped in a single transaction once both legs are locked in escrow.
- **Open or restricted deals.** An initiator can leave a deal open to any taker, or specify a single permitted counterparty.
- **Expiry-based safety net.** Every deal carries an expiry block height. Unmatched or matched-but-unsettled deals can be cancelled and fully refunded once the deadline passes.
- **SIP-010 token agnostic.** Any SIP-010-compliant fungible token can be traded without redeploying the contract.
- **Configurable protocol fee.** A basis-point fee is deducted from the STX leg at settlement. The rate and recipient are updatable by the contract owner, with a hard cap at 5%.
- **Emergency pause.** The contract owner can halt all state-changing operations without affecting settled or already-cancelled deals.
- **Checks-effects-interactions pattern.** Deal state is written to storage before any token transfer occurs, preventing reentrancy.
- **On-chain event log.** Every lifecycle transition emits a structured `print` event for easy off-chain indexing.

---

## Architecture

### Deal State Machine

```
create-deal
     |
     v
  STATE-OPEN (u1)
  [initiator STX deposited; awaiting counterparty FT]
     |
     | match-deal
     v
STATE-MATCHED (u2)
  [both legs in escrow; awaiting settlement or expiry]
     |
     |--- settle-deal -----> STATE-SETTLED   (u3)
     |
     '--- cancel-matched-deal (post-expiry) -> STATE-CANCELLED (u4)

  STATE-OPEN
     |
     '--- cancel-open-deal (initiator or post-expiry) -> STATE-CANCELLED (u4)
```

### Data Structures

**deals map**

| Field | Type | Description |
|---|---|---|
| initiator | principal | Address that created the deal and deposited STX |
| counterparty | (optional principal) | Taker; none until matched, or pre-restricted by initiator |
| stx-amount | uint | microSTX offered by the initiator |
| stx-deposited | bool | True once initiator's STX is held in escrow |
| ft-contract | principal | SIP-010 contract address for the desired token |
| ft-amount | uint | Token units required from the counterparty |
| ft-deposited | bool | True once counterparty's tokens are held in escrow |
| state | uint | Current state (1 Open, 2 Matched, 3 Settled, 4 Cancelled) |
| created-at-block | uint | Stacks block height at creation |
| expiry-block | uint | Block height after which the deal may be cancelled |
| memo | (string-ascii 64) | Off-chain label, e.g. "STX/USDA 2026-03-22" |

**escrowed-ft map**

Tracks the FT units held in escrow for a given deal. Deleted when the deal is settled or cancelled.

| Field | Type | Description |
|---|---|---|
| deal-id | uint | Deal identifier (key) |
| amount | uint | Token units currently held in escrow |

---

## Contract Functions

### Public Functions

---

#### `create-deal`

Initiator creates a new deal and deposits the STX leg into escrow.

```clarity
(define-public (create-deal
    (stx-amount       uint)
    (ft-contract      principal)
    (ft-amount        uint)
    (counterparty-opt (optional principal))
    (expiry-blocks    uint)
    (memo             (string-ascii 64))
  ) (response uint uint))
```

| Parameter | Type | Description |
|---|---|---|
| stx-amount | uint | microSTX the initiator is offering; must be greater than zero |
| ft-contract | principal | Contract address of the SIP-010 token the initiator wants |
| ft-amount | uint | Token units required from the counterparty; must be greater than zero |
| counterparty-opt | (optional principal) | Pass `(some <principal>)` to restrict to one taker, or `none` for open |
| expiry-blocks | uint | Number of blocks from now until the deal expires; must be greater than zero |
| memo | (string-ascii 64) | Short ASCII label for off-chain reference |

**Returns:** `(ok deal-id)` on success.

**Preconditions:**
- Contract must not be paused.
- `stx-amount` and `ft-amount` must each be greater than zero.
- `expiry-blocks` must be greater than zero.
- If `counterparty-opt` is `(some cp)`, `cp` must differ from the caller.

**Side effects:**
- Transfers `stx-amount` microSTX from caller to contract escrow.
- Writes a new entry to the `deals` map.
- Increments the global deal-id counter.
- Emits a `deal-created` event.

---

#### `match-deal`

Counterparty deposits the FT leg, locking both sides and advancing the deal to `STATE-MATCHED`.

```clarity
(define-public (match-deal
    (deal-id  uint)
    (ft-token <sip010-ft-trait>)
  ) (response uint uint))
```

| Parameter | Type | Description |
|---|---|---|
| deal-id | uint | Identifier of the open deal to fill |
| ft-token | trait reference | Reference to the SIP-010 contract — must match the deal's recorded `ft-contract` |

**Returns:** `(ok deal-id)` on success.

**Preconditions:**
- Contract must not be paused.
- Deal must exist and be in `STATE-OPEN`.
- Current block height must be less than `expiry-block`.
- If the deal has a restricted counterparty, caller must match.
- Caller must not be the initiator.
- `(contract-of ft-token)` must equal the deal's `ft-contract`.

**Side effects:**
- Transfers `ft-amount` tokens from caller to contract escrow.
- Updates the `escrowed-ft` map.
- Updates the `deals` map: pins the counterparty and sets state to `STATE-MATCHED`.
- Emits a `deal-matched` event.

---

#### `settle-deal`

Atomically swaps both legs. Either the initiator or the counterparty may call this once the deal is in `STATE-MATCHED`.

```clarity
(define-public (settle-deal
    (deal-id  uint)
    (ft-token <sip010-ft-trait>)
  ) (response bool uint))
```

| Parameter | Type | Description |
|---|---|---|
| deal-id | uint | Identifier of the matched deal to settle |
| ft-token | trait reference | Reference to the SIP-010 contract — must match the deal's `ft-contract` |

**Returns:** `(ok true)` on success.

**Settlement flow (in order):**
1. Net STX (`stx-amount` minus protocol fee) transferred to counterparty.
2. Protocol fee in STX transferred to the fee recipient (skipped if fee is zero).
3. Full FT amount transferred to initiator.

**Preconditions:**
- Contract must not be paused.
- Caller must be either the initiator or the counterparty.
- Deal must be in `STATE-MATCHED`.
- `(contract-of ft-token)` must equal the deal's `ft-contract`.

**Side effects:**
- Marks deal as `STATE-SETTLED` before any transfers (CEI pattern).
- Executes three token transfers as listed above.
- Deletes the `escrowed-ft` entry.
- Accumulates the fee in `total-fees-stx`.
- Emits a `deal-settled` event.

---

#### `cancel-open-deal`

Cancels a deal that is in `STATE-OPEN` (only the STX leg has been deposited) and refunds STX to the initiator.

```clarity
(define-public (cancel-open-deal (deal-id uint)) (response bool uint))
```

| Parameter | Type | Description |
|---|---|---|
| deal-id | uint | Identifier of the open deal to cancel |

**Returns:** `(ok true)` on success.

**Authorization rules:**
- The initiator may cancel at any time while the deal is open.
- Any caller may cancel on behalf of the initiator once `stacks-block-height >= expiry-block`, allowing permissionless reclamation.

**Side effects:**
- Marks deal as `STATE-CANCELLED`.
- Refunds `stx-amount` microSTX to the initiator.
- Emits a `deal-cancelled` event.

---

#### `cancel-matched-deal`

Cancels a deal that is in `STATE-MATCHED` after it has expired. Refunds STX to the initiator and FT to the counterparty.

```clarity
(define-public (cancel-matched-deal
    (deal-id  uint)
    (ft-token <sip010-ft-trait>)
  ) (response bool uint))
```

| Parameter | Type | Description |
|---|---|---|
| deal-id | uint | Identifier of the matched deal to cancel |
| ft-token | trait reference | Reference to the SIP-010 contract — must match the deal's `ft-contract` |

**Returns:** `(ok true)` on success.

**Preconditions:**
- Deal must be in `STATE-MATCHED`.
- `stacks-block-height >= expiry-block` (deal must have expired).
- `(contract-of ft-token)` must equal the deal's `ft-contract`.
- Any caller may invoke this function once the above conditions are met.

**Side effects:**
- Marks deal as `STATE-CANCELLED`.
- Refunds `stx-amount` microSTX to the initiator.
- Refunds `ft-amount` tokens to the counterparty.
- Deletes the `escrowed-ft` entry.
- Emits a `deal-cancelled-matched` event.

---

### Read-Only Functions

| Function | Parameters | Returns | Description |
|---|---|---|---|
| `get-deal` | `deal-id uint` | `(optional deal-tuple)` | Returns the full deal record or `none` if not found |
| `get-escrowed-ft-amount` | `deal-id uint` | `{ amount: uint }` | Returns the FT units held in escrow for a deal; defaults to `{ amount: u0 }` |
| `get-next-deal-id` | — | `uint` | Returns the next deal identifier that will be assigned |
| `get-fee-bps` | — | `uint` | Returns the current protocol fee in basis points |
| `get-fee-recipient` | — | `principal` | Returns the address receiving protocol fees |
| `get-total-fees-stx` | — | `uint` | Returns cumulative STX fees collected since deployment |
| `is-paused` | — | `bool` | Returns `true` when the contract is paused |
| `compute-fee` | `amount uint` | `uint` | Returns the protocol fee for a given STX amount |
| `deal-is-expired` | `deal-id uint` | `bool` | Returns `true` if the deal's expiry block has been reached |

---

### Admin Functions

These functions are restricted to `CONTRACT-OWNER`.

---

#### `set-fee-bps`

Updates the protocol fee rate.

```clarity
(define-public (set-fee-bps (new-fee uint)) (response bool uint))
```

| Parameter | Type | Description |
|---|---|---|
| new-fee | uint | New fee in basis points; hard cap is 500 (5%) |

**Returns:** `(ok true)` on success. Reverts with `ERR-INVALID-AMOUNT` if `new-fee > 500`.

---

#### `set-fee-recipient`

Updates the address that receives protocol fees.

```clarity
(define-public (set-fee-recipient (new-recipient principal)) (response bool uint))
```

| Parameter | Type | Description |
|---|---|---|
| new-recipient | principal | Address that will receive future fee transfers |

**Returns:** `(ok true)` on success.

---

#### `set-paused`

Pauses or unpauses the contract. When paused, `create-deal`, `match-deal`, `settle-deal`, `cancel-open-deal`, and `cancel-matched-deal` all revert with `ERR-PAUSED`.

```clarity
(define-public (set-paused (paused-flag bool)) (response bool uint))
```

| Parameter | Type | Description |
|---|---|---|
| paused-flag | bool | `true` to pause, `false` to unpause |

**Returns:** `(ok true)` on success.

---

## Error Codes

| Constant | Code | Description |
|---|---|---|
| ERR-NOT-AUTHORIZED | u100 | Caller is not permitted to perform this action |
| ERR-DEAL-NOT-FOUND | u101 | No deal exists with the given identifier |
| ERR-DEAL-ALREADY-EXISTS | u102 | Reserved; deal identifier collision guard |
| ERR-INVALID-AMOUNT | u103 | A numeric parameter is out of the accepted range |
| ERR-INVALID-STATE | u104 | Deal is not in the required state for this operation |
| ERR-WRONG-PARTY | u105 | Caller is not one of the authorised parties for this deal |
| ERR-DEPOSIT-MISMATCH | u106 | Supplied FT contract does not match the deal's recorded address |
| ERR-DEAL-EXPIRED | u107 | Deal has passed its expiry block and can no longer be matched or settled |
| ERR-DEAL-NOT-EXPIRED | u108 | Operation requires the deal to have expired, but it has not |
| ERR-SAME-PARTY | u109 | Initiator and counterparty must be different principals |
| ERR-FEE-TRANSFER-FAILED | u110 | Protocol fee STX transfer failed |
| ERR-TRANSFER-FAILED | u111 | A token transfer failed |
| ERR-ZERO-AMOUNT | u112 | A required amount was zero |
| ERR-PAUSED | u113 | Contract is currently paused |

---

## Protocol Fee

The fee is charged only on the STX leg at settlement time.

```
fee = floor(stx-amount * fee-bps / 10000)
net-stx-to-counterparty = stx-amount - fee
```

**Defaults:**
- Rate: `30` basis points (0.30%)
- Hard cap: `500` basis points (5.00%)
- Recipient: contract deployer address

The fee is zero when `fee-bps` is set to `0`. In that case the fee transfer is skipped entirely to conserve gas.

To calculate the expected fee before submitting a transaction, call:

```clarity
(contract-call? .fxvault compute-fee u1000000)
```

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for Vitest-based unit tests)
- [Stacks CLI](https://docs.hiro.so/stacks-cli) (for mainnet/testnet deployment)

### Clone and initialise

```bash
git clone https://github.com/your-org/fxvault.git
cd fxvault
clarinet check
```

`clarinet check` parses and type-checks all Clarity files without deploying anything. A clean output means the contract compiled successfully.

### Project layout

```
fxvault/
  contracts/
    fxvault.clar          # Main contract
  tests/
    fxvault.test.ts       # Vitest unit tests
  Clarinet.toml           # Project manifest
  settings/
    Devnet.toml
    Testnet.toml
    Mainnet.toml
```

---

## Running Tests

```bash
# Run all tests
clarinet test

# Run with coverage report
clarinet test --coverage

# Run a specific test file
clarinet test tests/fxvault.test.ts
```

Simnet tests use Clarinet's built-in simulated chain, so no external network connection is required.

---

## Deployment

### Local devnet

```bash
clarinet integrate
```

This starts a local Stacks node with Bitcoin regtest, deploys all contracts listed in `Clarinet.toml`, and opens the Clarinet console.

### Testnet

1. Fund your deployer wallet with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Verify your deployer address is set in `settings/Testnet.toml`:

   ```toml
   [accounts.deployer]
   mnemonic = "your deployer mnemonic here"
   ```

3. Deploy:

   ```bash
   clarinet deployments apply --testnet
   ```

4. Confirm the transaction on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet

1. Verify your deployer address and confirm you hold sufficient STX for the deployment fee.

2. Generate the deployment plan:

   ```bash
   clarinet deployments generate --mainnet
   ```

   Review the generated plan file under `deployments/` before proceeding.

3. Apply the deployment:

   ```bash
   clarinet deployments apply --mainnet
   ```

4. Confirm the transaction on the [Stacks Explorer](https://explorer.hiro.so/).

### Post-deployment checklist

- Verify `get-fee-bps` returns the expected default (`u30`).
- Verify `get-fee-recipient` returns the deployer address.
- Verify `is-paused` returns `false`.
- Call `create-deal` on testnet with a small amount and run through the full lifecycle (create → match → settle) before mainnet use.
- Optionally call `set-fee-recipient` to redirect fees to a multisig or treasury address.

---

## Security Considerations

**Checks-effects-interactions.** Deal state is updated in storage before any STX or FT transfer is executed in both `settle-deal`, `cancel-open-deal`, and `cancel-matched-deal`. This removes reentrancy vectors.

**FT contract verification.** Both `match-deal` and `settle-deal` assert that `(contract-of ft-token)` matches the principal recorded in the deal at creation time. This prevents a malicious caller from substituting a different token contract.

**Counterparty pinning.** Once a deal is matched, the counterparty is written to storage. Subsequent calls to `settle-deal` cannot redirect funds by passing a different caller identity.

**No contract upgrade mechanism.** FXVault is non-upgradeable by design. The deployer cannot modify business logic after deployment. Admin controls are limited to fee rate, fee recipient, and pause state.

**Fee hard cap.** `set-fee-bps` enforces `new-fee <= 500` at the contract level, preventing the owner from extracting more than 5% of any trade's STX leg.

**Expiry-based reclamation.** Funds can never be permanently locked. Both open and matched deals become cancellable by any caller once the expiry block is reached, ensuring liveness even if both original parties become inactive.

**Integer arithmetic.** Clarity uses unsigned 128-bit integers with no overflow risk for values within the u128 range. The fee computation uses integer floor division; the rounding difference (at most 1 microSTX) is absorbed by the counterparty receiving the larger net amount.

---

## License

This project is released under the MIT License. See `LICENSE` for details.