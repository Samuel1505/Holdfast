#!/usr/bin/env bash
# Fails if a deployment config omits a field consumed by Deploy.s.sol (docs/DEPLOYMENT.md §3).
# The current demo script always deploys mock tokens/oracle and hardcodes its pool settings, so
# unused legacy fields in the config are deliberately not validated here.
# Usage: check-config.sh <script/config/<chain>.json>
set -euo pipefail

file="${1:?usage: check-config.sh <config.json>}"
[[ -f "$file" ]] || { echo "check-config: $file not found" >&2; exit 1; }

missing=$(jq -r '
  [
    "chainId",
    "poolManager",
    "params.periodLength",
    "params.performanceFeeBps",
    "params.seniorTargetBps",
    "params.minJuniorBps",
    "params.benchmarkBps",
    "params.minBondBps",
    "params.rebalanceCooldown",
    "seed.amount0",
    "seed.amount1",
    "bond",
    "referenceLiquidity"
  ][] as $path
  | select((getpath($path | split(".")) == null) or (getpath($path | split(".")) == ""))
  | $path' "$file")

if [[ -n "$missing" ]]; then
  echo "check-config: $file has unset required fields:" >&2
  echo "$missing" | sed 's/^/  - /' >&2
  exit 1
fi
echo "check-config: $file OK"
