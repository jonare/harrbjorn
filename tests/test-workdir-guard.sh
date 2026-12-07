#!/usr/bin/env bash
# tests/test-workdir-guard.sh — the workdir guard, and the same guard for
# the --ro directories (sbx_ro_dir).
#
# The workdir is mounted rw in the sandbox. The guard rejects workdirs where
# that gives the sandbox write access to something the host itself runs or
# trusts:
#  - / , $HOME and parents of $HOME
#  - the harrbjorn repo, its parents and everything inside it (lib/, .env
#    with the model key, .sandbox/ with other sessions' HOME and audit logs)
# The comparison is done on physical paths (symlinks are resolved).
# Run: bash tests/test-workdir-guard.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

H="$T_TMP/home/u"; R="$H/git/harrbjorn"
mkdir -p "$H/proj/sub" "$R/lib" "$R/.sandbox"
ln -s "$H" "$T_TMP/home-link"
ln -s "$R" "$H/proj/repo-link"

guard() { sbx_check_workdir "$1" "$H" "$R"; }

assert_fails "/ is rejected"                     guard /
assert_fails "\$HOME is rejected"                guard "$H"
assert_match "message mentions HOME"             'HOME' "$T_ERR"
assert_fails "parent of \$HOME is rejected"      guard "$T_TMP/home"
assert_fails "parent of the repo is rejected"    guard "$H/git"
assert_fails "the repo is rejected"              guard "$R"
assert_match "message mentions harrbjorn"        'harrbjorn' "$T_ERR"
assert_fails "inside the repo is rejected"       guard "$R/lib"
assert_fails ".sandbox is rejected"              guard "$R/.sandbox"
assert_fails "symlink to \$HOME is rejected"     guard "$T_TMP/home-link"
assert_fails "symlink to the repo is rejected"   guard "$H/proj/repo-link"
assert_ok    "ordinary project is accepted"      guard "$H/proj"
assert_ok    "subdirectory is accepted"          guard "$H/proj/sub"

# --ro DIR (sbx_ro_dir): its physical path, refused like the workdir — the
# sandbox reads everything below it — and when podman -v would split it
# (':') or .caps could not hold it (a newline).
ro() { sbx_ro_dir "$1" "$H" "$R"; }
mkdir -p "$H/lib" "$T_TMP/a:b" "$T_TMP/nl"$'\n'"x"; touch "$H/file"
ln -s "$H/lib" "$H/proj/lib-link"
assert_eq    "ro: the physical path"             "$H/lib" "$(ro "$H/proj/lib-link")"
assert_eq    "ro: relative to the current directory" "$H/lib" "$(cd "$H/proj" && ro ../lib)"
assert_fails "ro: a missing directory is rejected" ro "$H/nope"
assert_match "ro: message names --ro"            '--ro' "$T_ERR"
assert_fails "ro: a file is rejected"            ro "$H/file"
assert_fails "ro: / is rejected"                 ro /
assert_fails "ro: \$HOME is rejected"            ro "$H"
assert_match "ro: message mentions HOME"         'HOME' "$T_ERR"
assert_fails "ro: the repo is rejected"          ro "$R"
assert_fails "ro: inside the repo is rejected"   ro "$R/.sandbox"
assert_fails "ro: a symlink to the repo is rejected" ro "$H/proj/repo-link"
assert_fails "ro: ':' in the path is rejected"   ro "$T_TMP/a:b"
assert_fails "ro: a newline in the path is rejected" ro "$T_TMP/nl"$'\n'"x"

t_summary
