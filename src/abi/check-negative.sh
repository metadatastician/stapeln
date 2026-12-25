#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Negative control for the ABI proofs: NegTiling.idr states three false
# theorems and must be refused. idris2 can exit 0 on a failed check, so the
# verdict is read from the output, one named claim at a time.
set -u
cd "$(dirname "$0")" || exit 2
command -v idris2 >/dev/null 2>&1 || { echo "FAIL: idris2 not on PATH"; exit 2; }
out=$(idris2 --check NegTiling.idr 2>&1)
status=0
for claim in negWrongTotal negWrongSum negWrongStart; do
  if printf '%s\n' "$out" | grep -q "While processing right hand side of $claim"; then
    echo "refused (as required): $claim"
  else
    echo "FAIL: false claim $claim was NOT refused"
    status=1
  fi
done
if printf '%s\n' "$out" | grep -Eq "Module .* not found|Couldn't parse|Undefined name"; then
  echo "FAIL: refused for the wrong reason (import, parse or undefined name)"
  status=1
fi
[ "$status" -eq 0 ] || printf '%s\n' "$out"
exit "$status"
