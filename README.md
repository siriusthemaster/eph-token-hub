# $EPH Token Hub: Zero Burn Economic Layer

Author: Sirius (@siriusthemaster)

A local, unified implementation of the zero burn $EPH economic layer and a simple
single-file Token Hub UX for managing $EPH. Nothing here is deployed; the
contracts are a pre-mainnet preview and have had no third party review.

Supply policy: **0% Burn / 100% Real Yield & Collateral**. No contract in this
repository can reduce the $EPH total supply. Slashed operator bonds move in full
to the insurance reserve.

## Live app

- EPH Network (staking, operator bonds, USD / $EPH calculator, live mainnet tier check): https://eph.money/network
- Direct shortcut: https://eph.money/stake

## Index

### Core contracts (6)

| Contract | Pillar | Path |
| --- | --- | --- |
| `EphOperatorBondRegistry` | 1 | `contracts/src/EphOperatorBondRegistry.sol` |
| `EphFeeYieldStakingVault` | 2 | `contracts/src/EphFeeYieldStakingVault.sol` |
| `EphHolderQuotaOracle` | 3 | `contracts/src/EphHolderQuotaOracle.sol` |
| `EphInsuranceReserveVault` | 4 | `contracts/src/EphInsuranceReserveVault.sol` |
| `EphFeeRouter` | Split + Buyback | `contracts/src/EphFeeRouter.sol` |
| `EphV4HookZap` | Uniswap v4 Hook Zap | `contracts/src/EphV4HookZap.sol` |

### Protocol operator-bond modules (8)

Each folder under `modules/` is the separate $EPH economic layer of one protocol
reference. Every module keeps its own Foundry project; install forge-std into its
`lib/` (or the `contracts/lib/` next to its `foundry.toml`) before running `forge test`.

| Module | Main contract | Role |
| --- | --- | --- |
| [`modules/stark-innocence-verifier`](modules/stark-innocence-verifier/README.md) | `EphProverBondMarket` | Slashable $EPH collateral for innocence-proof provers |
| [`modules/eip8571-pq-stealth-keystore`](modules/eip8571-pq-stealth-keystore/README.md) | `EphKeystoreSyncRelayerBond` | Bonded relayers mirroring keystore stealth epoch records L1 to L2 |
| [`modules/hegota-8141-stealth-paymaster`](modules/hegota-8141-stealth-paymaster/README.md) | `Eph8141PaymasterBond` | Slashable $EPH bonds for EIP-8141 stealth paymasters and inclusion sponsors |
| [`modules/xmss-stateless-stealth-signer`](modules/xmss-stateless-stealth-signer/README.md) | `EphXmssWitnessBond` | Slashable bonds for XMSS leaf-index witnesses |
| [`modules/kohaku-private-agent-stack`](modules/kohaku-private-agent-stack/README.md) | `EphPrivacySettlementHub` | Economic settlement for the private AI agent payment stack |
| [`modules/leanpcs-stealth`](modules/leanpcs-stealth/README.md) | `EphLeanPcsAggregatorBond` | Bonds for leanPCS proof aggregators and gas-note batchers |
| [`modules/private-agent-mandates`](modules/private-agent-mandates/README.md) | `EphMandateGuardBond` | Bonds for policy provers and relayers of private agent mandates |
| [`modules/pq-escape`](modules/pq-escape/README.md) | `EphEscapeWatchtowerBond` | Pre-bonded watchtowers for emergency escape commit and reveal |

## Quickstart (4 steps)

```bash
# 1. Build and test the contracts
forge build && forge test

# 2. Run static analysis (must exit 0)
slither . --fail-high

# 3. Start the local Anvil demo (deploys MockEPH + all contracts, seeds fees)
./scripts/run-local-anvil-demo.sh

# 4. Open the Token Hub and click through Simulation mode
xdg-open app/bundle/eph-token-hub.html
```

App development:

```bash
cd app && npm install && npx vitest run && npx vite build
cp dist/index.html bundle/eph-token-hub.html
```

## Architecture

Target token: $EPH on Ethereum mainnet, `0xc1A5D2A623C44408553Fe720570530e1710b9F46`.
Every contract takes `IERC20 ephToken` in its constructor. `MockEPH` is the local
stand-in for Foundry tests and the Anvil demo.

| Contract | Pillar | Role |
| --- | --- | --- |
| `EphOperatorBondRegistry` | 1 | Mandatory slashable $EPH bonds for 5 roles: RELAYER_8141_7702, PIR_NODE, ZK_PROVER_ASP, KEYSTORE_SYNC_RELAYER, XMSS_WITNESS. Minimum bonds 5,000 / 5,000 / 10,000 / 5,000 / 5,000 $EPH. 7 day unbonding. Slashing sends 100% of slashed $EPH to the insurance reserve. |
| `EphFeeYieldStakingVault` | 2 | Stake $EPH in FLEXIBLE (0 days, 1.0x), LOCK_90D (90 days, 1.5x), LOCK_365D (365 days, 2.0x). Dual Synthetix style accumulator for ETH fee yield and $EPH buyback and stake rewards, split by lock weight. |
| `EphHolderQuotaOracle` | 3 | Tier from staked + bonded $EPH. Tier 0 Standard (0%), Tier 1 Builder (>= 2,000, 25%), Tier 2 Wallet (>= 10,000, 60%), Tier 3 Swarm (>= 100,000, 100%, 0-fee relayer). PIR quotas 50 / 500 / 5,000 / 50,000 per day. |
| `EphInsuranceReserveVault` | 4 | Receives slashed bonds, the 10% fee reserve and ETH. Compensation claims are guardian or governance gated, timelocked 2 days, capped at 10% of the vault per claim. |
| `EphFeeRouter` | Split | 40% operator pool, 50% staker vault, 10% insurance reserve. Constructor enforces the three shares sum to 10,000 bps. Rounding dust goes to insurance. |

