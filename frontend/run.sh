#!/usr/bin/env bash
# Starts a local chain, deploys Uniswap v4 + Headwind, and serves the frontend.
# Usage (from anywhere): ./frontend/run.sh     then open http://localhost:5173
set -euo pipefail
cd "$(dirname "$0")/.."

if lsof -ti tcp:8545 -sTCP:LISTEN >/dev/null 2>&1; then
  echo "Port 8545 is busy. Stop the process using it (an old anvil?) and retry." >&2
  exit 1
fi

anvil --silent &
ANVIL_PID=$!
trap 'kill $ANVIL_PID 2>/dev/null' EXIT
sleep 1

echo "Deploying Uniswap v4, test tokens and Headwind to the local chain..."
forge script script/LocalDemo.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --silent

echo ""
echo "  Headwind is running:  http://localhost:5173"
echo "  Ctrl+C to stop (this also stops the local chain and resets it)."
echo ""
python3 -m http.server 5173 --bind 127.0.0.1 --directory frontend >/dev/null 2>&1
