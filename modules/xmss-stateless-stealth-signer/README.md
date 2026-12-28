# eph-network

Separate economic layer for XMSS leaf-index witnesses.

`EphXmssWitnessBond` requires witnesses that attest `(keyId, scheme, leaf, digest)` tuples to post a slashable $EPH bond. The $EPH address is passed in the constructor (mainnet $EPH is `0xc1A5D2A623C44408553Fe720570530e1710b9F46`).

- Attestation fees split 40% to the active witness pool, 50% to `stakingRewardVault` and 10% to `insuranceVault`.
- Equivocation (one witness signing two distinct digests for the same key, scheme and leaf) slashes the bond, including collateral in unbonding. 50% is credited to the reporter and 50% to `insuranceVault`. Every slashed unit stays accounted for.
- Holder tiers at 2,000 / 10,000 / 100,000 $EPH staked receive priority attestation quotas of 2 / 5 / 10 and fee rebates of 10% / 25% / 50%.
- Stakers can claim a pro-rata share of `stakingRewardVault`.

Tests: `forge test`. Static analysis: `slither . --fail-high`.
