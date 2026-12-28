# PolyWing (`tied-debt-vault`)

> **Copyright & Disclaimer:** Copyright (c) 2026 `polywing-dev`. All rights reserved. Licensed under Business Source License 1.1 (see `LICENSE`). This repository contains experimental, unaudited smart-contract and keeper software provided "as is" without warranty of any kind. Users are solely responsible for compliance with their local laws and regulations.


An oracle-light, real-time mark-to-market **collateralized debt extension protocol** for paired binary prediction market positions on Polymarket (Polygon PoS).

By locking an anchor leg (`YES` or `NO` ERC-1155 shares) inside `PolyWingVault`, traders unlock dynamic USDC.e credit sized strictly to the live notional value of their collateral to acquire the opposing wing on Polymarket's order book—charging an all-in flat **\$0.005 (half-cent)** service fee on 0%-fee political/event markets and settling via atomic `mergePositions()` on Gnosis Conditional Tokens.

---

## System Architecture

```text
+---------------------------------------------------------------------------+

|                         OFF-CHAIN PYTHON BRIDGE                           |
|                                                                           |
|  [Polymarket CLOB API] <---- Poll Book & Auto Cancel/Replace ----+        |
|           |                                                      |        |
|           v                                                      |        |
|  [my_strategy.py] ---> Stateful Trigger Engine                   |        |
|           |                                                      |        |
|           +----------> [keeper_bridge.py] -----------------------+        |
+-----------------------------|---------------------------------------------+
                              |
              (1) updateMarkPrice() & EIP-712 Relayer
              (2) settleLimitFill() on Partial/Full Fills
                              |
                              v
+---------------------------------------------------------------------------+

|                     POLYGON POS ON-CHAIN CONTRACTS                        |
|                                                                           |
|  +---------------------------------------------------------------------+  |
|  |                        PolyWingVault.sol                            |  |
|  |                                                                     |  |
|  |  * depositAndActivate / WithSig (EIP-712 Gasless, Flat $0.005 Fee)  |  |
|  |  * availableCredit() = (anchorShares * liveMarkPrice) - usdcDebt    |  |
|  |  * settleLimitFill() -> Locks NO shares & disburses live credit     |  |
|  |  * mergePairedWings() -> Calls CTF.mergePositions() for 1:1 USDC.e  |  |
|  +----------------------------------+----------------------------------+  |
|                                     |                                     |
|                                     v                                     |
|  +---------------------------------------------------------------------+  |
|  |          Polymarket ConditionalTokens (ERC-1155) & USDC.e           |  |
|  |      CTF:    0x4D97DCd97eC945f40cF65F87097ACe5EA0476045             |  |
|  |      USDC.e: 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174             |  |
|  +---------------------------------------------------------------------+  |
+---------------------------------------------------------------------------+
```

---

## Core Economic & Risk Mechanics

1. **Dynamic Mark-to-Market Credit Ceiling:** Credit is sized continuously against live collateral notional (`anchorShares * anchorPrice`). If a `$10.00` anchor position drops to `$9.44` or `$8.50` while a resting limit order is working, `availableCredit()` shrinks in real time and `keeper_bridge.py` automatically cancels and resizes open CLOB orders so debt never exceeds live collateral value.
2. **All-In Flat \$0.005 (`5_000`) Service Fee:** Paid once per position (`depositAndActivate` or gasless `depositAndActivateWithSig`). On Polymarket's 0%-fee political markets, the user's total execution cost is strictly `$0.005` flat, with Polygon gas subsidized by the relayer.
3. **Oracle-Free Atomic Settlement (`mergePairedWings`):** Once paired `YES + NO` shares accumulate in the vault, `mergePairedWings()` invokes Polymarket's native `mergePositions()` to burn the pair into `1:1` `USDC.e`, extinguishing LP debt and returning any surplus directly to the trader.

---

## Repository Layout

```text
tied-debt-vault/
├── src/
│   ├── PolyWingVault.sol      # Main ERC-1155 Polymarket vault (EIP-712 gasless, packed storage)
│   └── TiedDebtVault.sol      # Core ERC-20 solvency invariant prototype
├── test/
│   ├── PolyWingVault.t.sol    # Unit & EIP-712 gasless signature test suite
│   ├── PolyWingFork.t.sol     # Live Polygon Mainnet fork test against Polymarket CTF
│   └── TiedDebtVault.t.sol    # Solvency invariant tests
├── script/
│   └── DeployPolyWing.s.sol   # Foundry deployment script for Polygon PoS
└── bridge/
    ├── polymarket_engine.py   # Reusable py-clob-client wrapper with active-market timers
    ├── my_strategy.py         # Multi-stage stateful conditional order engine
    ├── keeper_bridge.py       # Live mark-price keeper & auto cancel/replace CLOB bridge
    └── anvil_e2e_test.py      # End-to-end Python + Anvil Polygon Mainnet fork test
```

---

## Quick Start

### 1. Run Foundry Unit & Gas Tests
```bash
forge build
forge test --match-contract PolyWingVaultTest --gas-report
```

### 2. Run Polygon Mainnet Fork Test (Against Live Polymarket CTF)
```bash
POLYGON_RPC_URL="https://publicnode.com" \
forge test --match-contract PolyWingForkTest -vv
```

### 3. Run the Python Keeper & Strategy Simulators
```bash
cd bridge
source ~/polymarket-bot/venv/bin/activate

# Fast-forward simulation of the stateful conditional order state machine
python3 my_strategy.py

# Fast-forward simulation of the mark-price keeper & CLOB auto-cancel/replace loop
python3 keeper_bridge.py
```

### 4. Run Full Local Anvil Polygon Fork Integration Test
In Terminal 1, start a local Polygon Mainnet fork:
```bash
anvil --fork-url "https://publicnode.com" --chain-id 137 --gas-limit 30000000 --base-fee 1
```
In Terminal 2, deploy `PolyWingVault` and execute the full lifecycle via Python (`web3.py`):
```bash
cd ~/tied-debt-vault/bridge
source ~/polymarket-bot/venv/bin/activate
python3 anvil_e2e_test.py
```

### 5. Simulate Polygon Mainnet Deployment
```bash
RAW_KEY=\$(grep PRIVATE_KEY ~/polymarket-bot/.env | cut -d '=' -f2 | tr -d '[:space:]')
PRIVATE_KEY="0x\${RAW_KEY#0x}" forge script script/DeployPolyWing.s.sol \
  --rpc-url "https://publicnode.com"
```
