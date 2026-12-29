# $EPH privacy settlement economics

Status: local design and reference implementation. Not deployed, not audited.

## Thesis

$EPH is positioned as the settlement asset of Ethereum's privacy layer. Every private transaction that uses a bonded operator routes a protocol fee to the serving operator, to active $EPH stakers and bonded operators through `stakingRewardVault`, and a reserve slice to `insuranceVault`. Supply is not reduced. Demand is structural only to the extent that operators must hold and lock $EPH to earn fees, stakers lock $EPH to receive fee-yield and priority quotas, and fees paid in any asset are converted into $EPH before distribution. This document does not claim market demand, price effects or adoption.

$EPH address used by the hub: `0xc1A5D2A623C44408553Fe720570530e1710b9F46`.

## Roles and mandatory slashable bonds

| Role | Serves | Fee kind credited |
| --- | --- | --- |
| Relayer | Sponsors gasless stealth sweeps and submits private agent payments | `AgentPayment` |
| PirNode | Serves one side of the 2-server oblivious PIR receipt scan | `PirQueryBatch` |
| AspProver | Publishes association-set roots and innocence statements used by stealth sweeps | `StealthSweep` |

- An operator must bond at least `MIN_BOND` $EPH for a role to be active. Only an active operator of the serving role can be credited a fee.
- Unbonding is full-bond and delayed by `UNBOND_DELAY`. The operator is inactive immediately, but the unbonding balance remains slashable until withdrawal.
- Liveness: an operator sends `heartbeat` (also allowed while unbonding), and every `bond` resets `lastSeen`. If `block.timestamp > lastSeen + LIVENESS_WINDOW`, anyone can call `slashLiveness`, which slashes `LIVENESS_SLASH_BPS` of the active balance only and resets the clock. Unbonding balance is never liveness slashed; it stays fraud slashable.
- Cryptographic fraud: `slashEquivocation` accepts two valid signatures over different statements for the same slot, for example two conflicting PIR snapshot roots or association-set roots, by the operator's current signer or by a signer it rotated out at most `UNBOND_DELAY` ago. It slashes `FRAUD_SLASH_BPS` of active plus unbonding balance once per slot.
- `slashByAuthority` lets an immutable `SLASHER` address slash up to `FRAUD_SLASH_BPS` for faults whose evidence format is not checked on chain. This is a trust assumption.
- Of each slash, `SLASH_INSURANCE_BPS` is locked in `insuranceVault` and the rest is credited to the reporter as a withdrawable bounty.

## Supply-preserving hold model

### 1. Staking fee-yield vault (`stakingRewardVault`)

For a charged fee `F` in $EPH:

- `operatorShare = F * 4000 / 10000` is credited to the serving operator and claimable with `claimRewards`.
- `stakerShare = F - operatorShare - insuranceShare` is credited to `stakingRewardVault` and distributed pro rata to active user stakes plus active operator bonds. Claim with `claimStakingRewards`.
- `insuranceShare = F * 1000 / 10000` is the reserve slice locked in `insuranceVault`.

Fees paid in ETH or USDC are converted to $EPH by the swap hook and then distributed the same way. That is buyback-and-distribute: the acquired $EPH is paid to stakers and operators, not removed from supply.

### 2. Priority privacy lane and zero-fee quota (`stakedTier` / `priorityQuota`)

Wallets, dApps and AI agent swarms can `stake` $EPH. Tier is derived from user stake plus active operator bonds:

| Tier | Weight | Discount | Zero-fee quota per 1 day period | Inclusion priority |
| --- | --- | --- | --- | --- |
| 0 | below 100 EPH | 0% | 0 | 0 |
| 1 | 100 EPH | 10% | 2 | 1 |
| 2 | 1,000 EPH | 25% | 8 | 2 |
| 3 | 10,000 EPH | 50% | 32 | 3 |
| 4 | 100,000 EPH | 75% | 128 | 4 |

While `priorityQuota` remains in the current 1 day period and the tier is at least 1, a settlement is charged zero and the quota decreases by one. A stake or bond never refills it; the next period starts a fresh counter. After the quota is spent, the tier discount applies. The unused portion of a quoted fee is returned to the payer in $EPH. User stake unbonding uses the same `UNBOND_DELAY` and stops earning immediately.

### 3. Slashing insurance and liquidity reserve (`insuranceVault`)

Slashed collateral and the fee reserve slice stay in `insuranceVault`. The immutable slasher may call `payInsurance` to compensate a griefed user from that reserve. The reserve locks circulating $EPH without reducing supply.

Test parameters: `FRAUD_SLASH_BPS = 5000`, `LIVENESS_SLASH_BPS = 1000`, `SLASH_INSURANCE_BPS = 5000`.

### Paying in ETH or USDC

`settleFeeNative` and `settleFeeERC20` send the input asset to an immutable `ISwapToEph` hook. The hub measures its own $EPH balance increase and requires it to be nonzero and at least `minEphOut`. The resulting $EPH is split exactly like a direct $EPH fee, after the payer's tier terms. The hook is trusted for execution and price; the hub does not price the swap itself. The hub rejects ERC-20 inputs that are EOAs, including EIP-7702 delegated EOAs (code `0xef0100` plus delegate), and the hook must measure the input it actually received instead of trusting `amountIn`. A production hook needs a real liquidity route, slippage bounds chosen by the payer, and MEV protection.

## Accounting

`hub $EPH balance == totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding + totalRewardsAccrued + totalPendingWithdrawal + stakingRewardVault + insuranceVault`

ETH and ERC-20 fee inputs are forwarded to the hook in the same transaction, and direct ETH transfers to the hub are rejected.

## Tested properties

- Bond conservation and liability accounting across bonds, unbonds, fees in $EPH, ETH and USDC, reward claims, bounty withdrawals and slashes (stateful invariant, 128 runs x 64 depth).
- Staking fee-yield grows as fees settle and remains inside the hub until claimed.
- Slashing never exceeds the operator's active plus unbonding balance; liveness slashing never touches unbonding balance.
- No stuck funds: inflows equal hub balance plus payouts; hub ETH balance stays zero.

## Limitations

- The hub is not wired into `protocol/` contracts. Fee settlement is a separate call; nothing forces a private payment, PIR query or sweep to call the hub. Making the fee mandatory requires integration or an off-chain operator policy.
- The swap hook in tests is a mock with a fixed rate.
- Equivocation evidence uses an EIP-191 style digest defined by this contract. Operators must sign that format.
- Liveness slashing is permissionless and based on timestamps; an operator that is offline is slashable even if the cause is network failure.
- The slasher authority is a single immutable address, including insurance payouts.
- Reward-index rounding can leave dust inside `stakingRewardVault`.
- No deployment, no external audit, no economic simulation of operator profitability.
