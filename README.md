# Merger

A Clarity smart contract implementing a full-featured M&A transaction escrow on the Stacks blockchain. Merger handles multi-tranche holdbacks, milestone-gated earnouts, and rep-and-warranty claim adjudication for corporate acquisitions — replacing traditional escrow intermediaries with on-chain, auditable logic.

---

## Table of Contents

- [Overview](#overview)
- [Roles](#roles)
- [Features](#features)
- [Tranche Types](#tranche-types)
- [Contract Architecture](#contract-architecture)
- [Public Functions](#public-functions)
- [Read-Only Functions](#read-only-functions)
- [Error Reference](#error-reference)
- [Constants and Limits](#constants-and-limits)
- [Installation](#installation)
- [Deployment](#deployment)
- [Transaction Flow](#transaction-flow)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

Merger encodes the financial mechanics of a corporate acquisition into a trustless escrow contract. The purchase price is divided into named tranches — closing payments, time-locked holdbacks, milestone-gated earnouts, and rep-and-warranty reserves — each with its own release condition. Disputes are adjudicated by a designated neutral arbitrator without requiring off-chain coordination for fund movements.

All funds are held in STX (microSTX denomination) and transferred atomically. Every state transition is recorded on-chain with the block height at which it occurred.

---

## Roles

| Role | Description |
|---|---|
| `contract-owner` | The deploying address. Acts as the escrow agent: initialises the deal, registers tranches and milestones, attests to earnout achievement, and triggers administrative releases. |
| `buyer` | The acquiring party. Funds the escrow, files rep-and-warranty indemnity claims, and may reclaim unspent funds after the deal deadline. |
| `seller` | The target company or selling party. Receives released tranche payments and may trigger earnout releases once the linked milestone is attested. |
| `arbitrator` | A neutral third party. Resolves and awards rep-and-warranty claims, and may reject claims alongside the owner. |

---

## Features

- **Multi-tranche payment structure** — up to 20 named tranches covering four economic categories: closing payments, time-locked holdbacks, milestone-gated earnouts, and rep-and-warranty reserves.
- **Time-locked holdbacks** — holdback tranches enforce a minimum block-height before the owner may release funds, providing a survival period for post-closing indemnities.
- **Earnout milestones** — each earnout tranche is gated behind a milestone that must be owner-attested on-chain. Once attested, either the owner or seller may trigger the release.
- **Rep-and-warranty claim lifecycle** — the buyer may file indemnity claims up to 50 in total. Filed claims immediately lock the asserted amount from the available balance. The arbitrator adjudicates each claim and awards a partial or full amount to the buyer, with any remainder returned to the available pool for seller disbursement.
- **Two-step earnout flow** — milestone attestation and earnout release are separate transactions, creating an auditable record of when achievement was confirmed versus when funds moved.
- **Buyer deadline protection** — if the deal deadline (measured in Stacks block height) passes without the deal being closed, the buyer may reclaim all remaining available balance autonomously.
- **Owner emergency drain** — a safety valve allowing the owner to return all remaining available balance to the buyer after the deadline, covering edge cases where the buyer cannot self-execute.
- **Balance accounting** — the contract maintains three concurrent balance buckets (available, R&W locked, and net released) with a read-only summary view.
- **Fully auditable** — every release, attestation, claim filing, and resolution records the current block height, enabling off-chain reconstruction of the complete deal timeline.

---

## Tranche Types

| Constant | Value | Description |
|---|---|---|
| `TRANCHE-TYPE-CLOSING` | `u1` | Released immediately after funding at the owner's discretion. Represents the closing consideration. |
| `TRANCHE-TYPE-HOLDBACK` | `u2` | Time-locked. Cannot be released until `stacks-block-height >= release-block`. Provides a survival window for claims. |
| `TRANCHE-TYPE-EARNOUT` | `u3` | Milestone-gated. Released only after the linked milestone has been owner-attested. |
| `TRANCHE-TYPE-RW-RESERVE` | `u4` | Released only when `rw-locked-amount == 0`, meaning all rep-and-warranty claims have been fully adjudicated. |

---

## Contract Architecture

```
set-deal-params          (owner)
        |
add-tranche / add-milestone   (owner, pre-funding)
        |
fund-escrow              (buyer)
        |
   +-----------+-----------+-----------+
   |           |           |           |
release-   attest-     file-rw-    buyer-
tranche    milestone   claim       reclaim
(owner)    (owner)     (buyer)     (buyer,
   |           |           |        post-deadline)
   |       release-    resolve- /
   |       earnout     reject-
   |    (owner/seller) rw-claim
   |                  (arbitrator/owner)
   |                       |
release-rw-reserve     close-deal
   (owner)               (owner)
```

---

## Public Functions

### Initialisation

#### `set-deal-params`

Initialises the deal with the core participants and deadline. Must be called exactly once by the contract owner before any tranche or milestone registration.

| Parameter | Type | Description |
|---|---|---|
| `buyer` | `principal` | Address of the acquiring party. Must differ from `seller`. |
| `seller` | `principal` | Address of the selling party. |
| `arbitrator` | `principal` | Address of the neutral dispute resolver. |
| `deadline` | `uint` | Block height after which the buyer may reclaim funds. Must be greater than the current block height. |

Returns: `(ok true)`

---

### Tranche Registration

#### `add-tranche`

Registers a payment tranche. Must be called before `fund-escrow`. Up to 20 tranches may be registered.

| Parameter | Type | Description |
|---|---|---|
| `tranche-type` | `uint` | One of the four `TRANCHE-TYPE-*` constants. |
| `amount` | `uint` | Amount in microSTX. Must be greater than zero. |
| `release-block` | `uint` | For `HOLDBACK` tranches: the minimum block height before release. Set to `u0` for other types. |
| `milestone-id` | `uint` | For `EARNOUT` tranches: the ID of the linked milestone. Set to `u999` (the `NO-MILESTONE` sentinel) for other types. |

Returns: `(ok <tranche-id>)` — the zero-indexed ID assigned to the new tranche.

---

### Milestone Registration

#### `add-milestone`

Registers an earnout milestone linked to a specific earnout tranche. Must be called before `fund-escrow`. Up to 20 milestones may be registered. The referenced `tranche-id` must already exist.

| Parameter | Type | Description |
|---|---|---|
| `description` | `(string-ascii 256)` | Human-readable description of the achievement criterion. |
| `tranche-id` | `uint` | ID of the earnout tranche unlocked upon attestation. |

Returns: `(ok <milestone-id>)` — the zero-indexed ID assigned to the new milestone.

---

### Funding

#### `fund-escrow`

Called by the buyer to transfer STX into the contract. Activates the escrow and enables all subsequent release and claim functions. May only be called once.

| Parameter | Type | Description |
|---|---|---|
| `amount` | `uint` | Total amount in microSTX to lock into escrow. |

Returns: `(ok true)`

Note: The contract does not enforce that `amount` equals the sum of all registered tranche amounts. It is the owner's responsibility to ensure the funded amount matches the deal structure before calling `fund-escrow`.

---

### Closing and Holdback Release

#### `release-tranche`

Releases a `CLOSING` or `HOLDBACK` tranche to the seller. For holdback tranches, `stacks-block-height` must be greater than or equal to the tranche's `release-block`. Callable only by the owner.

| Parameter | Type | Description |
|---|---|---|
| `tranche-id` | `uint` | ID of the tranche to release. |

Returns: `(ok true)`

---

### Earnout Flows

#### `attest-milestone`

Records on-chain that an earnout milestone has been achieved. Does not move funds. Callable only by the owner. Records the attesting principal and block height.

| Parameter | Type | Description |
|---|---|---|
| `milestone-id` | `uint` | ID of the milestone to attest. |

Returns: `(ok true)`

---

#### `release-earnout`

Releases an earnout tranche to the seller after its linked milestone has been attested. Callable by either the owner or the seller, allowing the seller to self-execute once attestation is confirmed.

| Parameter | Type | Description |
|---|---|---|
| `tranche-id` | `uint` | ID of the earnout tranche to release. |

Returns: `(ok true)`

---

### Rep-and-Warranty Claims

#### `file-rw-claim`

Files an indemnity claim against the escrow. The full `amount-claimed` is immediately moved from `available-balance` into `rw-locked-amount`, preventing it from being disbursed to the seller while the claim is open. Callable only by the buyer. Up to 50 claims may be filed.

| Parameter | Type | Description |
|---|---|---|
| `amount-claimed` | `uint` | Amount in microSTX asserted as damages. Must not exceed `available-balance`. |
| `description` | `(string-ascii 512)` | Description of the indemnity basis. |

Returns: `(ok <claim-id>)` — the zero-indexed ID assigned to the new claim.

---

#### `resolve-rw-claim`

Adjudicates a pending claim. The arbitrator specifies how much of the claimed amount is awarded to the buyer; the remainder is returned to the available balance for eventual seller disbursement. Callable only by the arbitrator.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | ID of the claim to resolve. |
| `awarded-amount` | `uint` | Amount in microSTX awarded to the buyer. Must not exceed `amount-claimed`. |

Returns: `(ok true)`

---

#### `reject-rw-claim`

Rejects a pending claim in full. The entire `amount-claimed` is returned to the available balance. Callable by the owner or the arbitrator.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | ID of the claim to reject. |

Returns: `(ok true)`

---

### Rep-and-Warranty Reserve Release

#### `release-rw-reserve`

Releases an `RW-RESERVE` tranche to the seller. Requires that all R&W claims have been fully adjudicated (`rw-locked-amount == 0`). Callable only by the owner.

| Parameter | Type | Description |
|---|---|---|
| `tranche-id` | `uint` | ID of the RW-reserve tranche to release. |

Returns: `(ok true)`

---

### Deal Finalisation

#### `close-deal`

Administratively marks the deal as closed. Requires that no R&W claims remain locked. Once closed, all release and claim functions are disabled. Callable only by the owner.

Parameters: none

Returns: `(ok true)`

---

### Buyer Protections

#### `buyer-reclaim`

Allows the buyer to reclaim the full remaining available balance after the deal deadline has passed and the deal has not been closed. Protects the buyer in failed or abandoned transactions.

Parameters: none

Returns: `(ok <amount-reclaimed>)` — the amount of microSTX returned to the buyer.

---

#### `emergency-drain`

Allows the owner to return the full remaining available balance to the buyer after the deadline. Serves as a safety valve when the buyer is unable to self-execute `buyer-reclaim`.

Parameters: none

Returns: `(ok <amount-drained>)` — the amount of microSTX transferred to the buyer.

---

## Read-Only Functions

### `get-deal-info`

Returns a complete snapshot of the deal state including initialization status, funding status, closure status, participant addresses, balance buckets, deadline, counters, and current block height.

### `get-tranche`

Returns the full tranche record for the given ID, or `none` if not found.

| Parameter | Type | Description |
|---|---|---|
| `tranche-id` | `uint` | ID of the tranche. |

### `get-milestone`

Returns the full milestone record for the given ID, or `none` if not found.

| Parameter | Type | Description |
|---|---|---|
| `milestone-id` | `uint` | ID of the milestone. |

### `get-rw-claim`

Returns the full claim record for the given ID, or `none` if not found.

| Parameter | Type | Description |
|---|---|---|
| `claim-id` | `uint` | ID of the claim. |

### `get-contract-stx-balance`

Returns the raw STX balance held by the contract address. Useful for reconciliation against the computed `available-balance + rw-locked-amount`.

### `is-holdback-unlocked`

Returns `(ok true)` if the given tranche is a holdback type, has not yet been released, and the current block height is at or beyond its `release-block`.

| Parameter | Type | Description |
|---|---|---|
| `tranche-id` | `uint` | ID of the tranche to check. |

### `all-claims-settled`

Returns `(ok true)` when `rw-locked-amount` is zero, indicating that all filed rep-and-warranty claims have been adjudicated.

### `get-balance-summary`

Returns a structured summary of the escrow balance split:

| Field | Description |
|---|---|
| `total-escrowed` | Total amount funded into the contract. |
| `available` | Current available balance not locked or released. |
| `rw-locked` | Amount locked by pending R&W claims. |
| `net-released` | Computed amount already paid out: `total - available - rw-locked`. |

---

## Error Reference

| Constant | Code | Description |
|---|---|---|
| `ERR-NOT-OWNER` | `u100` | Caller is not the contract owner. |
| `ERR-NOT-BUYER` | `u101` | Caller is not the registered buyer. |
| `ERR-NOT-SELLER` | `u102` | Caller is not the registered seller. |
| `ERR-NOT-ARBITRATOR` | `u103` | Caller is not the registered arbitrator. |
| `ERR-NOT-AUTHORIZED` | `u104` | Caller does not have permission for this action. |
| `ERR-ALREADY-INIT` | `u105` | Deal has already been initialised. |
| `ERR-NOT-INIT` | `u106` | Deal has not been initialised yet. |
| `ERR-ALREADY-FUNDED` | `u107` | Escrow has already been funded. |
| `ERR-NOT-FUNDED` | `u108` | Escrow has not been funded yet. |
| `ERR-INSUFFICIENT-FUNDS` | `u109` | Available balance is lower than the requested amount. |
| `ERR-INVALID-PARAM` | `u110` | One or more parameters failed validation. |
| `ERR-TRANCHE-NOT-FOUND` | `u111` | No tranche exists with the given ID. |
| `ERR-TRANCHE-RELEASED` | `u112` | Tranche has already been released. |
| `ERR-TRANCHE-LOCKED` | `u113` | Tranche release conditions are not yet satisfied. |
| `ERR-MILESTONE-NOT-FOUND` | `u114` | No milestone exists with the given ID. |
| `ERR-MILESTONE-DONE` | `u115` | Milestone has already been attested. |
| `ERR-CLAIM-NOT-FOUND` | `u116` | No claim exists with the given ID. |
| `ERR-CLAIM-RESOLVED` | `u117` | Claim is no longer in a pending state. |
| `ERR-MAX-TRANCHES` | `u118` | Maximum of 20 tranches already registered. |
| `ERR-MAX-MILESTONES` | `u119` | Maximum of 20 milestones already registered. |
| `ERR-MAX-CLAIMS` | `u120` | Maximum of 50 claims already filed. |
| `ERR-DEADLINE-NOT-PASSED` | `u121` | Current block height is before the deal deadline. |
| `ERR-DEAL-CLOSED` | `u122` | Deal has been administratively closed. |
| `ERR-DEAL-NOT-CLOSED` | `u123` | Deal has not been closed (used in `buyer-reclaim` guard). |
| `ERR-ZERO-AMOUNT` | `u124` | Amount must be greater than zero. |

---

## Constants and Limits

| Constant | Value | Description |
|---|---|---|
| `MAX-TRANCHES` | `u20` | Maximum number of tranches per deal. |
| `MAX-MILESTONES` | `u20` | Maximum number of earnout milestones per deal. |
| `MAX-CLAIMS` | `u50` | Maximum number of R&W claims per deal. |
| `NO-MILESTONE` | `u999` | Sentinel value indicating a tranche has no linked milestone. |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for integration tests)
- [Stacks CLI](https://github.com/hirosystems/stacks.js) (optional, for manual deployment)

### Install Clarinet

On macOS via Homebrew:

```
brew install clarinet
```

On Linux or Windows via the installer script:

```
curl --proto '=https' --tlsv1.2 -sSf https://sh.clarinet.dev | sh
```

Verify the installation:

```
clarinet --version
```

### Clone and Set Up the Project

```
git clone <repository-url>
cd merger
clarinet check
```

`clarinet check` parses and type-checks all Clarity contracts in the project. No output means the contract is valid.

### Run Tests

```
clarinet test
```

To run a specific test file:

```
clarinet test tests/merger_test.ts
```

### Launch the REPL

```
clarinet console
```

Within the REPL you can call any public or read-only function interactively using the simulated chain state.

---

## Deployment

### Local Development (Devnet)

Start a local Stacks devnet with Clarinet:

```
clarinet devnet start
```

This spins up a local Bitcoin node, a Stacks node, and the Stacks API server. Contract deployment is automatic based on the project manifest.

### Testnet Deployment

1. Ensure your deploying wallet has sufficient testnet STX. Request tokens from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Configure your deployment plan in `deployments/testnet.plan.yaml` if not already present:

```yaml
id: 0
name: testnet
network: testnet
stacks-node: "https://api.testnet.hiro.so"
bitcoin-node: "http://blockstack:blockstacksystem@bitcoind.testnet.stacks.co:18332"
plan:
  batches:
    - id: 0
      transactions:
        - contract-publish:
            contract-name: Merger
            expected-sender: <your-deployer-address>
            cost: 10000
            path: contracts/Merger.clar
```

3. Deploy using Clarinet:

```
clarinet deployments apply --devnet
```

For testnet:

```
clarinet deployments apply --testnet --secret-key <your-private-key>
```

### Mainnet Deployment

Mainnet deployment requires a funded wallet and is irreversible. Review all parameters carefully before proceeding.

1. Build the deployment plan:

```
clarinet deployments generate --mainnet
```

2. Apply the deployment:

```
clarinet deployments apply --mainnet --secret-key <your-private-key>
```

3. Confirm the contract address in the [Hiro Explorer](https://explorer.hiro.so).

---

## Transaction Flow

The following sequence describes a complete deal lifecycle:

**Step 1 — Initialise**

The contract owner calls `set-deal-params` with the buyer, seller, and arbitrator addresses and the block-height deadline.

**Step 2 — Register tranches**

The owner calls `add-tranche` for each payment segment. For example:

- One `TRANCHE-TYPE-CLOSING` tranche for the closing consideration.
- One or more `TRANCHE-TYPE-HOLDBACK` tranches with future `release-block` values representing the 12- and 18-month holdback periods.
- One or more `TRANCHE-TYPE-EARNOUT` tranches each linked to a milestone ID.
- One `TRANCHE-TYPE-RW-RESERVE` tranche representing the indemnity pool.

**Step 3 — Register milestones**

The owner calls `add-milestone` for each earnout condition, linking each milestone to its corresponding earnout tranche ID.

**Step 4 — Fund**

The buyer calls `fund-escrow` with the total purchase price in microSTX.

**Step 5 — Release closing consideration**

The owner calls `release-tranche` on the closing tranche. STX transfers immediately to the seller.

**Step 6 — Earnout cycle**

When a performance milestone is achieved, the owner calls `attest-milestone`. Either the owner or the seller then calls `release-earnout` to disburse the linked tranche.

**Step 7 — R&W claim cycle**

The buyer calls `file-rw-claim` with the claimed amount and description. The arbitrator investigates and calls either `resolve-rw-claim` with an awarded amount or `reject-rw-claim` to return the full amount to the available pool.

**Step 8 — Release holdbacks**

After the holdback survival periods expire (block height conditions satisfied), the owner calls `release-tranche` on each holdback tranche.

**Step 9 — Release R&W reserve**

Once `all-claims-settled` returns `true`, the owner calls `release-rw-reserve` to disburse the indemnity pool remainder to the seller.

**Step 10 — Close**

The owner calls `close-deal` to administratively finalise the transaction and disable further state changes.

---

## Security Considerations

**Role separation** — the buyer, seller, arbitrator, and owner are distinct principals enforced at the contract level. No single party controls the full lifecycle without cooperation.

**Immutable owner** — `CONTRACT-OWNER` is set at deploy time as `tx-sender` and cannot be changed post-deployment. Choose the deploying wallet carefully.

**Funded-before-release guard** — no funds can be released, no claims filed, and no milestones attested until the escrow is funded. This prevents accidental state advancement against an unfunded contract.

**Atomic STX transfers** — all `stx-transfer?` calls are wrapped with `try!`. A failed transfer rolls back the entire transaction, preventing state from advancing without a corresponding fund movement.

**Safe subtraction** — the `safe-sub` private helper prevents underflow by returning zero when `b > a`. Combined with explicit balance checks, this guards against integer underflow vulnerabilities.

**Claim locking** — filed claims immediately reduce the available balance. The seller cannot receive funds that are under active dispute, removing the need for off-chain freezing mechanisms.

**No upgradeability** — this contract has no proxy pattern or upgrade path. Deploy a new instance for each deal to maintain clean state isolation and auditability.

**Deadline as block height** — the deadline is measured in Stacks block heights rather than wall-clock time. Network block production rates may vary; account for this when choosing a deadline value.

---

## License

This project is released under the MIT License. See `LICENSE` for details.