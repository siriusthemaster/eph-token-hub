# Public Sepolia dry run of the capped bond pilot

Deployed on 31 December 2026 from commit `8e4b853a2267bd45b2974be54c201c8929c8f879`.

The EOA [0xCa0569E99187dC150453b2EC940e0DEf4b8A012D](https://sepolia.etherscan.io/address/0xCa0569E99187dC150453b2EC940e0DEf4b8A012D) was the deployer, payer, and stand-in for the Safe (cap guardian, timelock proposer and executor). It started as the only allowlisted address. A distinct test operator, `0x00000000000000000000000000000000E0B10001`, was allowlisted through the timelock; the deployer bonded tokens for it with bondFor.

The deploy script supports `PILOT_TIMELOCK_DELAY`. This Sepolia deployment used 30 seconds (mainnet default: 48 hours). The 3-day slash notice and 7-day execution window are contract constants and were not changed.

| Contract | Sepolia address | Sourcify |
|---|---|---|
| MockEPH | [0xdd4d741fc1e26e8475BFa36abf99F28D983A2990](https://sepolia.etherscan.io/address/0xdd4d741fc1e26e8475BFa36abf99F28D983A2990) | [exact_match](https://repo.sourcify.dev/11155111/0xdd4d741fc1e26e8475BFa36abf99F28D983A2990) |
| OpenZeppelin TimelockController | [0xC01f2867E2c25F403044c6a77A3E300666B8149a](https://sepolia.etherscan.io/address/0xC01f2867E2c25F403044c6a77A3E300666B8149a) | [exact_match](https://repo.sourcify.dev/11155111/0xC01f2867E2c25F403044c6a77A3E300666B8149a) |
| EphInsuranceReserveVault | [0x4D9aE814f98FE793E534b3fBad14F06Ae2a6B6d5](https://sepolia.etherscan.io/address/0x4D9aE814f98FE793E534b3fBad14F06Ae2a6B6d5) | [exact_match](https://repo.sourcify.dev/11155111/0x4D9aE814f98FE793E534b3fBad14F06Ae2a6B6d5) |
| EphPilotBondRegistry | [0x6ff652660869Ba36814527e41A18906162f5d13C](https://sepolia.etherscan.io/address/0x6ff652660869Ba36814527e41A18906162f5d13C) | [exact_match](https://repo.sourcify.dev/11155111/0x6ff652660869Ba36814527e41A18906162f5d13C) |

## Public Sepolia transactions

Revert reasons come from eth_call simulations immediately before broadcasting each negative transaction; the mined receipts confirm the reverts.

| Step | Transaction | Result |
|---|---|---|
| Deploy MockEPH | [0x48d579a9…](https://sepolia.etherscan.io/tx/0x48d579a9388075b2ade850942da3db5e4a8080da0cbc68a684c5c38303ba70cf) | Success |
| Deploy TimelockController | [0x6c646049…](https://sepolia.etherscan.io/tx/0x6c646049eaf581f48062f6e6c9f5e3e0c7a2c238f09cadf26c7f21b2660935eb) | Success |
| Deploy EphInsuranceReserveVault | [0xfb22329c…](https://sepolia.etherscan.io/tx/0xfb22329c0fd8990c6b1437b73c985d3db304c714202d8c4f50b30657f4aec305) | Success |
| Deploy EphPilotBondRegistry | [0x5374dad8…](https://sepolia.etherscan.io/tx/0x5374dad8b46e67e5ab0df0dac7d4c4f447609a889dcde44a36a7305dbd50c406) | Success |
| Wire EphInsuranceReserveVault.setBondRegistry(address) | [0x6f30820c…](https://sepolia.etherscan.io/tx/0x6f30820cfc7199e2c0c297089534a3f50c2cd6b599b6c2ef8f786994172a6316) | Success |
| Wire EphInsuranceReserveVault.transferGovernance(address) | [0x16e92e25…](https://sepolia.etherscan.io/tx/0x16e92e25addd42fd82ae1d47320bde7251f97434bc46b607399684ca32cb24fc) | Success |
| Wire EphPilotBondRegistry.transferGovernance(address) | [0x314da976…](https://sepolia.etherscan.io/tx/0x314da9769f1063b23eb6491e2103e6dbc7d22b62f63f9611626823ed590eb2ad) | Success |
| Schedule governance acceptance | [0x66ae4076…](https://sepolia.etherscan.io/tx/0x66ae4076965ad486d2d46ed44033e397fd6d816d7b2dbb97d6944ac15d3dca4f) | Success: timelock delay 30 seconds |
| Early timelock execution | eth_call only | Reverted: TimelockUnexpectedOperationState(bytes32,bytes32) |
| Execute governance acceptance | [0xf6358a07…](https://sepolia.etherscan.io/tx/0xf6358a0736e33f3728034606d8680daea262e91793bd4f7d203214e4d1748128) | Success: executed through TimelockController |
| Bond for non-allowlisted operator | [0x9727dfcb…](https://sepolia.etherscan.io/tx/0x9727dfcbb36bd311012bdddf4ed9336a5f294c7b9a573e3572dd91d8e2941432) | Reverted: NotAllowlisted(0x00000000000000000000000000000000e0b10001) |
| Direct allowlist change by Safe stand-in | [0x1938d865…](https://sepolia.etherscan.io/tx/0x1938d865f0c5fce6d747ac7da1c3f335f111f19b0e2e2d3f3089c187aa68d795) | Reverted: NotGovernance() |
| Schedule operator allowlist | [0xb1343dec…](https://sepolia.etherscan.io/tx/0xb1343dec168c6029d7d5ab517617df616423dbe3ee58690beaeb5e579ec67453) | Success: timelock delay 30 seconds |
| Execute operator allowlist | [0x20ff7637…](https://sepolia.etherscan.io/tx/0x20ff7637008ba6824c510112fea29b890661afdf01c01b7931d247627d90b7cb) | Success: executed through TimelockController |
| Non-allowlisted payer bonding for allowlisted operator | eth_call only | Reverted: NotAllowlisted(0x00000000000000000000000000000000E0B10002) |
| Approve bond registry | [0xf77f8511…](https://sepolia.etherscan.io/tx/0xf77f851142c14e45aca5706d73515f565149f0fe9c3be750809082b712a8b78e) | Success: approved 200,000 mock EPH |
| Bond 10,000 mock EPH | [0x0f46a7b0…](https://sepolia.etherscan.io/tx/0x0f46a7b00c91c59a67144597c1a9b8e872a4abcef15e46c027585685da435067) | Success: 10,000 mock EPH bonded for operator |
| Over-cap bond: additional 90,001 | [0xd88a00e3…](https://sepolia.etherscan.io/tx/0xd88a00e356da7fb717fc1f4b1d53c9e1aa20e7a3bce8948b336fa416e4ddb029) | Reverted: BondCapExceeded(100001, 100000) |
| Safe stand-in lowers cap to 20,000 | [0xb46486b9…](https://sepolia.etherscan.io/tx/0xb46486b9cdc4d3b9a630f145b04d497a6e1aa6da9ba7aa248fcb2b3495ca5c43) | Success: cap 100,000 -> 20,000 |
| Safe stand-in tries to raise cap | [0x47ef7795…](https://sepolia.etherscan.io/tx/0x47ef7795ede0d630897b6de6831118ad4dc8195e9b9091fdf1d6916c19cdff58) | Reverted: NotGovernance() |
| Safe stand-in tries to lower cap below bonded | [0x39c3a4fe…](https://sepolia.etherscan.io/tx/0x39c3a4fe62a036180df2284c1547af5633c5532f32da3e7c619054eb681262e3) | Reverted: CapBelowTotalBonded(5000, 10000) |
| Over lowered cap: additional 10,001 | [0x75c91e7b…](https://sepolia.etherscan.io/tx/0x75c91e7b83c52a81c548b8c3ee6be201ad04ed03998df17c6cd9636902ce00af) | Reverted: BondCapExceeded(20001, 20000) |
| Direct slash request by Safe stand-in | eth_call only | Reverted: NotSlasher() |
| Timelock slash request above 50% | eth_call only | Reverted: InvalidSlashBps() |
| Schedule 50% slash request | [0x682a48e8…](https://sepolia.etherscan.io/tx/0x682a48e801705c1ceca28424b614bef904d26701fd91d333f9e03a4c5b721237) | Success: timelock delay 30 seconds |
| Execute 50% slash request | [0x0be24bd4…](https://sepolia.etherscan.io/tx/0x0be24bd43b4783ff3b73a769bdc74aae8657bf074e1d140d4bb0f520c8661927) | Success: executed through TimelockController |
| Schedule slash execution | [0x4034da7d…](https://sepolia.etherscan.io/tx/0x4034da7d8ff2bc8e6c7022c11aff8b21059466b340ba4229f6b960418177b61c) | Success: timelock delay 30 seconds |
| Early slash execution during notice | [0xe713b5cd…](https://sepolia.etherscan.io/tx/0xe713b5cd1fc8bb347a3dc636c25dfad5aed3c1fa960841c2ff9db426f4ad25dc) | Reverted: SlashNoticeActive(uint64) |

## Timings and fork

Slash 0 (50%) was requested on public Sepolia at 2026-12-31 17:07:12 CET. It becomes executable at 2027-01-03 17:07:12 CET and expires after 2027-01-10 17:07:12 CET. It is still pending on public Sepolia. The timelock operation for executing it is ready, but the registry rejects execution until the notice ends.

Only on a local Anvil fork of Sepolia block 12450039: advanced time by 3 days and executed the same slash through the timelock. 5,000 mock EPH moved to insurance, 5,000 remained bonded, and total supply stayed 1,000,000,000. The fork also confirmed that execution before the notice ends and after the 7-day window reverts, and that an executed slash cannot be executed again.

Current public Sepolia balances: registry 10000 mock EPH, insurance 0 mock EPH. Bond cap: 20000. Total supply: 1000000000.

All 24 public transactions were checked on chain 11155111. Total fees: 0.000054999772940615 Sepolia ETH. Remaining balance: 0.049945000227059385 Sepolia ETH.

## What this does not cover

The public test used a mock token and an EOA instead of a real multisig Safe, and a shortened timelock delay. Final slash execution was demonstrated only on a local fork. This is not an independent security review.
