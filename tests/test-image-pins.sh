#!/usr/bin/env bash
# tests/test-image-pins.sh — the supply chain in the images.
#
#  - all pi extensions in code/Dockerfile (PI_EXTENSIONS) have an exact
#    version (source@X.Y.Z): they are installed as root with lifecycle
#    scripts and run with the agent's privileges
#  - all global npm packages in the images (npm install -g) have an exact
#    version (name@X.Y.Z), for the same reason; Playwright's version also
#    fixes the Chromium build it installs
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

npm_pkgs=()
for df in "$T_REPO"/*/Dockerfile; do
  while read -r -a words; do
    for w in "${words[@]}"; do
      case "$w" in -*|npm|install|'&&'|'\') continue ;; esac
      npm_pkgs+=("$w")
    done
  done < <(grep -oE 'npm install -g [^&\\]*' "$df")
done
assert_match "global npm packages found" 'playwright' "${npm_pkgs[*]}"
for p in "${npm_pkgs[@]}"; do
  assert_match "global npm package pinned: $p" '.@[0-9]+\.[0-9]+\.[0-9]+$' "$p"
done

for df in "$T_REPO"/*/Dockerfile; do
  while read -r _ img _; do
    case "$img" in scratch|harrbjorn/*) continue ;; esac
    assert_match "${df#"$T_REPO"/}: $img pinned by digest" '@sha256:[0-9a-f]{64}$' "$img"
  done < <(grep -E '^FROM ' "$df")
done

t_summary
