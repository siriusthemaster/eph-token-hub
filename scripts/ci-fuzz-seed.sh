#!/usr/bin/env bash
# Runs the Foundry suite with the fuzz seed derived from the current commit SHA.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
SHA="$(git rev-parse HEAD 2>/dev/null || echo 0)"
export FOUNDRY_FUZZ_SEED="0x${SHA}"
echo "FOUNDRY_FUZZ_SEED=$FOUNDRY_FUZZ_SEED"
forge test "$@"
