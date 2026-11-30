#!/usr/bin/env bash
# tests/test-workdir-guard.sh — the workdir guard.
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

t_summary
