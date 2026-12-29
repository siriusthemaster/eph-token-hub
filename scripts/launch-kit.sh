#!/usr/bin/env bash
set -euo pipefail

# EPH Network Mainnet Launch Kit
# Default mode: dry-run (NEVER broadcasts to a real network without explicit opt-in guards).
#
# Usage:
#   ./scripts/launch-kit.sh dry-run           (default; simulates deploy on mainnet fork, emits JSON)
#   ./scripts/launch-kit.sh fork-rehearse     (starts local Anvil mainnet fork, deploys, verifies JSON & invariants + live v4 smoke)
#   ./scripts/launch-kit.sh verify            (verifies all 6 contracts on Etherscan + Sourcify from manifest JSON)
#   ./scripts/launch-kit.sh mainnet-deploy --broadcast   (requires EPH_ALLOW_BROADCAST=true + EPH_CONFIRM_MAINNET_DEPLOY=DEPLOY-EPH-MAINNET-ZERO-BURN)

MODE="${1:-dry-run}"
shift || true

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

export PATH="$HOME/.foundry/bin:$HOME/.local/bin:$PATH"
mkdir -p deployments

RPC_URL="${ETH_MAINNET_RPC_URL:-}"
if [ -z "$RPC_URL" ] && [ -n "${ALCHEMY_API_KEY:-}" ]; then
  RPC_URL="https://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
fi

verify_all() {
  local manifest="${EPH_DEPLOY_OUT:-deployments/mainnet-addresses.json}"
  if [ ! -f "$manifest" ]; then
    echo "ERROR: manifest not found: $manifest" >&2
    exit 1
  fi

  local eph pm hook gov ins stk bnd rtr orc zap op_bps st_bps ins_bps
  eph=$(jq -r '.ephToken' "$manifest")
  pm=$(jq -r '.poolManager' "$manifest")
  hook=$(jq -r '.canonicalHook' "$manifest")
  gov=$(jq -r '.governance' "$manifest")
  ins=$(jq -r '.insuranceReserveVault' "$manifest")
  stk=$(jq -r '.feeYieldStakingVault' "$manifest")
  bnd=$(jq -r '.operatorBondRegistry' "$manifest")
  rtr=$(jq -r '.feeRouter' "$manifest")
  orc=$(jq -r '.holderQuotaOracle' "$manifest")
  zap=$(jq -r '.v4HookZap' "$manifest")
  op_bps=$(jq -r '.operatorBps' "$manifest")
  st_bps=$(jq -r '.stakerBps' "$manifest")
  ins_bps=$(jq -r '.insuranceBps' "$manifest")

  local args_ins args_stk args_bnd args_rtr args_orc args_zap
  args_ins=$(cast abi-encode "constructor(address,address)" "$eph" "$gov")
  args_stk=$(cast abi-encode "constructor(address,address)" "$eph" "$gov")
  args_bnd=$(cast abi-encode "constructor(address,address,address)" "$eph" "$ins" "$gov")
  args_rtr=$(cast abi-encode "constructor(address,address,address,address,uint16,uint16,uint16)" "$eph" "$stk" "$ins" "$gov" "$op_bps" "$st_bps" "$ins_bps")
  args_orc=$(cast abi-encode "constructor(address,address)" "$stk" "$bnd")
  args_zap=$(cast abi-encode "constructor(address,address,address,address,(address,address,uint24,int24,address))" "$pm" "$eph" "$stk" "$bnd" "(0x0000000000000000000000000000000000000000,$eph,0,60,$hook)")

  local targets=(
    "$ins|contracts/src/EphInsuranceReserveVault.sol:EphInsuranceReserveVault|$args_ins"
    "$stk|contracts/src/EphFeeYieldStakingVault.sol:EphFeeYieldStakingVault|$args_stk"
    "$bnd|contracts/src/EphOperatorBondRegistry.sol:EphOperatorBondRegistry|$args_bnd"
    "$rtr|contracts/src/EphFeeRouter.sol:EphFeeRouter|$args_rtr"
    "$orc|contracts/src/EphHolderQuotaOracle.sol:EphHolderQuotaOracle|$args_orc"
    "$zap|contracts/src/EphV4HookZap.sol:EphV4HookZap|$args_zap"
  )

  for entry in "${targets[@]}"; do
    IFS='|' read -r addr contract cargs <<< "$entry"
    echo "=== Verifying $contract @ $addr ==="
    if [ -n "${ETHERSCAN_API_KEY:-}" ]; then
      forge verify-contract --chain-id 1 --verifier etherscan --watch         --etherscan-api-key "$ETHERSCAN_API_KEY"         --constructor-args "$cargs"         "$addr" "$contract"
    else
      echo "SKIP Etherscan (ETHERSCAN_API_KEY not set)"
    fi
    forge verify-contract --chain-id 1 --verifier sourcify       --constructor-args "$cargs"       "$addr" "$contract"
  done
}

