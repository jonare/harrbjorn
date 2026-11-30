#!/usr/bin/env bash
# tests/test-image-pins.sh — the supply chain in the images.
#
#  - all pi extensions in code/Dockerfile (PI_EXTENSIONS) have an exact
#    version (source@X.Y.Z): they are installed as root with lifecycle
#    scripts and run with the agent's privileges
#  - all external base images (FROM) are pinned by digest; exceptions:
#    scratch and our own harrbjorn/* images
# Run: bash tests/test-image-pins.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ext="$(sed -n 's/^ARG PI_EXTENSIONS=//p' "$T_REPO/code/Dockerfile")"
assert_ne "PI_EXTENSIONS is set" "" "$ext"
for src in $ext; do
  assert_match "pi extension pinned: $src" '@[0-9]+\.[0-9]+\.[0-9]+$' "$src"
done

for df in "$T_REPO"/*/Dockerfile; do
  while read -r _ img _; do
    case "$img" in scratch|harrbjorn/*) continue ;; esac
    assert_match "${df#"$T_REPO"/}: $img pinned by digest" '@sha256:[0-9a-f]{64}$' "$img"
  done < <(grep -E '^FROM ' "$df")
done

t_summary
