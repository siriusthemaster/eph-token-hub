# eph-network

Separate economic layer for `$EPH` paymaster bonds used by native EIP-8141 stealth paymasters and FOCIL inclusion sponsors.

`Eph8141PaymasterBond` stakes slashable `$EPH` at `0xc1A5D2A623C44408553Fe720570530e1710b9F46`. Supply is not reduced. A proven omission classified as omitted-with-capacity slashes 25% of the sponsor bond (active or unbonding) into `insuranceVault`. Only the immutable `SLASHER` may slash; in this reference it is the deployer, and a production deployment points it at a fault-proof verifier.

## Supply-preserving hold model

1. **Staking fee-yield vault (`stakingRewardVault`).** Each sponsorship fee is split without destroying supply: 40% to the serving bonded operator, 50% to `stakingRewardVault` for active `$EPH` stakers and bonded operators, and 10% as a reserve slice of `insuranceVault`.
2. **Priority privacy lane and zero-fee quota (`stakedTier` / `priorityQuota`).** Wallets, dApps and agent swarms that stake `$EPH` unlock a deterministic fee discount, a zero-fee sponsorship quota per 1 day period (2 / 8 / 32 / 128 by tier, never refilled by a stake), and a priority FOCIL/8141 inclusion tier (`inclusionPriority`).
3. **Slashing insurance and liquidity reserve (`insuranceVault`).** Slashed collateral plus the reserve slice stay in the on-chain insurance vault. Only the immutable `RESERVE_ADMIN` (the deployer in this reference) can pay it out, through `payInsurance`, to a recipient; nothing is burned.

Stake weight is user stake plus bonded operator collateral. Staked `$EPH` is locked for 1 day before `unstake`. A sponsor exits with `startUnregister` and, after a 3 day delay during which the collateral stays slashable, `completeUnregister`.

This folder is not part of the protocol specification.

```bash
cd eph-network
forge test
slither . --fail-high
```
