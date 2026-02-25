# OptionVault

AMM pool for on-chain Bitcoin options and derivatives on Stacks. OptionVault provides a deep liquidity layer enabling trustless premium markets and volatility exposure, with the vault acting as the counterparty for all option contracts.

---

## Features

- **AMM-style options market** — the vault is always the writer; buyers interact with pooled liquidity rather than individual counterparties
- **Call and put options** — European-style settlement on BTC/USD price
- **Black-Scholes-inspired premium pricing** — on-chain approximation using implied volatility and time-to-expiry
- **LP liquidity provision** — deposit STX to earn premiums; receive proportional share tokens tracking pool NAV
- **Collateral management** — calls require full notional collateral; puts require strike-adjusted collateral capped at 2x notional
- **Utilization guardrail** — pool locks no more than 80% of total liquidity as collateral
- **Slippage protection** — buyers specify a maximum premium; transactions revert if pricing exceeds it
- **Batch settlement** — settle up to 10 expired options in a single transaction
- **Configurable fees** — protocol fee and LP fee rates set independently, each capped at 5%
- **Oracle integration** — designated oracle address pushes BTC/USD price and implied volatility; staleness check enforced at 10 blocks
- **Emergency recovery** — owner can drain contract STX when paused, resetting pool state

---

## Contract Functions

### Read-Only

| Function | Parameters | Description |
|---|---|---|
| `get-pool-state` | — | Returns total liquidity, locked collateral, available liquidity, collected fees, utilization ratio, LP supply, pause state, BTC price, last price update block, and implied volatility |
| `get-option` | `option-id: uint` | Returns the full option record for a given ID, or `none` if not found |
| `get-lp-position` | `provider: principal` | Returns the LP position record (shares, deposited amount, last deposit block) for a provider |
| `get-lp-value` | `provider: principal` | Returns the current STX redemption value of a provider's LP shares |
| `quote-premium` | `notional: uint`, `strike-price: uint`, `expiry-block: uint`, `option-type: uint` | Returns a premium quote including base premium, protocol fee, LP fee, total premium, required collateral, spot price, and blocks to expiry. No state changes. Returns an error if the price feed is stale or expiry is invalid |
| `get-holder-option-count` | `holder: principal` | Returns the number of options purchased by a holder |
| `get-holder-option-at` | `holder: principal`, `index: uint` | Returns the option ID at a given index in a holder's option list |
| `is-option-in-the-money` | `option-id: uint` | Returns `true` if the option is currently in-the-money at the oracle price |
| `get-payout` | `option-id: uint` | Returns the intrinsic payout value of an option at the current oracle price; returns `0` for out-of-the-money options |
| `get-utilization-snapshot` | `snapshot-block: uint` | Returns the utilization ratio recorded at a given block height |
| `get-oracle-address` | — | Returns the current oracle principal |

---

### Public

#### Oracle Management

| Function | Parameters | Description |
|---|---|---|
| `update-price` | `new-price: uint` | Updates the BTC/USD price. Caller must be the designated oracle. Price is expressed as USD multiplied by `1000000` (e.g., $65,000 = `u65000000000`) |
| `update-implied-volatility` | `new-iv: uint` | Updates annualized implied volatility multiplied by `1000000`. Valid range: `u10000` (1%) to `u5000000` (500%). Caller must be the designated oracle |
| `set-oracle` | `new-oracle: principal` | Transfers the oracle role to a new principal. Owner only |

#### Admin

| Function | Parameters | Description |
|---|---|---|
| `set-paused` | `paused: bool` | Pauses or unpauses the contract. Owner only |
| `set-fees` | `new-protocol-fee: uint`, `new-lp-fee: uint` | Updates protocol and LP fee rates expressed per million (e.g., `u3000` = 0.3%). Each rate is capped at `u50000` (5%). Owner only |
| `collect-fees` | — | Transfers all accumulated protocol fees to the contract owner wallet. Owner only |

#### Liquidity Provision

| Function | Parameters | Description |
|---|---|---|
| `deposit` | `amount: uint` | Deposits STX into the vault and mints LP share tokens proportional to the current pool NAV. At bootstrap the ratio is 1:1. Returns shares minted and updated total supply |
| `withdraw` | `shares: uint` | Burns LP shares and returns a proportional slice of pool assets in STX. Withdrawal is limited to currently unlocked (available) liquidity |

#### Options

| Function | Parameters | Description |
|---|---|---|
| `buy-option` | `option-type: uint`, `strike-price: uint`, `expiry-block: uint`, `notional: uint`, `max-premium: uint` | Purchases a European-style option from the vault. `option-type` must be `u1` (call) or `u2` (put). `strike-price` is USD multiplied by `1000000`. `expiry-block` must be at least 144 blocks and at most 12960 blocks from the current height. `max-premium` is a slippage guard in uSTX. Returns option ID, total premium paid, collateral locked, expiry block, strike price, and spot price |
| `exercise-option` | `option-id: uint` | Exercises an in-the-money option before its expiry block. Caller must be the option holder. Payout is the intrinsic value capped at locked collateral |
| `settle-expired-option` | `option-id: uint` | Settles a single expired option and releases its collateral back to the pool. Can be called by anyone after the expiry block. No payout is issued |
| `batch-settle` | `option-ids: (list 10 uint)` | Settles up to 10 expired options in a single transaction |

#### Emergency

