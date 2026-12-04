#!/usr/bin/env bash
# tests/test-workdir-git.sh — .git entries in what the agent wrote
# (lib/workdir.sh): which ones --work rw covers read-only
# (sbx_git_covered), and what happens afterwards to the ones the agent
# created (sbx_new_git): a warning (code) or a rename (security). git on the
# host runs the config (core.fsmonitor) and hooks of any .git it finds.
# Run: bash tests/test-workdir-git.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

list0() { tr '\0' '\n'; }

# ---------------------------------------------------------- sbx_git_covered
# Directories and files named .git, at the top and nested; not symlinks
# (a bind mount follows them) and nothing inside a .git.
W="$T_TMP/w"
mkdir -p "$W/.git/modules/m/.git" "$W/sub/.git" "$W/a b/.git" "$W/link-parent"
echo 'gitdir: ../.git/modules/m' > "$W/mod-gitfile"; mkdir -p "$W/mod"; mv "$W/mod-gitfile" "$W/mod/.git"
ln -s /tmp "$W/link-parent/.git"
ln -s "$W/sub" "$W/via-link"
mkdir -p "$W/c:d/.git"
assert_eq "covered: dirs and files, sorted, relative" \
  $'.git\na b/.git\nmod/.git\nsub/.git' "$(sbx_git_covered "$W" 2>/dev/null | list0)"
err="$(sbx_git_covered "$W" 2>&1 >/dev/null)"
assert_match "covered: a symlink is said"           "warn: git: $W/link-parent/\.git is not read-only .*symlink" "$err"
assert_match "covered: ':' is said (podman -v splits on it)" "warn: git: $W/c:d/\.git is not read-only .*':'" "$err"
rm -rf "$W/c:d"
assert_eq "covered: none in an empty dir" "" "$(mkdir -p "$T_TMP/e"; sbx_git_covered "$T_TMP/e" | list0)"
mkdir -p "$T_TMP/x/.git/sub/.git"
assert_eq "covered: a DIR named .git is not its own entry" "sub/.git#" "$(sbx_git_covered "$T_TMP/x/.git" | tr '\0' '#')"
assert_eq "new: a DIR named .git is not its own entry" "" "$(SBX_NEW_GIT=warn sbx_new_git "$T_TMP/x/.git" S0 sub/.git 2>&1)"

# ------------------------------------------------------------- sbx_new_git
# Only the .git entries that are not KNOWN (what was covered), of any type.
known=(.git "a b/.git" mod/.git sub/.git)
mkdir -p "$W/new/.git" "$W/x"$'\e'"[2K/.git"
echo 'gitdir: /elsewhere' > "$W/new-file-parent.git"; mkdir -p "$W/nf"; mv "$W/new-file-parent.git" "$W/nf/.git"

out="$(SBX_NEW_GIT=warn sbx_new_git "$W" S1 "${known[@]}" 2>&1)"; rc=$?
assert_eq       "warn: exit 0"                        0 "$rc"
assert_match    "warn: says git would run them"       'warn: git: .*config and hooks' "$out"
assert_match    "warn: a new directory listed"        "$W/new/\.git" "$out"
assert_match    "warn: a new .git file listed"        "$W/nf/\.git" "$out"
assert_match    "warn: an uncovered symlink listed"   "$W/link-parent/\.git" "$out"
assert_no_match "warn: covered ones not listed"       "$W/sub/\.git|$W/mod/\.git|$W/\.git( |$)" "$out"
assert_no_match "warn: no raw escape characters"      $'\e' "$out"
assert_match    "warn: agent-chosen names shown visibly" "$W/x\?\[2K/\.git" "$out"
if [[ -d "$W/new/.git" ]]; then ok "warn: nothing renamed"; else bad "warn: nothing renamed" "new/.git gone"; fi

out="$(SBX_NEW_GIT=warn sbx_new_git "$W" S1 "${known[@]}" "link-parent/.git" "new/.git" "nf/.git" "x"$'\e'"[2K/.git" 2>&1)"
assert_eq       "warn: silent when all are known"     "" "$out"

mkdir -p "$W/new/.git.harrbjorn-S2"
out="$(SBX_NEW_GIT=rename sbx_new_git "$W" S2 "${known[@]}" 2>&1)"; rc=$?
assert_eq       "rename: exit 0"                      0 "$rc"
assert_match    "rename: says so"                     '>> git: .*renamed' "$out"
if [[ ! -e "$W/new/.git" && -d "$W/new/.git.harrbjorn-S2.1" ]]; then ok "rename: a taken name is not overwritten"; else bad "rename: a taken name is not overwritten" "$(ls -a "$W/new")"; fi
assert_match    "rename: old and new name listed"     "$W/new/\.git -> \.git\.harrbjorn-S2\.1" "$out"
if [[ ! -e "$W/nf/.git" && -f "$W/nf/.git.harrbjorn-S2" ]]; then ok "rename: a .git file"; else bad "rename: a .git file" "$(ls -a "$W/nf")"; fi
if [[ ! -e "$W/link-parent/.git" && -L "$W/link-parent/.git.harrbjorn-S2" ]]; then ok "rename: the symlink itself"; else bad "rename: the symlink itself" "$(ls -a "$W/link-parent")"; fi
if [[ -d "$W/sub/.git" && -d "$W/.git" && -f "$W/mod/.git" ]]; then ok "rename: covered ones untouched"; else bad "rename: covered ones untouched" "gone"; fi
assert_eq       "rename: nothing left to report"      "" "$(cd "$W" && SBX_NEW_GIT=warn sbx_new_git "$W" S3 "${known[@]}" 2>&1)"

# A parent without write permission (the agent's chmod) does not stop the
# rename: the host user owns it, so harrbjorn adds u+w for the rename and
# puts the mode back.
mkdir -p "$W/ro/.git"; chmod 0500 "$W/ro"
out="$(SBX_NEW_GIT=rename sbx_new_git "$W" S4 "${known[@]}" 2>&1)"
mode="$(stat -c %a "$W/ro")"; chmod 0755 "$W/ro"
if [[ ! -e "$W/ro/.git" && -d "$W/ro/.git.harrbjorn-S4" ]]; then ok "rename: a read-only parent"; else bad "rename: a read-only parent" "$(ls -a "$W/ro"); $out"; fi
assert_eq       "rename: the parent's mode put back"  500 "$mode"
assert_no_match "rename: no failure"                  'could not rename' "$out"

# A rename that still fails is a loud warning.
mkdir -p "$W/ro2/.git"
out="$(mv() { return 1; }; SBX_NEW_GIT=rename sbx_new_git "$W" S7 "${known[@]}" ro/.git.harrbjorn-S4 2>&1)"
assert_match    "rename: a failure is a warning"      "warn: git: could not rename $W/ro2/\.git" "$out"
rm -rf "$W/ro2"

# A directory find cannot read (git can still pass through it to a .git
# below) is not searched in silence.
mkdir -p "$W/hid/den/.git"; chmod 0311 "$W/hid"
out="$(SBX_NEW_GIT=warn sbx_new_git "$W" S6 "${known[@]}" 2>&1)"
chmod 0755 "$W/hid"
assert_match    "unreadable: a warning"               "warn: git: .*cannot be searched" "$out"
assert_no_match "unreadable: no find noise"           'Permission denied' "$out"

# Nothing to do in an empty directory.
assert_eq "new: nothing in an empty dir" "" "$(SBX_NEW_GIT=rename sbx_new_git "$T_TMP/e" S5 2>&1)"

t_summary
