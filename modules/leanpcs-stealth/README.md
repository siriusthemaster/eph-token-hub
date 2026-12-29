# eph-network: $EPH bond layer for leanPCS aggregators

Supply-preserving economic layer for leanPCS proof aggregators and gas-note batchers.
It is separate from `protocol/`, which has no token dependency.

## Four pillars

1. **Slashable operator bond.** Aggregators and gas-note batchers lock at least 1,000 $EPH. Proven misbehavior slashes 25% of the bond, including a bond that is unbonding. Slashed $EPH moves into the insurance reserve. Only the immutable `SLASHER` (the deployer in this reference) may slash.
2. **40/50/10 fee split.** Each aggregation fee is routed 40% to the staker yield vault, 50% to the serving operator and 10% to the insurance reserve. Rounding remainder stays with the operator share.
3. **Holder priority quotas.** A 4-tier oracle counts stake + bond + unbonding bond (the wallet balance is not counted). Tier 0 is below 2,000 $EPH, tier 1 starts at 2,000, tier 2 at 10,000 and tier 3 at 100,000. Tiers grant 0 / 8 / 64 / 256 priority aggregation slots per 1 day period and 0% / 10% / 25% / 50% fee discounts.
4. **Insurance reserve.** The reserve slice and slashed collateral accumulate in a protocol-owned reserve. The reference lets the deployer pay compensation from it; production should gate that behind governance or a challenge outcome.

No operation reduces $EPH total supply. Every movement is a transfer between accounted buckets, and
`contractBalance() == accountedBalance()` is checked by the invariant suite.

## Tests

```bash
forge build
forge test -vv
slither . --fail-high
```

## Limits

- The bond contract does not verify leanPCS proofs or fraud evidence. `slash` is restricted to `SLASHER` and trusts its `provenMisbehavior` flag; a production version points `SLASHER` at an on-chain evidence verifier or governance.
- Staker yield uses a reward-per-weight accumulator over stake plus active bonds. Rounding remainder stays in the vault.
- Priority quotas are per 1 day period counters. `refreshQuota` is kept for interface compatibility and only returns the remaining quota.
- Unaudited reference code.
