# $EPH Token Hub: Zero-Burn Economic Layer

Author: Sirius (@siriusthemaster)

A unified, audit-ready implementation of the zero-burn `$EPH` economic layer, Uniswap v4 Hook Zap & Buyback adapter, 8 protocol operator-bond modules, and an offline single-file Token Hub UX. Nothing in this repository is deployed to Ethereum mainnet yet; the contracts are pre-mainnet and scheduled for external security review (Sayfer).

Supply policy: **0% Burn / 100% Real Yield & Collateral**. No contract in this repository can reduce the `$EPH` total supply or send tokens to `0x0` / `0x...dEaD`. Slashed operator bonds move 100% to the protocol-owned insurance reserve.

## Live App

- EPH Network (staking, operator bonds, USD / `$EPH` calculator, live mainnet tier check): https://eph.money/network
- Direct shortcut: https://eph.money/stake

## Architecture (6 Core Contracts — Sayfer Audit Scope)

```text
                        Native ETH (Relayer / x402 AI Agents / Users)
                                             │
                 ┌───────────────────────────┴───────────────────────────┐
                 │ Path A (1-Click Zap)                                  │ Path B (Protocol Fees)
                 ▼                                                       ▼
        ┌───────────────────┐    unlock/swap/settle/take       ┌───────────────────┐
        │   EphV4HookZap    │◄────────────────────────────────►│ Uniswap v4 Pool   │
        │  (0% Burn Adapter)│   PoolId 0x5a48...d243 (2% Hook) │ ETH / $EPH (v4)   │
        └────┬─────────┬────┘                                  └─────────▲─────────┘
             │         │                                                 │ buyback
   stakeFor()│         │bondFor()                                        │
             ▼         ▼                                       ┌─────────┴─────────┐
  ┌──────────────────┐ ┌─────────────────────────┐             │   EphFeeRouter    │
  │ EphFeeYield      │ │ EphOperatorBondRegistry │             │  40/50/10 Split   │
  │ StakingVault     │ │  (5 Operator Roles,     │             │  (0% Burn, Dust   │
  │ (FLEX/90D/365D)  │ │   7d Unbond, Slashable) │             │   -> Insurance)   │
  └────┬────────▲────┘ └────┬───────────────┬────┘             └───┬──────┬──────┬─┘
       │        │           │               │                      │50%   │40%   │10%
       │        │           │ 100% slashed  │                      │      │      │
       │        │           │               ▼                      │      ▼      ▼
       │        │           │    ┌──────────────────────────┐      │  Operator  ┌──────────────────────────┐
       │        └───────────┼────┤  (staker yield in ETH &  │◄─────┘   Pool     │ EphInsuranceReserveVault │
       │                    │    │   bought-back $EPH)      │                   │ (2d Timelock, 10% Cap)   │
       ▼                    ▼    └──────────────────────────┘                   └──────────────────────────┘
  ┌──────────────────────────────┐
  │    EphHolderQuotaOracle      │  Reads staked + bonded $EPH
  │  Tiers 0/1/2/3 (0-100% Disc) │  -> Relayer discounts & daily PIR quotas
  └──────────────────────────────┘
```

Target token: `$EPH` on Ethereum mainnet, `0xc1A5D2A623C44408553Fe720570530e1710b9F46`. Every contract takes `IERC20 ephToken` in its constructor; `MockEPH` is used only in local tests and Anvil demos.

### Core Contracts Table (6)

