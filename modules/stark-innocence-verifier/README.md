# eph-network

Separate economic layer for the post-BN254 proving market.

`EphProverBondMarket` requires provers to post slashable $EPH collateral at `0xc1A5D2A623C44408553Fe720570530e1710b9F46`.

Proving fees split 40% to the active prover, 50% to `stakingRewardVault`, and 10% to `insuranceVault`. Slashing credits the reporter and `insuranceVault`. Supply is preserved.

Holder tiers at 2,000 / 10,000 / 100,000 $EPH staked receive priority proving quotas and fee discounts of 10% / 25% / 50%.
