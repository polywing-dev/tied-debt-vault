# TiedDebtVault (Draft)

A solvency-invariant collateralized debt extension for paired binary prediction market positions (`anchorWing` + `scalpWing`).

## Core Invariant
`userAnchorShares + userEscrowedUsdc >= userTiedDebt + userToll`

Because paired binary outcome shares (`YES + NO`) settle to `$1.00` at resolution, locking the anchor leg underwrites a bounded credit extension on the opposing wing without external price oracles.

## Roadmap
- [x] Core solvency & dual-wing accounting (`TiedDebtVault.sol`)
- [ ] Native Polymarket ERC-1155 `ConditionalTokens` (`safeTransferFrom` + `mergePositions`) integration
- [ ] Foundry Polygon mainnet fork tests