| Contract | Pillar | Path | Deploy Gas | Bytecode (B) | Role |
| --- | --- | --- | ---: | ---: | --- |
| `EphOperatorBondRegistry` | 1 | `contracts/src/EphOperatorBondRegistry.sol` | 1,807,703 | 7,996 | Mandatory slashable `$EPH` bonds for 5 roles (5k/5k/10k/5k/5k min), 7d unbond, 100% slashed -> insurance. |
| `EphFeeYieldStakingVault` | 2 | `contracts/src/EphFeeYieldStakingVault.sol` | 1,992,266 | 9,153 | Dual ETH + `$EPH` Synthetix-style accumulator across FLEXIBLE (1.0x), LOCK_90D (1.5x), LOCK_365D (2.0x), `1 EPH` undistributed release floor. |
| `EphHolderQuotaOracle` | 3 | `contracts/src/EphHolderQuotaOracle.sol` | 457,908 | 2,177 | Stateless view oracle reading `staked + bonded`: Tier 0 (0%), Tier 1 >=2k (25%), Tier 2 >=10k (60%), Tier 3 >=100k (100% / 0-fee relayer). |
| `EphInsuranceReserveVault` | 4 | `contracts/src/EphInsuranceReserveVault.sol` | 1,746,969 | 7,948 | Receives 100% slashed bonds + 10% fee reserve (ETH & `$EPH`). Claims gated by guardian/governance, 2d timelock, 10% per-claim cap. |
| `EphFeeRouter` | Split + Buyback | `contracts/src/EphFeeRouter.sol` | 1,699,234 | 8,292 | Immutable 40/50/10 split (sum == 10,000 bps, `SUPPLY_REDUCTION_BPS = 0`). Routes ETH, `$EPH`, or Uniswap v4 ETH->`$EPH` buyback fees. |
| `EphV4HookZap` | v4 Hook Zap | `contracts/src/EphV4HookZap.sol` | 1,743,618 | 9,038 | Atomic ETH -> `$EPH` via live Uniswap v4 hook pool -> `stakeFor` / `bondFor` / `EphFeeRouter` buyback with `_unlockPending` guard, `minEphOut`, `deadline`. |

Supporting libraries/utilities: `contracts/src/libraries/SafeTransferLib.sol`, `contracts/src/utils/ReentrancyGuard.sol`, `contracts/src/interfaces/IPoolManagerV4.sol`, `contracts/src/interfaces/IERC20.sol`.

### Protocol Operator-Bond Modules (8)

Each folder under `modules/` is the separate `$EPH` economic layer of one protocol reference. Every module keeps its own Foundry project; install `forge-std` into its `lib/` (or `contracts/lib/` next to its `foundry.toml`) before running `forge test`.

| Module | Main Contract | Role |
| --- | --- | --- |
| [`modules/stark-innocence-verifier`](modules/stark-innocence-verifier/README.md) | `EphProverBondMarket` | Slashable `$EPH` collateral for innocence-proof provers |
| [`modules/eip8571-pq-stealth-keystore`](modules/eip8571-pq-stealth-keystore/README.md) | `EphKeystoreSyncRelayerBond` | Bonded relayers mirroring keystore stealth epoch records L1 to L2 |
| [`modules/hegota-8141-stealth-paymaster`](modules/hegota-8141-stealth-paymaster/README.md) | `Eph8141PaymasterBond` | Slashable `$EPH` bonds for EIP-8141 stealth paymasters and inclusion sponsors |
| [`modules/xmss-stateless-stealth-signer`](modules/xmss-stateless-stealth-signer/README.md) | `EphXmssWitnessBond` | Slashable bonds for XMSS leaf-index witnesses |
| [`modules/kohaku-private-agent-stack`](modules/kohaku-private-agent-stack/README.md) | `EphPrivacySettlementHub` | Economic settlement for the private AI agent payment stack |
| [`modules/leanpcs-stealth`](modules/leanpcs-stealth/README.md) | `EphLeanPcsAggregatorBond` | Bonds for leanPCS proof aggregators and gas-note batchers |
| [`modules/private-agent-mandates`](modules/private-agent-mandates/README.md) | `EphMandateGuardBond` | Bonds for policy provers and relayers of private agent mandates |
| [`modules/pq-escape`](modules/pq-escape/README.md) | `EphEscapeWatchtowerBond` | Pre-bonded watchtowers for emergency escape commit and reveal |

## Live Uniswap v4 `$EPH` Hook Pool Parameters

`EphV4HookZap` routes every ETH zap and protocol fee buyback directly through the live Ethereum mainnet Uniswap v4 `$EPH` hook pool (preserving the 2% Uniswap v4 hook fee flywheel with **0% burn**):

