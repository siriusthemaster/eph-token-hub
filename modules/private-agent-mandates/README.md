# Mandate guard bond (economic layer)

Local research build. Nothing here is deployed, audited or pushed.

`src/EphMandateGuardBond.sol` (Solidity 0.8.28) is the supply-preserving economic layer for private
policy-bound agent mandates. It never reduces token supply: every unit of EPH that enters the contract
stays accounted for as a bond, stake, reward, challenger payout, pending withdrawal or insurance reserve.

## Four pillars

1. **Slashable operator bond.** Policy-prover and mandate-relayer operators post an EPH bond
   (`bond`). Every published mandate state gets a version number and a publish time. An operator-signed
   relay attestation names the state version it relied on and the relay time, and can be recorded by
   anyone (`attestRelay`). Anyone can challenge (`challengeAttestation`) when the signed version itself
   shows the mandate revoked, another keystore epoch or another ASP root, or when a later version that
   does was published at least `STATE_GRACE` (10 minutes) before the signed relay time. A state
   published after the service never slashes it. The operator loses `SLASH_BPS` of its collateral,
   including collateral already unbonding. Half of the slashed amount goes to the challenger, half to
   the insurance reserve; when the challenger is the mandate owner, all of it goes to the reserve.
   A slasher role can also slash for faults proven off chain.
2. **40 / 50 / 10 fee split.** Each paid mandate operation charges `PROTOCOL_FEE`: 40% to the serving
   operator, 50% to EPH stakers and bonded operators pro rata by weight, 10% to the insurance reserve.
   Rounding dust stays in the staker slice, so the three shares always sum to the fee.
3. **Holder priority quotas.** Four institutional tiers by EPH held as stake plus bonds:
   Standard (0), Bronze (2,000 EPH), Silver (10,000 EPH), Gold (100,000 EPH). Quotas per period:
   0 / 50 / 200 / 1,000 fee-free mandate operations. A holder can only spend its own quota.
4. **Insurance reserve.** Funded by the 10% fee slice and half of every slash. The reserve manager pays
   victims with `payInsurance`.

Unbonding takes `UNBONDING_DELAY`, so an operator cannot exit ahead of a challenge.

## Accounting invariant

`EPH.balanceOf(this) == totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding
+ operatorRewardsTotal + stakingRewardVault + insuranceReserve + pendingWithdrawals`

## Verification

```bash
sh scripts/fuzz-commit-seeded.sh -vv
slither . --fail-high
```

## Limits

- Published mandate state is trusted from the registered mandate owner (first publisher of a
  mandate id). The relay time is signed by the operator; a backdated time is only provable off chain
  (slasher path). A production version should read the mandate vault state directly.
- The reserve manager and slasher are trusted roles chosen at deployment.
- Tier thresholds and quotas are constants chosen for the design, not calibrated to market data.
