#!/usr/bin/env bash
# Coverage gate for docs/TESTING.md §8. Reads an lcov file produced by `forge coverage --report lcov`.
#
#   src/libraries/*          line coverage == 100%
#   HoldfastVault, HoldfastHook  line coverage >= 95%
#   src/ overall             branch coverage >= 90%
#
# A gated file that is absent from the report is not an error before its milestone lands; once present
# it must meet its threshold. Usage: coverage_gate.sh <lcov.info>
set -euo pipefail

lcov_file="${1:-lcov.info}"
if [[ ! -f "$lcov_file" ]]; then
  echo "coverage_gate: $lcov_file not found" >&2
  exit 1
fi

awk '
  BEGIN { fail = 0 }
  /^SF:/ { file = substr($0, 4); lf = lh = brf = brh = 0 }
  /^LF:/ { lf = substr($0, 4) + 0 }
  /^LH:/ { lh = substr($0, 4) + 0 }
  /^BRF:/ { brf = substr($0, 5) + 0 }
  /^BRH:/ { brh = substr($0, 5) + 0 }
  /^end_of_record/ {
    if (file ~ /^src\//) {
      total_brf += brf; total_brh += brh
      if (file ~ /^src\/libraries\// && lf > 0 && lh < lf) {
        printf "FAIL %s: line coverage %d/%d, required 100%%\n", file, lh, lf; fail = 1
      }
      if ((file ~ /HoldfastVault\.sol$/ || file ~ /HoldfastHook\.sol$/) && lf > 0 && (lh * 100) < (lf * 95)) {
        printf "FAIL %s: line coverage %d/%d, required 95%%\n", file, lh, lf; fail = 1
      }
    }
  }
  END {
    if (total_brf > 0 && (total_brh * 100) < (total_brf * 90)) {
      printf "FAIL src/ branch coverage %d/%d, required 90%%\n", total_brh, total_brf; fail = 1
    }
    if (fail == 0) { print "coverage gate: OK" }
    exit fail
  }
' "$lcov_file"
