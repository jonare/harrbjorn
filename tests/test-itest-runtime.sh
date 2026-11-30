#!/usr/bin/env bash
# tests/test-itest-runtime.sh — every container the integration tests
# (tests/*-integration.sh) start runs under the chosen runtime (SBX_RUNTIME,
# default krun), as production's containers do. Under krun a test client's
# sockets live in the guest, not in a process on the host kernel.
# Run: bash tests/test-itest-runtime.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# runs FILE — FILE's `podman run` commands as "LINE: COMMAND", one per line
# (continuation lines joined; comments skipped).
runs() {
  awk '{ if (sub(/\\$/, "")) { if (!start) start = NR; buf = buf $0; next }
         line = buf $0; n = start ? start : NR; buf = ""; start = 0
         if (line ~ /^[[:space:]]*#/) next
         if (line ~ /(\$PODMAN|podman)"? run( |$)/) print n ": " line }' "$1"
}

count=0
for f in "$T_REPO"/tests/*-integration.sh; do
  while IFS= read -r r; do
    count=$((count+1))
    n="${f##*/}:${r%%: *}"
    if [[ "$r" == *'RUNTIME_ARGS[@]'* || "$r" == *'--runtime "$'* ]]; then
      ok "$n: under SBX_RUNTIME"
    else
      r="${r#*: }"; bad "$n" "not under SBX_RUNTIME: $(sed -E 's/ +/ /g' <<< "$r" | cut -c1-120)"
    fi
  done < <(runs "$f")
done
assert_ne "podman runs found" 0 "$count"

t_summary