Flow:

1. Protocol fees (stealth sweeps, private-x402 agent payments, PIR queries, innocence proofs) enter `EphFeeRouter`.
2. The router splits them 40/50/10 between the operator pool, stakers and insurance.
3. Operators post bonds in `EphOperatorBondRegistry`. A slash moves the slashed amount to `EphInsuranceReserveVault`.
4. `EphHolderQuotaOracle` reads staked and bonded balances to quote fee discounts and quotas.

## Token Hub UX

`app/bundle/eph-token-hub.html` is a single offline file. It has two modes:

- **Simulation mode**: an in-browser model of the contracts, saved in localStorage, with buttons to simulate fee inflow and advance time.
- **Wallet mode**: MetaMask or any EIP-1193 wallet on Ethereum Mainnet (chainId 1) or Local Anvil (chainId 31337). Reads and writes go only through the injected wallet. Contract addresses are pasted into the panel.

Five sections: Overview, Stake and Earn, Quota and Savings Calculator, Operator Bonds, Insurance and Transparency.

Adopted UX rules:

- Every disabled action button shows the exact reason next to it.
- One status line per action flow that only moves forward: Ready, Approving, Submitting, Confirmed, or Failed.
- Confirmed activity is saved in localStorage. Failed actions never add a history row.
- Content Security Policy allows no network connections (`connect-src 'none'`). The only external URLs are the paired Etherscan and Sourcify links for $EPH.

## Uniswap v4 Hook Zap & Buyback-and-Stake

`EphV4HookZap` routes every ETH zap and protocol fee buyback directly through the live Ethereum mainnet Uniswap v4 `$EPH` hook pool (preserving the 2% Uniswap v4 hook fee flywheel with **0% burn**):

- **PoolManager:** `0x000000000004444c5dc75cB358380D2e3dE08A90`
- **PoolId:** `0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243`
- **PoolKey:** `currency0 = address(0)` (ETH), `currency1 = 0xc1A5D2A623C44408553Fe720570530e1710b9F46` ($EPH), `fee = 0` (hook-managed 2% fee), `tickSpacing = 60`, `hooks = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc`
- **Path A (`zapEthAndStake` / `zapEthAndBond`):** Accepts native ETH, swaps ETH -> $EPH via `PoolManager.unlock` -> `swap` -> `settle` -> `take` with `minEphOut` slippage guard, `deadline` and `ReentrancyGuard`, then atomically stakes via `stakeFor` or bonds via `bondFor` for `msg.sender`.
- **Path B (`EphFeeRouter.routeEthFeesWithBuyback`):** Converts ETH protocol fees (stealth sweeps, private-x402 AI agents, PIR queries, innocence proofs) into $EPH via the exact same live Uniswap v4 hook pool with `minEphOut` slippage guard, then distributes 100% of acquired $EPH across operators, stakers and insurance reserve with 0% burn.

Run the live Ethereum mainnet-fork verification:

```bash
forge test --match-contract EphV4HookZapMainnetForkTest --fork-url "https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY" -vv
```

## Verification

- `forge test`: unit, fuzz (512 runs) and stateful invariant tests (64 runs, depth 32).
- `scripts/ci-fuzz-seed.sh`: runs the suite with the fuzz seed set from the commit SHA.
- Invariants: total supply constant, zero balance at `0x0` and `0x...dEaD`, conservation of $EPH across holders and contracts, contract balances match accounting, slashing fully reaches insurance, rewards never exceed notified rewards, tier monotonicity.
- `slither . --fail-high`.
- `npx vitest run` in `app/`.

## $EPH token links

- Etherscan: https://etherscan.io/token/0xc1A5D2A623C44408553Fe720570530e1710b9F46
- Sourcify: https://repo.sourcify.dev/contracts/full_match/1/0xc1A5D2A623C44408553Fe720570530e1710b9F46/

## What proofs and tests do not cover

- Unit, fuzz and stateful invariant tests run against `MockEPH` and `MockPoolManagerV4` on a local EVM. Mainnet-fork tests (`EphV4HookZapMainnetForkTest`) execute against the live Ethereum mainnet `$EPH` token and Uniswap v4 `PoolManager` at the forked block, which does not guarantee future liquidity depth, price impact, or hook upgrades.
- Callers must supply a realistic off-chain-quoted `minEphOut` and tight `deadline` to `zapEthAndStake`, `zapEthAndBond`, and `routeEthFeesWithBuyback`; setting `minEphOut = 1` in production exposes swaps to MEV sandwiching.
- Tests do not cover compromise of governance, guardian or slasher keys, nor the quality of off-chain evidence behind a slash.
- The oracle counts only staked and bonded $EPH, not $EPH held loosely in a wallet.
- Yield depends on real protocol fee inflow. No yield level is guaranteed.
- Simulation mode is a browser model, not chain execution.
- Slither is static analysis, not a formal proof.
- No third party review of these contracts is claimed.
