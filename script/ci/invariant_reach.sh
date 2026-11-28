#!/usr/bin/env bash
# Reads the `REACH` lines the graded-period invariant suites print from `afterInvariant`, and fails if a branch that
# TESTING.md §6 requires was never taken. Forge prints the logs of the final run of each suite only, so the counts are those
# of one 500-call run per suite: a lower bound on what all 256 runs reach. Run by `make invariant-reach` (profile "invariant", 256 x 500).
set -euo pipefail

REQUIRED="settled neg pos fee notLiable bondCover escrowCover bondExhausted vested"
OUT="$(FOUNDRY_PROFILE=invariant forge test --match-path 'test/invariant/GradingInvariants.t.sol' -vv 2>&1)"
echo "$OUT" | grep -E "^Ran |FAIL" || true

for suite in GradingInvariants GradingInvariantsThinBond; do
  SUM="$(echo "$OUT" | awk -v suite="$suite" '
    /^Ran 1 test for/ { cur = $NF; sub(/.*:/, "", cur) }
    /^Logs:/ { }
    /REACH/ && cur == suite { for (i = 2; i <= NF; i++) { split($i, a, "="); t[a[1]] += a[2] } }
    END { for (k in t) printf "%s=%d ", k, t[k] }')"
  echo "$suite: $SUM"
done

# The branches every variant must take, and those only the thin-bond variant can: the bond is exhausted only when a loss
# exceeds it.
echo "$OUT" | awk -v req="$REQUIRED" '
  /REACH/ { for (i = 2; i <= NF; i++) { split($i, a, "="); t[a[1]] += a[2] } }
  END { n = split(req, r, " "); bad = 0
        for (i = 1; i <= n; i++) if (t[r[i]] == 0) { print "branch never reached: " r[i]; bad = 1 }
        exit bad }'