case "$MODE" in
  dry-run)
    if [ -z "$RPC_URL" ]; then
      echo "ERROR: set ETH_MAINNET_RPC_URL or ALCHEMY_API_KEY" >&2
      exit 1
    fi
    EPH_ALLOW_BROADCAST=false     EPH_DEPLOY_OUT="${EPH_DEPLOY_OUT:-deployments/dryrun-addresses.json}"       forge script contracts/script/DeployEphNetworkMainnet.s.sol:DeployEphNetworkMainnet       --fork-url "$RPC_URL" -vv
    ;;

  fork-rehearse)
    if [ -z "$RPC_URL" ]; then
      echo "ERROR: set ETH_MAINNET_RPC_URL or ALCHEMY_API_KEY" >&2
      exit 1
    fi
    PORT="${ANVIL_PORT:-18545}"
    MANIFEST="${EPH_DEPLOY_OUT:-deployments/rehearsal-mainnet-fork.json}"
    ANVIL_LOG="/tmp/eph-launch-rehearsal-anvil.log"
    anvil --fork-url "$RPC_URL" --port "$PORT" --chain-id 1 --silent > "$ANVIL_LOG" 2>&1 &
    ANVIL_PID=$!
    trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT

    for _ in $(seq 1 40); do
      if cast chain-id --rpc-url "http://127.0.0.1:$PORT" >/dev/null 2>&1; then
        break
      fi
      sleep 0.25
    done

    # Disposable Anvil account #0 (never used on any real network)
    ANVIL_PK="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    ANVIL_ADDR="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

    echo "=== Step 1: CREATE2 Deploy on Local Anvil Mainnet Fork ==="
    EPH_ALLOW_BROADCAST=true     EPH_FORK_REHEARSAL=true     EPH_CONFIRM_FORK_REHEARSAL="ANVIL-FORK-REHEARSAL-ONLY"     EPH_DEPLOYER="$ANVIL_ADDR"     EPH_GOVERNANCE="$ANVIL_ADDR"     EPH_DEPLOY_OUT="$MANIFEST"       forge script contracts/script/DeployEphNetworkMainnet.s.sol:DeployEphNetworkMainnet       --rpc-url "http://127.0.0.1:$PORT"       --private-key "$ANVIL_PK"       --broadcast -vv

    echo "=== Step 2: Post-Deploy Invariant & Live v4 Hook Smoke Check ==="
    EPH_DEPLOY_OUT="$MANIFEST"     EPH_FORK_SMOKE=true       forge script contracts/script/VerifyPostDeployMainnet.s.sol:VerifyPostDeployMainnet       --rpc-url "http://127.0.0.1:$PORT" -vv

    echo "=== Step 3: Manifest Preview ($MANIFEST) ==="
    jq . "$MANIFEST"
    ;;

  verify)
    verify_all
    ;;

  mainnet-deploy)
    BROADCAST_FLAG=""
    EXTRA_ARGS=()
    for arg in "$@"; do
      if [ "$arg" = "--broadcast" ]; then
        BROADCAST_FLAG="--broadcast"
      else
        EXTRA_ARGS+=("$arg")
      fi
    done
    if [ "$BROADCAST_FLAG" != "--broadcast" ] ||        [ "${EPH_ALLOW_BROADCAST:-false}" != "true" ] ||        [ "${EPH_CONFIRM_MAINNET_DEPLOY:-}" != "DEPLOY-EPH-MAINNET-ZERO-BURN" ]; then
      echo "REFUSED: mainnet-deploy requires --broadcast, EPH_ALLOW_BROADCAST=true, and EPH_CONFIRM_MAINNET_DEPLOY=DEPLOY-EPH-MAINNET-ZERO-BURN" >&2
      exit 1
    fi
    if [ -z "$RPC_URL" ]; then
      echo "ERROR: set ETH_MAINNET_RPC_URL or ALCHEMY_API_KEY" >&2
      exit 1
    fi
    MANIFEST="${EPH_DEPLOY_OUT:-deployments/mainnet-addresses.json}"
    forge script contracts/script/DeployEphNetworkMainnet.s.sol:DeployEphNetworkMainnet       --rpc-url "$RPC_URL"       --broadcast       ${ETHERSCAN_API_KEY:+--verify --verifier etherscan --etherscan-api-key "$ETHERSCAN_API_KEY"}       "${EXTRA_ARGS[@]}"
    EPH_DEPLOY_OUT="$MANIFEST" verify_all
    EPH_DEPLOY_OUT="$MANIFEST"       forge script contracts/script/VerifyPostDeployMainnet.s.sol:VerifyPostDeployMainnet       --rpc-url "$RPC_URL" -vv
    ;;

  *)
    echo "Unknown mode: $MODE (expected: dry-run | fork-rehearse | verify | mainnet-deploy)" >&2
    exit 1
    ;;
esac
