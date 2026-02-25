# HashYield

HashYield is an automated market maker (AMM) deployed on Stacks that tokenizes Bitcoin mining rewards as tradeable hashrate derivatives. It provides a liquidity layer enabling miner-yield exposure against STX pairs, allowing participants to mint, trade, and settle hashrate-linked instruments without requiring direct mining infrastructure.

---

## Features

- **hYIELD Token (SIP-010)** — Fungible token representing 1 TH/s of hashrate exposure per block, minted by depositing STX collateral at an oracle-derived rate.
- **STX/hYIELD AMM Pool** — Constant-product (x\*y=k) liquidity pool with configurable swap fees, slippage protection, and deadline enforcement.
- **hLP Token** — Liquidity provider position token. LP holders earn a pro-rata share of swap fees as STX-denominated yield.
- **Hashrate Derivatives** — On-chain instruments representing a notional hashrate over a fixed block window. Settlement is determined by the ratio of the current block reward to the strike reward at issuance, producing a profit or loss paid in hYIELD.
- **Oracle Integration** — Trusted operator feeds BTC network hashrate (EH/s) and block reward (satoshis) on-chain. Data older than 6 blocks is rejected as stale.
- **Protocol Fee Accrual** — A configurable share of swap and mint/burn fees accumulates in the contract and is withdrawable by the contract owner.
- **OTC Derivative Transfers** — Hashrate derivative positions can be transferred between principals before settlement.
- **Emergency Pause** — Owner can halt all state-changing operations.

---

## Contract Architecture

### Tokens

| Token | Type | Description |
|---|---|---|
| `hYIELD` | SIP-010 Fungible Token | Hashrate yield token. Minted against STX collateral, burned to redeem. |
| `hLP` | Fungible Token | Pool share token. Issued to liquidity providers. |

### Key Constants

| Constant | Value | Description |
|---|---|---|
| `DEFAULT-SWAP-FEE` | 30 bps | 0.3% fee on every swap |
| `PROTOCOL-FEE-SHARE` | 2000 bps | 20% of swap fee routes to protocol |
| `PRECISION` | 1e8 | Fixed-point scalar for arithmetic |
| `MINIMUM-LIQUIDITY` | 1000 | Locked LP tokens on first deposit to prevent zero-division |
| `ORACLE-STALE-BLOCKS` | 6 | ~1 hour at 10-min Stacks blocks |
| `MIN-MATURITY-BLOCKS` | 144 | ~1 day minimum derivative window |
| `MAX-MATURITY-BLOCKS` | 4320 | ~30 day maximum derivative window |

---

## Contract Functions

### SIP-010 Token Interface

#### `get-name`
Returns the token name `"HashYield Token"`.

#### `get-symbol`
Returns the token symbol `"hYIELD"`.

#### `get-decimals`
Returns `8`.

#### `get-balance (who principal)`
Returns the hYIELD balance of `who`.

#### `get-total-supply`
Returns total hYIELD in circulation.

#### `get-token-uri`
Returns the token metadata URI.

#### `transfer (amount uint) (sender principal) (recipient principal) (memo (optional (buff 34)))`
Transfers `amount` hYIELD from `sender` to `recipient`. Caller must be `sender`.

---

### Admin

#### `set-paused (paused bool)`
Owner only. Enables or disables the global pause flag. When paused, all public state-changing functions revert.

#### `set-swap-fee (fee-bps uint)`
Owner only. Sets the AMM swap fee in basis points. Maximum 500 bps (5%).

#### `set-oracle-operator (new-operator principal)`
Owner only. Replaces the oracle operator principal.

#### `withdraw-protocol-fees (recipient principal)`
Owner only. Transfers all accumulated protocol fees (STX and hYIELD) to `recipient`. Reverts if both fee balances are zero.

**Returns:** `{ stx-withdrawn: uint, hyield-withdrawn: uint }`

---

### Oracle

#### `update-oracle (hashrate uint) (block-reward uint)`
Oracle operator only. Updates the BTC network hashrate (EH/s scaled by PRECISION) and block reward (satoshis scaled by PRECISION). Marks the oracle as fresh at the current block height.

#### `get-oracle-data` _(read-only)_
Returns current oracle values and a boolean `is-fresh` flag.

**Returns:** `{ hashrate, block-reward, last-update, is-fresh }`

---

### hYIELD Minting and Burning

#### `mint-hyield (stx-amount uint)`
Deposits STX and mints hYIELD at the oracle-derived yield rate:

```
yield-rate  = block-reward * PRECISION / hashrate
hyield-out  = stx-amount  * PRECISION / yield-rate
```

