# eph-network

Separate economic layer for XMSS leaf-index witnesses.

`EphXmssWitnessBond` requires witnesses that attest `(keyId, scheme, leaf, digest)` tuples to post a slashable $EPH bond. The $EPH address is passed in the constructor (mainnet $EPH is `0xc1A5D2A623C44408553Fe720570530e1710b9F46`).

- Attestation fees split 40% to the active witness pool, 50% to `stakingRewardVault` and 10% to `insuranceVault`. The witness share is split in equal parts among the witnesses active when the fee is paid (an on-chain index; `distributeWitnessPool` only settles each listed witness's own share).
- Equivocation (one witness signing two distinct digests for the same key, scheme and leaf) slashes the bond, including collateral in unbonding. 50% is credited to the reporter and 50% to `insuranceVault`. Every slashed unit stays accounted for.
- Holder tiers at 2,000 / 10,000 / 100,000 $EPH staked receive priority attestation quotas of 2 / 5 / 10 (granted once per highest tier reached, not again after an unstake and restake) and fee rebates of 10% / 25% / 50%.
- Stakers claim the yield accrued to their own stake through a reward index with per-staker debt (`claimStakerYield`).
- A slash share that rounds to zero is not escalated to the whole collateral.

Tests: `forge test`. Static analysis: `slither . --fail-high`.
