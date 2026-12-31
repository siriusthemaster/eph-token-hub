#!/usr/bin/env bash
# Capped bond pilot rehearsal on a local Anvil fork of Sepolia. Never touches a public network.
set -euo pipefail
export PATH="$HOME/.foundry/bin:$PATH"
cd "$(dirname "$0")/.."
PORT=18547
RPC="http://127.0.0.1:$PORT"
D=/workspace/bond-launch-prep/sepolia-throwaway
KS="$D/pilot-sepolia-throwaway"
PW="$D/keystore-password.txt"
OUT=/workspace/bond-launch-prep/hub/deployments/anvil-pilot
mkdir -p "$OUT"
LOG="$OUT/rehearsal.log"
: > "$LOG"

anvil --fork-url https://ethereum-sepolia-rpc.publicnode.com --port "$PORT" --chain-id 31337 --silent > "$OUT/anvil.log" 2>&1 &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 60); do cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 0.25; done
echo "fork chain id (forced local): $(cast chain-id --rpc-url $RPC)" | tee -a "$LOG"
echo "forked sepolia block: $(cast block-number --rpc-url $RPC)" | tee -a "$LOG"

DEPLOYER=$(cast wallet address --keystore "$KS" --password-file "$PW")
# Local-only test wallet for the operator side, generated in memory, never funded on a public chain.
TEST_PK=$(cast wallet new --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"][0]["private_key"])')
TEST=$(cast wallet address --private-key "$TEST_PK")
SAFE=0x52411Ff527c9d9F8d7EC84Aa553D287328111C09
echo "deployer (throwaway) $DEPLOYER" | tee -a "$LOG"
echo "test wallet $TEST" | tee -a "$LOG"

# Fund local accounts on the fork only.
cast rpc anvil_setBalance "$DEPLOYER" 0x56BC75E2D63100000 --rpc-url "$RPC" >/dev/null
cast rpc anvil_setBalance "$TEST" 0x56BC75E2D63100000 --rpc-url "$RPC" >/dev/null
cast rpc anvil_setBalance "$SAFE" 0x56BC75E2D63100000 --rpc-url "$RPC" >/dev/null
cast rpc anvil_impersonateAccount "$SAFE" --rpc-url "$RPC" >/dev/null

send() { # from-mode, then cast args
  local mode="$1"; shift
  if [ "$mode" = safe ]; then
    cast send --rpc-url "$RPC" --unlocked --from "$SAFE" "$@"
  elif [ "$mode" = test ]; then
    cast send --rpc-url "$RPC" --private-key "$TEST_PK" "$@"
  else
    cast send --rpc-url "$RPC" --keystore "$KS" --password-file "$PW" "$@"
  fi
}

gas() { python3 -c 'import json,sys; d=json.load(sys.stdin); d=d.get("data", d); print(int(d["gasUsed"],16))'; }
txh() { python3 -c 'import json,sys; d=json.load(sys.stdin); d=d.get("data", d); print(d["transactionHash"])'; }

echo "== deploy pilot set ==" | tee -a "$LOG"
EPH_ALLOW_BROADCAST=true EPH_DEPLOYER="$DEPLOYER" PILOT_SAFE="$SAFE" PILOT_ALLOWLIST="$DEPLOYER" \
  EPH_DEPLOY_OUT="$OUT/manifest.json" \
  forge script contracts/script/DeployBondPilot.s.sol:DeployBondPilot --rpc-url "$RPC" --broadcast --slow \
  --keystore "$KS" --password-file "$PW" --sender "$DEPLOYER" > "$OUT/deploy.log" 2>&1
cat "$OUT/manifest.json" | tee -a "$LOG"
TOKEN=$(jq -r .token "$OUT/manifest.json")
TL=$(jq -r .timelock "$OUT/manifest.json")
INS=$(jq -r .insuranceReserveVault "$OUT/manifest.json")
REG=$(jq -r .pilotBondRegistry "$OUT/manifest.json")

python3 - "$OUT" <<'PY' | tee -a "$LOG"
import json,sys,glob
out=sys.argv[1]
files=sorted(glob.glob('broadcast/DeployBondPilot.s.sol/31337/run-latest.json'))
d=json.load(open(files[-1]))
tot=0
for t,r in zip(d['transactions'], d['receipts']):
    g=int(r['gasUsed'],16); tot+=g
    print('deploy', t.get('contractName') or '', t.get('function') or 'create', t.get('hash'), 'gas', g, 'status', r.get('status'))
print('deploy total gas', tot)
PY

warp() { cast rpc evm_increaseTime "$1" --rpc-url "$RPC" >/dev/null; cast rpc evm_mine --rpc-url "$RPC" >/dev/null; }

timelock_call() { # target signature [args...]
  local target="$1"; shift
  local data
  data=$(cast calldata "$@")
  local delay=172800
  local r
  r=$(send safe "$TL" "schedule(address,uint256,bytes,bytes32,bytes32,uint256)" "$target" 0 "$data" 0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000 "$delay" --json)
  echo "  schedule tx $(echo "$r" | txh) gas $(echo "$r" | gas)" | tee -a "$LOG"
  if send safe "$TL" "execute(address,uint256,bytes,bytes32,bytes32)" "$target" 0 "$data" 0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000 --json > "$OUT/early.json" 2>"$OUT/early.err"; then
    echo "  ERROR: executed before 48h" | tee -a "$LOG"; exit 1
  else
    echo "  execute before 48h reverted (expected)" | tee -a "$LOG"
  fi
  warp 172800
  r=$(send safe "$TL" "execute(address,uint256,bytes,bytes32,bytes32)" "$target" 0 "$data" 0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000 --json)
  echo "  execute tx $(echo "$r" | txh) gas $(echo "$r" | gas)" | tee -a "$LOG"
}

echo "== timelock accepts governance ==" | tee -a "$LOG"
timelock_call "$REG" "acceptGovernance()"
timelock_call "$INS" "acceptGovernance()"
echo "registry governance $(cast call $REG 'governance()(address)' --rpc-url $RPC)" | tee -a "$LOG"
echo "registry slasher $(cast call $REG 'slasher()(address)' --rpc-url $RPC)" | tee -a "$LOG"
echo "insurance governance $(cast call $INS 'governance()(address)' --rpc-url $RPC)" | tee -a "$LOG"
echo "insurance guardian $(cast call $INS 'guardian()(address)' --rpc-url $RPC)" | tee -a "$LOG"

echo "== mint mock EPH and allowlist test wallet ==" | tee -a "$LOG"
r=$(send deployer "$TOKEN" "mint(address,uint256)" "$TEST" 1000000000000000000000000 --json)
echo "mint tx $(echo "$r" | txh) gas $(echo "$r" | gas)" | tee -a "$LOG"
timelock_call "$REG" "setAllowlisted(address,bool)" "$TEST" true
echo "allowlisted test $(cast call $REG 'allowlisted(address)(bool)' $TEST --rpc-url $RPC)" | tee -a "$LOG"

echo "== outsider cannot bond ==" | tee -a "$LOG"
OUT_PK=$(cast wallet new --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"][0]["private_key"])')
OUTA=$(cast wallet address --private-key "$OUT_PK")
cast rpc anvil_setBalance "$OUTA" 0x56BC75E2D63100000 --rpc-url "$RPC" >/dev/null
cast send --rpc-url "$RPC" --private-key "$OUT_PK" "$TOKEN" "mint(address,uint256)" "$OUTA" 10000000000000000000000 >/dev/null
if cast send --rpc-url "$RPC" --private-key "$OUT_PK" "$REG" "bond(uint8,uint256)" 0 5000000000000000000000 >/dev/null 2>&1; then
  echo "ERROR outsider bonded" | tee -a "$LOG"; exit 1
else
  echo "outsider bond reverted (expected)" | tee -a "$LOG"
fi

echo "== bond 5,000 from test wallet ==" | tee -a "$LOG"
r=$(send test "$TOKEN" "approve(address,uint256)" "$REG" 5000000000000000000000 --json)
echo "approve tx $(echo "$r" | txh) gas $(echo "$r" | gas)" | tee -a "$LOG"
r=$(send test "$REG" "bond(uint8,uint256)" 0 5000000000000000000000 --json)
echo "bond tx $(echo "$r" | txh) gas $(echo "$r" | gas)" | tee -a "$LOG"
echo "totalBonded $(cast call $REG 'totalBonded()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"

echo "== cap: bonding above remaining cap reverts ==" | tee -a "$LOG"
r=$(send test "$TOKEN" "approve(address,uint256)" "$REG" 200000000000000000000000 --json)
if send test "$REG" "bond(uint8,uint256)" 1 96000000000000000000000 --json >/dev/null 2>&1; then
  echo "ERROR cap exceeded" | tee -a "$LOG"; exit 1
else
  echo "bond above cap reverted (expected)" | tee -a "$LOG"
fi

echo "== request slash 50% through timelock ==" | tee -a "$LOG"
timelock_call "$REG" "requestSlash(address,uint8,uint16,bytes32)" "$TEST" 0 5000 0x70696c6f742d72656865617273616c0000000000000000000000000000000000
echo "slashRequestCount $(cast call $REG 'slashRequestCount()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"
echo "totalSlashed before notice $(cast call $REG 'totalSlashed()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"

DATA=$(cast calldata "executeSlash(uint256)" 0)
send safe "$TL" "schedule(address,uint256,bytes,bytes32,bytes32,uint256)" "$REG" 0 "$DATA" 0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000 172800 --json >/dev/null
warp 172800
if send safe "$TL" "execute(address,uint256,bytes,bytes32,bytes32)" "$REG" 0 "$DATA" 0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000 --json >/dev/null 2>&1; then
  echo "ERROR slash executed before notice" | tee -a "$LOG"; exit 1
else
  echo "execute slash before 3 day notice reverted (expected)" | tee -a "$LOG"
fi
warp 259200
r=$(send safe "$TL" "execute(address,uint256,bytes,bytes32,bytes32)" "$REG" 0 "$DATA" 0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000 --json)
echo "execute slash tx $(echo "$r" | txh) gas $(echo "$r" | gas)" | tee -a "$LOG"

echo "== final state ==" | tee -a "$LOG"
echo "totalBonded $(cast call $REG 'totalBonded()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"
echo "totalSlashed $(cast call $REG 'totalSlashed()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"
echo "test active bond $(cast call $REG 'activeBondOf(address,uint8)(uint256)' $TEST 0 --rpc-url $RPC)" | tee -a "$LOG"
echo "registry EPH $(cast call $TOKEN 'balanceOf(address)(uint256)' $REG --rpc-url $RPC)" | tee -a "$LOG"
echo "insurance EPH $(cast call $TOKEN 'balanceOf(address)(uint256)' $INS --rpc-url $RPC)" | tee -a "$LOG"
echo "insurance totalSlashedEPH $(cast call $INS 'totalSlashedEPH()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"
echo "bondCap $(cast call $REG 'bondCap()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"
echo "mock totalSupply $(cast call $TOKEN 'totalSupply()(uint256)' --rpc-url $RPC)" | tee -a "$LOG"
echo "DONE" | tee -a "$LOG"
