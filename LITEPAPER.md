# PolyWing Protocol: Oracle-Light Paired-Wing Credit & Atomic Settlement for Polymarket

**Repository:** `polywing-dev/tied-debt-vault`  
**Target Network:** Polygon PoS Mainnet (Chain ID: `137`)  
**Core Integrations:** Gnosis `ConditionalTokens` (`0x4D97DCd97eC945f40cF65F87097ACe5EA0476045`), Polymarket `CTFExchange` (`0x4bFb41d5B3570DeFd03C39a9A4D8dE6Bd8B8982E`), Circle `USDC.e` (`0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174`)

---

## 1. The Problem: 100% Capital Lockup on Binary Markets
On Polymarket, every position requires 100% upfront cash collateral. If a trader holds `$1,000` notional of `YES` shares in a political or macro market and wants to hedge downside or capture a spread by placing a resting limit order on `NO`, they must post an additional `$1,000` of idle `USDC.e`—even though holding `1 YES + 1 NO` of the same binary condition guarantees a riskless `$1.00` redemption at settlement.

This capital inefficiency fragments liquidity, widens bid-ask spreads, and prevents traders from dynamically hedging existing positions without external capital.

---

## 2. The Solution: Real-Time Mark-to-Market Paired-Wing Credit
**PolyWing** introduces an oracle-light, non-custodial credit extension vault (`PolyWingVault.sol`) built natively on Polymarket's ERC-1155 `ConditionalTokens` and `CTFExchange`:

1. **Gasless EIP-712 Collateral Lock (`depositAndActivateWithSig`):**
   - Traders lock an existing anchor wing (`YES` or `NO` ERC-1155 shares) into `PolyWingVault` via a zero-POL EIP-712 signature (`~32,700` gas relayed on Polygon).
   - A flat, predictable **\$0.005 (`5_000`)** service fee is charged once per position (split **80% to ERC-4626 LPs** as passive yield and **20% to protocol treasury**). On Polymarket's 0%-fee political/event markets, the user's total execution cost is strictly `$0.005` flat.
2. **Continuous Mark-to-Market Credit Sizing (`availableCredit`):**
   - Extendable `USDC.e` credit is dynamically bounded by the live notional value of the locked anchor shares:
     $$\text{Available Credit} = \left(\frac{\text{anchorShares} \times \text{liveMarkPrice}}{10^6}\right) - \text{usdcDebt}$$
   - If a `$10.00` anchor position drops to `$9.44` or `$8.50` while a resting `NO` limit order is working, the off-chain keeper bridge (`keeper_bridge.py`) automatically cancels and resizes open CLOB orders so extended debt never exceeds live collateral value.
3. **100% Trustless Atomic `CTFExchange` Settlement (`atomicSettleExchangeFill`):**
   - Borrowed `USDC.e` **never** enters the trader's EOA wallet. Instead, `PolyWingVault` approves Polymarket's `CTFExchange` for the exact fill cost, executes `CTFExchange.fillOrder(...)` atomically in a single transaction, immediately revokes approval, and enforces strict post-trade `USDC.e` and ERC-1155 `NO` balance deltas inside the vault.
4. **Oracle-Free Atomic Settlement (`mergePairedWings`):**
   - Once paired `YES + NO` shares accumulate in the vault, `mergePairedWings()` invokes `ConditionalTokens.mergePositions()` on-chain (`~25,100` gas), burning paired shares into `1:1` `USDC.e`, extinguishing LP debt immediately, and returning surplus `USDC.e` to the trader.

---

## 3. Verified Implementation & Benchmarks
- **Smart Contracts (`src/PolyWingVault.sol`):** Gas-packed 2-slot `Position` struct, ERC-4626 yield-bearing `pwUSDC` LP shares, EIP-712 gasless onboarding, and atomic `CTFExchange` settlement.
- **Test Coverage (`test/`):**
  - `PolyWingVaultTest`: Verifies ERC-4626 LP yield accrual (`80/20` fee split), EIP-712 replay protection, dynamic partial fills across dropping mark prices, and `totalAssets()` invariance across `mergePairedWings()`.
  - `PolyWingForkTest`: Executed directly against a live Polygon Mainnet fork (`RUN_FORK_TESTS=true`), verifying live `USDC.e` deposits, `ConditionalTokens.splitPosition()`, gasless `depositAndActivateWithSig()`, and on-chain invariants.
- **Off-Chain Keeper & CLOB Bridge (`bridge/`):** Python (`web3.py` + `py-clob-client`) state machine and keeper bridge featuring real-time mark heartbeats, EIP-712 signature relaying, and `CTFExchange.fillOrder()` calldata encoding.

---

## 4. Polymarket Builders Grant Pitch (Copy-Paste Summary)

> **Project Name:** PolyWing (`polywing-dev/tied-debt-vault`)  
> **One-Liner:** An ERC-4626 liquidity vault and EIP-712 gasless credit extension protocol that lets Polymarket traders unlock real-time `USDC.e` credit against locked `YES`/`NO` positions to place resting limit orders on the opposing wing—settling atomically through `CTFExchange` and `ConditionalTokens.mergePositions()`.  
>
> **How PolyWing Grows Polymarket Ecosystem Volume:**  
> 1. **Recycles Locked Capital Into New CLOB Orders:** Traders holding `$10M+` in long-dated political or macro markets can recycle their live notional into resting limit orders on the opposing outcome without depositing new capital, increasing order-book depth and tightening spreads.  
> 2. **Zero-Gas UX & Flat \$0.005 Retail Pricing:** Built with EIP-712 meta-transactions (`depositAndActivateWithSig`) so Polymarket users never need POL for gas.  
> 3. **Production-Tested Architecture:** Full Solidity implementation, ERC-4626 LP yield accounting, live Polygon Mainnet fork tests (`ConditionalTokens` + `CTFExchange` + `USDC.e`), and an open-source Python keeper/CLOB bridge are already built and passing CI.  
>
> **Grant Milestones (4–6 Weeks):**  
> - **Milestone 1:** External security review + Polygon Mainnet micro-TVL deployment (`$5,000` cap) with live Polygonscan verification.  
> - **Milestone 2:** Minimal React/Next.js frontend allowing one-click WalletConnect/MetaMask EIP-712 gasless paired hedging on active political markets.  
> - **Milestone 3:** Decentralized signed order-book oracle integration removing single-keeper trust assumptions.
