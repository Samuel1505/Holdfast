#!/usr/bin/env bash
# Fails if a deployment config still has a value a human must source (docs/DEPLOYMENT.md §3, ADR-024).
# A required field that is null or an empty string is an error. Conditional fields are exempt when their
# condition does not apply:
#   poolManager                  exempt on anvil (chainId 31337): the script deploys a PoolManager
#   token0, token1               exempt when deployMockTokens is true
#   oracle.feed, oracle.sequencerFeed   exempt unless oracle.type is "chainlink"
# Usage: check-config.sh <script/config/<chain>.json>
set -euo pipefail

file="${1:?usage: check-config.sh <config.json>}"
[[ -f "$file" ]] || { echo "check-config: $file not found" >&2; exit 1; }

missing=$(jq -r '
  . as $c
  | [ paths(type != "object" and type != "array") as $p
      | select(getpath($p) == null or getpath($p) == "")
      | ($p | map(tostring) | join(".")) ]
  | map(select(
      . as $path
      | if   $path == "poolManager"          then ($c.chainId != 31337)
        elif $path == "token0" or $path == "token1" then ($c.deployMockTokens != true)
        elif $path == "oracle.feed" or $path == "oracle.sequencerFeed" then ($c.oracle.type == "chainlink")
        else true end))
  | .[]' "$file")

if [[ -n "$missing" ]]; then
  echo "check-config: $file has unset required fields:" >&2
  echo "$missing" | sed 's/^/  - /' >&2
  exit 1
fi
echo "check-config: $file OK"
