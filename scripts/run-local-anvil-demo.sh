#!/usr/bin/env bash
# 1-command local Anvil demo for the zero burn $EPH economic layer.
# Starts a local Anvil node (chainId 31337), deploys MockEPH plus the 5 contracts,
# seeds the demo wallet and a fee inflow, and prints the deployed addresses.
# Local only: never broadcasts to a public network.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.foundry/bin:$PATH"
PORT="${ANVIL_PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
LOG="$ROOT/anvil-demo.log"

cd "$ROOT"
forge build >/dev/null

if cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then
  echo "Using Anvil already listening on $RPC"
  STARTED=0
else
  anvil --port "$PORT" --chain-id 31337 --silent >"$LOG" 2>&1 &
  ANVIL_PID=$!
  STARTED=1
  for _ in $(seq 1 50); do
    cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break
    sleep 0.2
  done
fi

# Default Anvil account 0, local test key only.
KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
OUT="$(forge script contracts/script/DeployLocal.s.sol:DeployLocal --rpc-url "$RPC" --broadcast --private-key "$KEY" 2>&1)"
echo "$OUT" | grep -E '^  (MockEPH|Eph|Demo)' || echo "$OUT"

ADDR_FILE="$ROOT/app/bundle/anvil-demo-addresses.txt"
{
  echo "Local Anvil demo addresses (chainId 31337, RPC $RPC)"
  echo "$OUT" | grep -E '^  (MockEPH|Eph|Demo)'
} > "$ADDR_FILE"

cat <<EOF

Open app/bundle/eph-token-hub.html, click "Connect wallet", switch the wallet to
Local Anvil (chainId 31337, RPC $RPC), and paste the addresses above into the
Contract addresses panel. Or use Simulation mode without any wallet.
EOF

if [ "$STARTED" = "1" ]; then
  echo "Anvil running in background with pid $ANVIL_PID (log: anvil-demo.log)."
fi
