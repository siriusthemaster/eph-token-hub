# eph-network: escape watchtower bonds

Non-destructive $EPH economic layer for emergency escape watchtowers. Watchtowers are operators
pre-bonded to deliver the two-step commit and reveal rescue on behalf of users when an emergency
signal fires.

## Four pillars (no supply destruction)

1. **Slashable operator bond.** Minimum bond 5,000 $EPH, 7-day unbonding delay. A watchtower that
   claims a job and does not deliver an escape within 50 blocks is slashed 20% of its bond: half to
   the challenger, half to the insurance reserve. When the reporter is the job's account or payer,
   the challenger half also goes to the insurance reserve. It is jailed until re-bonded to the minimum.
2. **40 / 50 / 10 fee split.** On completion, the escrowed rescue fee is split 40% to the delivering
   watchtower, 50% to $EPH stakers pro rata, 10% to the insurance reserve. The watchtower share is
   paid only if that watchtower's commit is on the hatch (or was recorded with `noteCommit`);
   otherwise it goes to the insurance reserve. If there are no stakers,
   the staker share is held by the insurance reserve.
3. **Holder priority quotas.** Four tiers by staked $EPH (wallet balance is not counted), thresholds 0 / 2,000 / 10,000 /
   100,000 $EPH, granting 0 / 2 / 5 / 20 fee-free emergency-lane rescues per day.
4. **Insurance reserve.** Receives 10% of fees, half of each slash, and voluntary funding.

Delivery is proven by reading the hatch: a job completes only when the hatch shows the account's
escape slot as the escaped tombstone. A missed job refunds the payer or restores the quota.

No function reduces token supply, and no tokens are sent to an unspendable address. The contract has
no owner.

## Limits

* The hatch view is trusted as deployed; the bond contract does not verify hatch bytecode.
* Anyone can complete a delivered job; the reward always goes to the watchtower that claimed it.
* Tier is based on current stake, so it can change within a period (stake leaves only after the 7 day unbonding delay).
* A hatch that clears a watchtower's commit on reveal needs the watchtower to call `noteCommit` before the reveal to be paid.
* The contract cannot tell a watchtower fault from an account that withholds delivery data; a reporter that is not the account or payer still earns the challenger share.
* Delivery within one slot depends on watchtower operations and block production, not on this contract.