- **PoolManager:** `0x000000000004444c5dc75cB358380D2e3dE08A90`
- **PoolId:** `0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243` (verified `keccak256(abi.encode(PoolKey))`)
- **PoolKey:**
  - `currency0 = address(0)` (native ETH)
  - `currency1 = 0xc1A5D2A623C44408553Fe720570530e1710b9F46` (`$EPH`)
  - `fee = 0` (hook-managed 2% fee)
  - `tickSpacing = 60`
  - `hooks = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc`

## Gas Snapshot (Core Functions, Solc 0.8.28 / Prague / 10,000 runs)

| Contract | Function | Median Gas | Avg Gas |
| --- | --- | ---: | ---: |
| `EphFeeYieldStakingVault` | `stake` | 241,294 | 228,526 |
| `EphFeeYieldStakingVault` | `unstake` | 31,438 | 60,582 |
| `EphFeeYieldStakingVault` | `claimRewards` | 43,308 | 61,980 |
| `EphOperatorBondRegistry` | `bond` | 134,056 | 120,640 |
| `EphOperatorBondRegistry` | `requestUnbond` | 74,241 | 74,259 |
| `EphOperatorBondRegistry` | `completeUnbond` | 28,936 | 29,149 |
| `EphOperatorBondRegistry` | `slashOperator` | 170,141 | 118,699 |
| `EphFeeRouter` | `routeEthFees` | 195,543 | 159,253 |
| `EphFeeRouter` | `routeEphFees` | 321,080 | 294,308 |
| `EphFeeRouter` | `routeEthFeesWithBuyback` | 358,981 | 460,895 |
| `EphFeeRouter` | `withdrawOperatorPool` | 46,777 | 52,574 |
| `EphV4HookZap` | `zapEthAndStake` | 343,731 | 353,605 |
| `EphV4HookZap` | `zapEthAndBond` | 281,749 | 316,608 |
| `EphHolderQuotaOracle` | `quoteFee` / `getQuota` | 11,998 | 11,888 |
| `EphInsuranceReserveVault` | `queueClaim` / `executeClaim` | 123,053 / 38,473 | 103,518 / 48,784 |

## Reproduction & Verification Commands (4 Steps)

```bash
# 1. Unit, regression, commit-SHA fuzz (512 runs x 12 = 6,144), and stateful invariants (12 invariants)
./scripts/ci-fuzz-seed.sh --no-match-path "contracts/test/EphV4HookZap.fork.t.sol"

# 2. Static analysis (must exit 0 with 0 High and 0 Medium findings)
slither . --fail-medium

# 3. Live Ethereum mainnet-fork tests against live Uniswap v4 $EPH pool (0x5a48...d243)
forge test --match-contract EphV4HookZapMainnetForkTest \
  --fork-url "https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY" -vv

# 4. Pre-mainnet launch kit: dry-run (default) or local Anvil mainnet-fork rehearsal (NO mainnet broadcast)
./scripts/launch-kit.sh dry-run
./scripts/launch-kit.sh fork-rehearse

# 5. Symbolic checks (Halmos)
FOUNDRY_PROFILE=halmos halmos --contract EphHalmos --function check_ --solver-timeout-assertion 120000
```

Local Anvil demo & offline Token Hub UX:

```bash
./scripts/run-local-anvil-demo.sh
cd app && npm install && npx vitest run && npx vite build
cp dist/index.html bundle/eph-token-hub.html
```

## Enforced Security Invariants (12 Stateful Invariants)