A protocol fee (20% of 0.3%) is deducted from the STX deposit. The net STX is added to the pool reserve. Requires a fresh oracle.

**Returns:** `{ hyield-minted: uint, stx-deposited: uint }`

#### `burn-hyield (hyield-amount uint)`
Burns `hyield-amount` hYIELD and returns the STX equivalent at the current oracle rate, minus a protocol fee. Requires sufficient pool reserve and a fresh oracle.

**Returns:** `{ stx-returned: uint, hyield-burned: uint }`

---

### AMM Liquidity

#### `add-liquidity (stx-amount uint) (hyield-amount uint) (min-lp-out uint)`
Deposits STX and hYIELD into the pool and mints hLP tokens to the caller.

- First deposit: `LP = sqrt(stx * hyield) - MINIMUM_LIQUIDITY`. The minimum liquidity is permanently locked.
- Subsequent deposits: LP tokens are proportional to the smaller-side contribution.

Pending yield is settled for the caller before their LP balance changes. Reverts if LP minted falls below `min-lp-out`.

**Returns:** `{ lp-minted: uint }`

#### `remove-liquidity (lp-amount uint) (min-stx-out uint) (min-hyield-out uint)`
Burns `lp-amount` hLP and returns the proportional share of pool reserves to the caller. Pending yield is claimed before LP tokens are burned. Reverts if output falls below minimums.

**Returns:** `{ stx-out: uint, hyield-out: uint }`

---

### AMM Swap

#### `get-swap-quote (amount-in uint) (is-stx-in bool)` _(read-only)_
Computes the constant-product output for a given input without executing a trade.

**Returns:** `{ amount-in, amount-out, fee, price-impact-bps }`

#### `swap-stx-for-hyield (stx-in uint) (min-hyield-out uint) (deadline uint)`
Swaps STX for hYIELD using the constant-product formula. The swap fee is split between LP yield accrual and the protocol fee reserve. Reverts if the current block exceeds `deadline` or output is below `min-hyield-out`.

**Returns:** `{ hyield-out: uint, fee-paid: uint }`

#### `swap-hyield-for-stx (hyield-in uint) (min-stx-out uint) (deadline uint)`
Swaps hYIELD for STX. Fee handling mirrors `swap-stx-for-hyield`. hYIELD fees are converted to a STX-equivalent before being accrued to LP yield.

**Returns:** `{ stx-out: uint, fee-paid: uint }`

---

### LP Yield

#### `get-pending-yield (provider principal)` _(read-only)_
Returns the unclaimed STX yield accrued to `provider` based on their current hLP balance.

**Returns:** `{ pending-stx-yield: uint }`

#### `claim-yield`
Transfers all pending STX yield to the caller. Updates the caller's yield debt baseline. Yield is funded from the pool reserve.

**Returns:** `{ stx-claimed: uint }`

---

### Hashrate Derivatives

#### `issue-derivative (notional-hashrate uint) (maturity-blocks uint) (hyield-collateral uint)`
Issues a new hashrate derivative instrument. The caller:
- Specifies a `notional-hashrate` in TH/s (scaled by PRECISION).
- Chooses a `maturity-blocks` window between `MIN-MATURITY-BLOCKS` (144) and `MAX-MATURITY-BLOCKS` (4320).
- Locks `hyield-collateral` hYIELD tokens into the contract.

The current oracle block reward is recorded as the strike reward. Requires a fresh oracle.

**Returns:** `{ derivative-id: uint, maturity-block: uint }`

#### `settle-derivative (derivative-id uint)`
Settles a matured derivative. Callable only by the derivative owner after `maturity-block` is reached.

Settlement logic:

```
pnl-bps = current-block-reward * 10000 / strike-reward

payout = locked-collateral * pnl-bps / 10000
       (capped at 2x collateral)
```

- If `payout > locked`: the original collateral is returned and the profit delta is minted as new hYIELD.
- If `payout < locked`: a reduced amount is returned and the shortfall is burned.

**Returns:** `{ derivative-id, payout, pnl-bps, profit-or-loss }`

#### `transfer-derivative (derivative-id uint) (new-owner principal)`
Transfers ownership of an unsettled derivative to `new-owner`. Callable only by the current owner.

---

### Read-Only Queries

#### `get-derivative (derivative-id uint)`
Returns the full derivative record or `none` if not found.

#### `get-miner-position (miner principal)`
Returns the aggregated position for `miner`: total notional hashrate, open derivative count, and total hYIELD deposited.

#### `get-lp-position (provider principal)`
Returns the hLP balance and pending yield for `provider`.

#### `get-pool-state`
Returns current pool reserves, LP supply, swap fee, and yield-per-lp accumulator.