| Function | Parameters | Description |
|---|---|---|
| `emergency-withdraw` | — | Drains all contract STX to the owner. The contract must be paused before calling. Resets all pool accounting variables. LPs must be made whole off-chain |

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-AUTHORIZED` | Caller is not permitted to perform this action |
| u101 | `ERR-INVALID-AMOUNT` | Amount is zero or otherwise invalid |
| u102 | `ERR-INSUFFICIENT-BALANCE` | Caller does not have sufficient balance or shares |
| u103 | `ERR-OPTION-NOT-FOUND` | No option exists for the given ID |
| u104 | `ERR-OPTION-EXPIRED` | Option has already passed its expiry block |
| u105 | `ERR-OPTION-NOT-EXPIRED` | Option has not yet reached its expiry block |
| u106 | `ERR-OPTION-ALREADY-SETTLED` | Option has already been exercised or settled |
| u107 | `ERR-OPTION-NOT-EXERCISABLE` | Option is out of the money; payout would be zero |
| u108 | `ERR-POOL-INSUFFICIENT-LIQ` | Pool does not have enough available liquidity |
| u109 | `ERR-SLIPPAGE-TOO-HIGH` | Computed premium exceeds the caller's `max-premium` limit |
| u110 | `ERR-INVALID-STRIKE` | Strike price is zero |
| u111 | `ERR-INVALID-EXPIRY` | Expiry block is outside the permitted range |
| u112 | `ERR-INVALID-OPTION-TYPE` | Option type is neither call nor put |
| u113 | `ERR-WRITER-ONLY` | Reserved for writer-restricted actions |
| u114 | `ERR-HOLDER-ONLY` | Caller is not the option holder |
| u115 | `ERR-ALREADY-EXERCISED` | Option has already been exercised |
| u116 | `ERR-PRICE-FEED-STALE` | Oracle price has not been updated within the last 10 blocks |
| u117 | `ERR-PAUSED` | Contract is paused |
| u118 | `ERR-MIN-LIQUIDITY` | Pool has not reached the minimum liquidity threshold |
| u119 | `ERR-MAX-UTILIZATION` | Writing this option would exceed the 80% utilization cap |
| u120 | `ERR-INVALID-FEE` | Fee rate exceeds the 5% protocol cap |

---

## Precision and Constants

All prices and rates use 6 decimal places of precision. The constant `PRECISION` equals `u1000000`, representing `1.0`.

| Constant | Value | Meaning |
|---|---|---|
| `PRECISION` | `u1000000` | Fixed-point scale factor |
| `MIN-EXPIRY-BLOCKS` | `u144` | ~1 day minimum option duration |
| `MAX-EXPIRY-BLOCKS` | `u12960` | ~90 day maximum option duration |
| `PRICE-FEED-MAX-AGE` | `u10` | Blocks before oracle price is considered stale |
| `MAX-UTILIZATION-RATIO` | `u800000` | 80% maximum collateral utilization |
| `MIN-POOL-LIQUIDITY` | `u1000000000` | Minimum pool bootstrap threshold in uSTX |
| `MAX-PROTOCOL-FEE` | `u50000` | 5% cap on protocol and LP fee rates |

Default fee rates at deployment: protocol fee `u3000` (0.3%), LP fee `u7000` (0.7%).

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org) v18 or later (for testing scripts)
- [Stacks CLI](https://docs.hiro.so/get-started/install-stacks-cli) (for mainnet deployment)

### Setup

Clone the repository and install Clarinet:

```bash
git clone https://github.com/your-org/option-vault
cd option-vault
clarinet check
```

Verify the contract passes static analysis:

```bash
clarinet check contracts/option-vault.clar
```

---

## Testing

Run the full test suite in a sandboxed Clarinet environment:

```bash
clarinet test
```

To open an interactive console for manual testing:

```bash
clarinet console
```

Example console session:

```clarity
;; Seed the oracle with a BTC price of $65,000
(contract-call? .option-vault update-price u65000000000)

;; Deposit 1000 STX as liquidity
(contract-call? .option-vault deposit u1000000000)

;; Quote a call option premium
(contract-call? .option-vault quote-premium u100000000 u65000000000 u500 u1)

;; Buy a call option with a 10 STX slippage ceiling
(contract-call? .option-vault buy-option u1 u65000000000 u500 u100000000 u10000000)
```

---

## Deployment

### Testnet

Configure `Clarinet.toml` with your testnet account mnemonic, then deploy:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

After deployment, set the oracle address if it differs from the deployer:

```bash
stx call set-oracle '{ "new-oracle": "ST..." }' \
  --contract-address ST...option-vault \
  --network testnet
```

### Mainnet

1. Audit the contract and verify all constants match your risk parameters.
2. Update `deployments/default.devnet-plan.yaml` with your mainnet account.
3. Deploy:

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

4. Immediately after deployment:
   - Call `set-oracle` to assign a dedicated oracle principal.
   - Call `update-price` and `update-implied-volatility` from the oracle address to initialize the feed before any options can be purchased.
   - Call `deposit` with the bootstrap liquidity to reach `MIN-POOL-LIQUIDITY` (1,000 STX).

### Oracle Operations

The oracle address must push a fresh price at least once every 10 blocks for the contract to accept new option purchases and exercise requests. Automate this with a keeper service that monitors `price-last-updated` and submits `update-price` transactions before the staleness threshold is crossed.

---

## Security Considerations

- The contract owner key controls pausing, fee configuration, oracle assignment, and emergency withdrawal. Use a multisig principal for `CONTRACT-OWNER` in production.
- `emergency-withdraw` resets all pool accounting. LP balances are not tracked after a drain; recovery must be handled off-chain.
- The premium model is an approximation. It does not implement full Black-Scholes and does not account for interest rates or dividend adjustments.
- Integer square root uses 6 Newton-Raphson iterations, which may lose precision for very short or very long durations at extreme implied volatility values. Validate premium outputs with `quote-premium` before purchasing.
- Collateral for put options is capped at 2x notional. Deep in-the-money puts near expiry may have intrinsic value that exceeds available collateral if the pool utilization is high.

---

## License

MIT