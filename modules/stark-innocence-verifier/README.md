# eph-network

Separate economic layer for the post-BN254 proving market.

`EphProverBondMarket` requires provers to post slashable $EPH collateral at `0xc1A5D2A623C44408553Fe720570530e1710b9F46`.

Proving fees split 40% to the active prover, 50% to `stakingRewardVault`, and 10% to `insuranceVault`. Stakers claim their pro-rata share of `stakingRewardVault` through a reward index (`claimStakingRewards`). The slasher pays compensation out of `insuranceVault` with `payInsurance`. Slashing credits the reporter and `insuranceVault`; a slash share that rounds to zero reverts instead of taking the whole collateral. Supply is preserved.

Holder tiers at 2,000 / 10,000 / 100,000 $EPH staked receive priority proving quotas of 2 / 5 / 10 per 1 day period (never refilled by a stake) and fee discounts of 10% / 25% / 50%.
