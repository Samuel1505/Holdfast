#!/usr/bin/env bash
# Drives script/DemoLive.s.sol through setup and scenarios A, B, C on a live chain, waiting for each real period boundary
# (DEMO.md §5). Needs UNICHAIN_SEPOLIA_RPC_URL, PRIVATE_KEY, CURATOR_PRIVATE_KEY and deployments/<chain>.json. Each phase's
# broadcast record is copied to $OUT (default: demo-live-out/) so the settlement transaction hashes are kept.
set -euo pipefail
export HOLDFAST_CHAIN="${HOLDFAST_CHAIN:-unichain-sepolia}"
RPC="${UNICHAIN_SEPOLIA_RPC_URL:?UNICHAIN_SEPOLIA_RPC_URL must be exported}"
OUT="${OUT:-demo-live-out}"
VAULT="$(jq -r .vault "deployments/${HOLDFAST_CHAIN}.json")"
mkdir -p "$OUT"

phase() { # name, then env assignments
  local name="$1"; shift
  echo "=== $name ==="
  # Retry only when the RPC was unreachable before anything could be broadcast (chain-id lookup); any other failure stops.
  until env "$@" forge script script/DemoLive.s.sol:DemoLive --rpc-url "$RPC" --broadcast --slow \
    --gas-estimate-multiplier 200 2>&1 | tee "$OUT/$name.log" && ! grep -q "^Error" "$OUT/$name.log"; do
    grep -q "failed to retrieve chain ID" "$OUT/$name.log" || { echo "phase $name failed" >&2; exit 1; }
    echo "RPC unreachable, retrying in 15s"; sleep 15
  done
  cp "broadcast/DemoLive.s.sol/$(jq -r .chainId "deployments/${HOLDFAST_CHAIN}.json")/run-latest.json" "$OUT/$name.json"
}

wait_for_period_end() {
  local end now
  until end="$(cast call "$VAULT" "periodEnd()(uint64)" --rpc-url "$RPC" 2>/dev/null | awk '{print $1}')" && [ -n "$end" ]; do sleep 10; done
  while now="$(cast block latest --field timestamp --rpc-url "$RPC" 2>/dev/null || echo 0)"; [ "$now" -le "$end" ]; do
    echo "waiting $((end - now + 1))s for period end"; sleep 5
  done
}

# RESUME=<scenario> skips setup and that scenario's act phase (its act already landed, e.g. after a network failure).
RESUME="${RESUME:-}"
[ -n "$RESUME" ] || phase setup PHASE=setup
for s in A B C; do
  if [ -n "$RESUME" ] && [ "$s" != "$RESUME" ]; then [[ "$RESUME" < "$s" ]] || continue; fi
  if [ "$s" != "$RESUME" ]; then phase "act-$s" PHASE=act SCENARIO="$s"; fi
  wait_for_period_end
  epoch=""
  [ "$s" = C ] && epoch="$(grep -o 'EPOCH= [0-9]*' "$OUT/act-C.log" | awk '{print $2}')"
  phase "settle-$s" PHASE=settle SCENARIO="$s" EPOCH="${epoch:-0}"
done
echo "all scenarios settled; records in $OUT/"