1. **Zero supply reduction:** `eph.totalSupply()` is constant; `0x0` and `0x...dEaD` balances remain `0`.
2. **Global `$EPH` conservation:** sum of balances across all actors and all 6 contracts equals `totalSupply()`.
3. **Exact vault & registry solvency:** contract balances cover `totalBonded`, `totalStaked + reservedEphRewards + undistributedEph`, `totalSlashedEPH + totalFeeReserveEPH - totalClaimsPaid`, and `operatorPoolEph`.
4. **100% slash routing:** every slashed wei moves from `EphOperatorBondRegistry` to `EphInsuranceReserveVault`.
5. **Reward solvency:** claimed + accrued ETH and `$EPH` rewards never exceed notified rewards.
6. **Streaming & dust-stake protection:** notified rewards stream linearly over `REWARD_DURATION` (7 days) with remainder carry, undistributed rewards do not release below `MIN_UNDISTRIBUTED_RELEASE_WEIGHT` (`1 EPH`), and `FLEXIBLE` stake requires `TIER_WARMUP` (7 days) before counting toward holder tiers.
7. **Cumulative reserve cap & two-step governance:** `EphInsuranceReserveVault` caps payouts at 10% per 7-day `CLAIM_WINDOW`; governance transfers require two-step acceptance and rotate derived roles when unchanged.
8. **Canonical hook pin & balance-delta checks:** `EphV4HookZap` pins `CANONICAL_EPH_HOOK` and checks `take` by balance delta; `EphFeeRouter` checks buyback ETH spent and `$EPH` received by balance deltas.
7. **Tier & discount monotonicity:** `tierOf`, `discountBps`, `pirQuota`, and `priorityLane` are non-decreasing in `staked + bonded`.
8. **Zero residual zap balances:** `EphV4HookZap` holds `0` ETH and `0` `$EPH` at rest.
9. **Zap accounting parity:** `totalEthZapped` and `totalEphAcquired` match ghost totals.
10. **Zero residual approvals:** `EphFeeRouter`, `EphOperatorBondRegistry`, and `EphV4HookZap` reset all ERC-20 allowances to `0` after every call.
11. **Clean unbond timestamps:** `unbondAvailableAt[op][role] == 0` whenever `unbondingOf[op][role] == 0` (including after a 100% slash of a pending unbond).
12. **Callback exclusivity:** `EphV4HookZap.unlockCallback` requires both `msg.sender == poolManager` and active `_unlockPending` state.

## Token Hub Offline UX

`app/bundle/eph-token-hub.html` is a single offline file with Simulation mode (in-browser model + localStorage) and Wallet mode (EIP-1193 on Mainnet chainId 1 or Local Anvil chainId 31337). Disabled action buttons state their exact reason, status lines move forward-only, failed actions never append phantom history rows, and CSP sets `connect-src 'none'`.

## `$EPH` Token Links

- Etherscan: https://etherscan.io/token/0xc1A5D2A623C44408553Fe720570530e1710b9F46
- Sourcify: https://repo.sourcify.dev/contracts/full_match/1/0xc1A5D2A623C44408553Fe720570530e1710b9F46/

## What Proofs and Tests Do Not Cover

- **Local mocks vs. future mainnet state:** Unit, fuzz, and invariant tests run against `MockEPH` and `MockPoolManagerV4`. Mainnet-fork tests and `DeployEphNetworkMainnet.s.sol` dry-runs execute against Ethereum mainnet state at the forked block, which does not guarantee future pool liquidity, price impact, or hook behavior.
- **MEV & slippage quoting:** Callers must pass a realistic off-chain-quoted `minEphOut` and tight `deadline` to `zapEthAndStake`, `zapEthAndBond`, and `routeEthFeesWithBuyback`; passing `minEphOut = 1` in production exposes swaps to sandwich attacks.
- **Privileged key security:** Tests do not cover compromise of `governance`, `guardian`, or `slasher` keys, nor off-chain verification of slashing evidence. Production mainnet deployment should place `governance` behind a multisig with timelock.
- **Non-fee-on-transfer ERC-20 assumption:** `SafeTransferLib.pullExact` assumes a standard ERC-20 without transfer fees (which mainnet `$EPH` is).
- **Staked/bonded oracle scope:** `EphHolderQuotaOracle` counts only staked and bonded `$EPH`, not liquid wallet balances.
- **Verification scope:** Slither static analysis exits with 0 High and 0 Medium findings; Halmos symbolic checks pass 53 of 57 properties with 0 counterexamples and 4 solver timeouts (including `check_staking_depositRedeem_noFreeValue_90d`, the two `EphReserveWindowHalmos` window-cap checks, and the standalone math check in `EphStreamMathHalmos`). External third-party security review is pending prior to mainnet broadcast.
