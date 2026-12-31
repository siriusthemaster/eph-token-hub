# Capped $EPH bond pilot (prepared, not deployed)

Local branch only. Nothing in this branch has been deployed to mainnet or public Sepolia, and it has not been pushed.

## What is deployed for the pilot

Only three contracts:

- OpenZeppelin TimelockController 5.4.0, 48 hour delay. Proposer and executor: Safe `0x52411Ff527c9d9F8d7EC84Aa553D287328111C09`. Admin: none (`address(0)`).
- `EphInsuranceReserveVault`
- `EphPilotBondRegistry` (new; the existing `EphOperatorBondRegistry` is unchanged)

Not part of the pilot: staking vault, fee router, holder quota oracle, v4 hook zap.

## Rules

- Total bond cap starts at 100,000 $EPH and counts active plus unbonding bonds.
- The Safe, as cap guardian, can lower the cap immediately, never below total bonded, and cannot raise it.
- Only governance (the timelock) can raise the cap.
- Allowlist starts enabled. Both the payer and the operator must be allowlisted. Only governance can change the allowlist.
- If `PILOT_ALLOWLIST` is unset, the deploy script allowlists only the Safe. Pass Sirius's wallet addresses explicitly before any mainnet deploy.
- A slash is requested by the slasher or governance, which is the timelock, so the request itself waits 48 hours.
- After the request lands, the operator has a 3 day notice. The slash can be executed only after that notice and within the following 7 days.
- One slash can take at most 50% of that role bond. Governance can lower this maximum, not raise it.
- The operator can record a challenge. Only governance can cancel a pending slash.
- A pending slash blocks `completeUnbond` for that operator and role.
- 100% of slashed $EPH goes to the insurance reserve. Nothing is burned.
- The deployer stays governance until the timelock calls `acceptGovernance` on both contracts. Do that before any deposit if the deployer must not keep admin power.

The 3 day notice, 7 day execution window and 50% maximum per slash are implementation choices. They were not specified separately.

## Dependency

`lib/` is gitignored. OpenZeppelin Contracts 5.4.0 must be present at `lib/openzeppelin-contracts`, the same way forge-std is. Remapping:

```
@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/
```

## Deploy guard

`contracts/script/DeployBondPilot.s.sol` is a dry run unless `EPH_ALLOW_BROADCAST=true`.
Mainnet broadcast also requires `EPH_CONFIRM_MAINNET_DEPLOY=DEPLOY-EPH-BOND-PILOT-MAINNET`.
Sepolia broadcast also requires `EPH_CONFIRM_SEPOLIA_DEPLOY=DEPLOY-EPH-BOND-PILOT-SEPOLIA`.

Do not broadcast to mainnet until Sirius gives an explicit yes.

## Site

Prepared copies, not deployed, are in `site-pilot/`:

- `network.html` and `stake.html`: current live pages plus `<script src="/pilot-live.js" defer></script>`
- `pilot-live.js`: panel "Capped bond pilot". With no registry address it says "Pilot prepared, not deployed", shows the 100,000 $EPH cap, and shows total bonded and slashed as "Not deployed". After `PILOT.registry` is set it reads `bondCap`, `totalBonded` and `totalSlashed`.
- `network/bonds/index.html`: same panel, and the description says "Capped bond pilot preview".

The panel does not add a fee percentage and does not say audited. It says the pilot has not had an independent security review.
