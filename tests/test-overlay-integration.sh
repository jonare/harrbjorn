#!/usr/bin/env bash
# tests/test-overlay-integration.sh — integration test for --work overlay:
# real podman, production's mount string and sbx_overlay_finish.
#
# A "session" (a container in the chosen runtime) writes to /work through
# the overlay; then sbx_overlay_finish builds the patch in the helper
# container. Covers:
#  1. the workdir on the host (also .git) is untouched after the session
#  2. the patch contains the changes, not .git; sensitive files are flagged
#  3. the upperdir is cleaned up (whiteouts are owned by a subuid)
#  4. git apply of the patch on the host gives the agent's result
#
# Image: SBX_IMAGE (bash + git), default harrbjorn/code:latest; if it does
# not exist, a minimal debian+git test image is built. Runtime as in
# production (SBX_RUNTIME, default krun; SBX_RUNTIME=crun without KVM).
# Run: bash tests/test-overlay-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PODMAN="${PODMAN:-podman}"
die() { echo "ABORT $1" >&2; exit 1; }
command -v "$PODMAN" >/dev/null || die "podman not found"

source "$T_REPO/lib/sandbox.sh"
set +e
SBX_RUNTIME="${SBX_RUNTIME:-krun}"
sbx_check_runtime "$SBX_RUNTIME" || exit 1
RUNTIME_ARGS=(--runtime "$SBX_RUNTIME")
echo ">> runtime: $SBX_RUNTIME"

SBX_IMAGE="${SBX_IMAGE:-harrbjorn/code:latest}"
if ! $PODMAN image inspect "$SBX_IMAGE" >/dev/null 2>&1; then
  SBX_IMAGE=harrbjorn/sbx-test-git:latest
  if ! $PODMAN image inspect "$SBX_IMAGE" >/dev/null 2>&1; then
    printf '%s\n' \
      'FROM docker.io/library/debian:bookworm-slim@sha256:311f7a192fd9a92b165a86b32fa3aae9005b11849bfb1db2d4fd784559ee464f' \
      'RUN apt-get update && apt-get install -y --no-install-recommends git && rm -rf /var/lib/apt/lists/*' \
      > "$T_TMP/Dockerfile"
    $PODMAN build -q -t "$SBX_IMAGE" "$T_TMP" >/dev/null || die "could not build $SBX_IMAGE"
  fi
fi
echo ">> image: $SBX_IMAGE"

# ---- workdir and overlay as in sbx_main --------------------------------------
WD="$T_TMP/wd"; OVL="$T_TMP/state/overlay/s1"; PATCH="$T_TMP/state/overlay/s1.patch"
mkdir -p "$WD/.git" "$WD/src" "$WD/gone" "$OVL/up" "$OVL/wk" "$OVL/out"
echo ref  > "$WD/.git/HEAD"
echo old  > "$WD/src/mod.txt"
echo bye  > "$WD/gone/x.txt"
before="$(cd "$WD" && find . -type f -exec sha256sum {} + | sort)"
trap '$PODMAN unshare rm -rf "$T_TMP"' EXIT

$PODMAN run --rm "${RUNTIME_ARGS[@]}" --network none \
  --userns=keep-id:uid=1000,gid=1000 --user 1000:1000 \
  -v "$WD:/work:O,upperdir=$OVL/up,workdir=$OVL/wk" -w /work \
  --entrypoint sh "$SBX_IMAGE" -c '
    echo new > src/mod.txt; echo hi > src/added.txt; rm -r gone
    echo "export X=1" > .envrc; echo planted > .git/HEAD' \
  || die "the session failed"

# 1. workdir untouched
assert_eq "1: workdir untouched (also .git)" "$before" "$(cd "$WD" && find . -type f -exec sha256sum {} + | sort)"

# 2. patch + report
rep="$(sbx_overlay_finish "$SBX_RUNTIME" "$OVL" "$WD" "$PATCH" 2>&1)"; rc=$?
echo "$rep"
assert_eq    "2: finish ok"                0 "$rc"
files="$(git apply --numstat "$PATCH" 2>/dev/null | cut -f3 | sort | tr '\n' ' ')"
assert_eq    "2: changed files"            ".envrc gone/x.txt src/added.txt src/mod.txt " "$files"
assert_match "2: .envrc flagged"           '! \.envrc' "$rep"

# 3. upperdir cleaned up
if [[ -e "$OVL" ]]; then bad "3: upperdir cleaned up" "exists"; else ok "3: upperdir cleaned up"; fi

# 4. apply on the host
assert_ok    "4: git apply"                git -C "$WD" apply "$PATCH"
assert_eq    "4: changed file"             new "$(cat "$WD/src/mod.txt")"
assert_eq    "4: new file"                 hi  "$(cat "$WD/src/added.txt")"
if [[ -e "$WD/gone" ]]; then bad "4: deleted directory gone" "exists"; else ok "4: deleted directory gone"; fi
assert_eq    "4: .git still untouched"     ref "$(cat "$WD/.git/HEAD")"

t_summary
