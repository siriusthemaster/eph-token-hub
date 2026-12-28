# eph-network

Separate economic layer for `$EPH` paymaster bonds used by native EIP-8141 stealth paymasters and FOCIL inclusion sponsors.

`Eph8141PaymasterBond` stakes slashable `$EPH` at `0xc1A5D2A623C44408553Fe720570530e1710b9F46`. Supply is not reduced. A proven omission classified as omitted-with-capacity slashes 25% of the sponsor bond into `insuranceVault`.

## Supply-preserving hold model

1. **Staking fee-yield vault (`stakingRewardVault`).** Each sponsorship fee is split without destroying supply: 40% to the serving bonded operator, 50% to `stakingRewardVault` for active `$EPH` stakers and bonded operators, and 10% as a reserve slice of `insuranceVault`.
2. **Priority privacy lane and zero-fee quota (`stakedTier` / `priorityQuota`).** Wallets, dApps and agent swarms that stake `$EPH` unlock a deterministic fee discount, a zero-fee sponsorship quota, and a priority FOCIL/8141 inclusion tier (`inclusionPriority`).
3. **Slashing insurance and liquidity reserve (`insuranceVault`).** Slashed collateral plus the reserve slice stay locked in the on-chain insurance vault. This reference does not pay the reserve out.

Stake weight is user stake plus bonded operator collateral. Staked `$EPH` is locked for 1 day before `unstake`.

This folder is not part of the protocol specification.

```bash
cd eph-network
forge test
slither . --fail-high
```