#### `get-hyield-price-in-stx`
Returns the spot price of 1 hYIELD in STX (scaled by PRECISION) derived from pool reserves.

#### `get-contract-info`
Returns a comprehensive snapshot of all global contract state variables.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) >= 2.0
- [Node.js](https://nodejs.org) >= 18 (optional, for deployment scripts)
- [Stacks CLI](https://github.com/hirosystems/stacks.js) (optional)

### Setup

```bash
git clone https://github.com/your-org/hashyield
cd hashyield
clarinet check
```

### Run Tests

```bash
clarinet test
```

### Start Console

```bash
clarinet console
```

---

## Deployment

### Local Devnet

```bash
clarinet integrate
```

This starts a local Stacks devnet, deploys all contracts, and exposes a local API at `http://localhost:3999`.

### Testnet

1. Configure your deployer account in `settings/Testnet.toml` with a funded STX address.

2. Deploy:

```bash
clarinet deploy --network testnet
```

3. After deployment, initialize the oracle with an initial hashrate and block reward:

```bash
# Using stacks.js or the Hiro Explorer sandbox
# call: update-oracle
# args: hashrate (e.g. 60000000000 for 600 EH/s * 1e8), block-reward (625000000 = 6.25 BTC * 1e8)
```

### Mainnet

1. Audit the contract thoroughly before mainnet deployment. Pay particular attention to:
   - Oracle operator key management and rotation procedures.
   - The `ORACLE-STALE-BLOCKS` threshold relative to actual oracle update frequency.
   - Derivative settlement assumptions around block reward halving events.

2. Configure `settings/Mainnet.toml` with your deployer credentials.

3. Deploy:

```bash
clarinet deploy --network mainnet
```

4. Immediately call `set-oracle-operator` to transfer oracle responsibilities to the production operator key if it differs from the deployer.

---

## Oracle Integration

The oracle must call `update-oracle` at least once every 6 Stacks blocks to keep data fresh. Any protocol operation that reads oracle data (`mint-hyield`, `burn-hyield`, `issue-derivative`, `settle-derivative`) will revert with `ERR-ORACLE-STALE` if this threshold is exceeded.

In production, the oracle operator should be a multi-sig principal or a Chainlink-compatible oracle contract that verifies BTC proof-of-work difficulty adjustments to derive accurate hashrate and block reward values.

---

## Error Reference

| Code | Constant | Description |
|---|---|---|
| u100 | ERR-NOT-AUTHORIZED | Caller is not permitted to perform this action |
| u101 | ERR-INVALID-AMOUNT | Amount is zero or otherwise invalid |
| u102 | ERR-INSUFFICIENT-BALANCE | Caller or pool lacks sufficient funds |
| u103 | ERR-POOL-NOT-FOUND | Pool does not exist |
| u104 | ERR-POOL-ALREADY-EXISTS | Pool has already been initialized |
| u105 | ERR-SLIPPAGE-TOO-HIGH | Output falls below minimum acceptable amount |
| u106 | ERR-ZERO-LIQUIDITY | Pool has no liquidity to support the operation |
| u107 | ERR-EXPIRED | Transaction deadline has passed |
| u108 | ERR-INVALID-HASHRATE | Hashrate value is zero or invalid |
| u109 | ERR-POSITION-NOT-FOUND | Derivative ID does not exist or is already settled |
| u110 | ERR-MATURITY-NOT-REACHED | Derivative has not yet reached its maturity block |
| u111 | ERR-ORACLE-STALE | Oracle data is older than the staleness threshold |
| u112 | ERR-PAUSED | Contract is currently paused |
| u113 | ERR-INVALID-FEE | Fee exceeds the maximum allowed value |
| u114 | ERR-NO-REWARD | No fees available to withdraw |

---

## Security Considerations

- **Oracle centralization.** The oracle operator is a single point of trust. A compromised or manipulated oracle feed directly affects mint/burn rates, derivative strike prices, and settlement payouts. Production deployments should use a decentralized oracle with on-chain verification.
- **Integer arithmetic.** All arithmetic uses unsigned integer division, which truncates. Rounding behavior systematically favors the contract (protocol) over users by small amounts at high precision.
- **Minimum liquidity lock.** 1000 hLP tokens are permanently locked on the first deposit to prevent zero-supply division. These tokens are non-redeemable.
- **Derivative settlement cap.** Payouts are capped at 2x locked collateral to bound minting exposure during extreme block reward increases.
- **No reentrancy guard.** Clarity's execution model is sequential and does not support reentrancy, so no explicit guard is required.
- **Owner key risk.** The contract owner can pause the protocol, change fees, and withdraw all accumulated protocol fees. The owner key should be a time-locked multi-sig in production.

---

## License

MIT