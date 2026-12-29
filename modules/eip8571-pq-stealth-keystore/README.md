# EPH network: keystore epoch sync relayer bonds

Separate economic layer. It is not part of `protocol/`, and `protocol/` does not depend on it.

`contracts/src/EphKeystoreSyncRelayerBond.sol` lets bonded relayers mirror versioned keystore stealth epoch records from Ethereum L1 to an L2, so a private account that rotated its stealth keys on L1 keeps the same epoch history on the L2.

## How it works

- Relayers post a slashable $EPH bond of at least 1,000 EPH. The canonical $EPH token is `0xc1A5D2A623C44408553Fe720570530e1710b9F46`; the constructor takes the token address so tests can use a mock.
- The checkpoint source publishes L1 state roots per L1 block. A relay is accepted only with a sorted-pair Merkle proof that the epoch leaf belongs to a published root.
- Epochs of one account are mirrored in order from 0, so the L2 copy has no gaps.
- The sync base fee follows an EIP-1559 style update once per period.
- Equivocation, meaning one relayer signing two different payloads for the same L1 block, account and epoch, slashes the relayer's bond and pending withdrawal and jails it.

## Fee routing

Every fee and all slashed collateral stays with stakers, bonded operators, holders, challengers or the insurance vault.

1. **Staking rewards vault.** The base fee paid for a sync is credited to stakers and bonded relayers in proportion to their active stake plus active bond. They claim it with `claimRewards`. If nobody has an active stake or bond, the fee goes to the insurance vault instead of being stranded.
2. **Holder tiers.** A holder whose active stake plus bond reaches 2,000, 10,000 or 100,000 EPH is tier 1, 2 or 3. Tiers get a base-fee rebate of 10, 25 or 50 percent, and a priority quota of 2, 5 or 10 syncs per period that skip the base fee. The relayer is the payer, so the optional priority tip it declares (`priorityFee`) is checked against `maxFee` and recorded in `totalPriorityPaid`, but no tokens move for it.
3. **Slashing insurance vault.** Half of slashed collateral goes to the challenger and half stays in the insurance vault held by the contract.

Unbonding and unstaking have a 7 day delay, and amounts waiting to be withdrawn remain slashable but earn no rewards.

## Tests

```bash
cd eph-network/contracts
forge test -vv
slither . --fail-high
```

The suite covers bonding, ordered relays, proof and checkpoint checks, fee caps, the base-fee update, unbonding delay, equivocation slashing, staking rewards, holder tiers, the priority quota and two invariants: the contract balance equals the sum of all accounting buckets, and the contract holds at least the active bonds and stakes.

## What proofs and tests do not cover

- The checkpoint source is trusted to publish correct L1 state roots. L1 consensus is not verified here.
- The insurance vault has no payout rule yet. Funds stay accounted in the contract.
- Staking rewards use integer division; rounding dust goes to the insurance vault.
- Tier thresholds and rebates are parameters chosen for the prototype, not an economic analysis.
- Nothing is deployed.
