#!/usr/bin/env bash
# tests/test-agent-home.sh — the agent HOME key.
#
# Requirements:
#  - flat: an agent HOME always sits directly under agent-home/<usecase>/, so
#    a workdir and a subdirectory of it never get nested HOMEs (a session
#    has rw on its HOME and must not reach another session's HOME)
#  - stable (same workdir -> same HOME) and unique per usecase + workdir
#  - readable: the workdir's basename is part of the key
#  - an agent HOME that is (or sits under) a symlink is refused before mount
# Run: bash tests/test-agent-home.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

S="$T_TMP/state"

a="$(sbx_agent_home "$S" code /home/u/proj)"
b="$(sbx_agent_home "$S" code /home/u/proj/sub)"
p="$(sbx_agent_home "$S" pentest /home/u/proj)"

assert_eq "flat: the parent is agent-home/code" "$S/agent-home/code" "$(dirname "$a")"
assert_eq "flat: a subdirectory also directly under" "$S/agent-home/code" "$(dirname "$b")"
assert_no_match "the subdirectory's HOME is not under the parent's" "^$a/" "$b"
assert_ne "different workdir -> different HOME" "$a" "$b"
assert_ne "different usecase -> different HOME" "$a" "$p"
assert_eq "stable"                              "$a" "$(sbx_agent_home "$S" code /home/u/proj)"
assert_match "basename is included"             '/proj-[0-9a-f]{16}$' "$a"
assert_ne "same basename, different path -> different HOME" "$a" "$(sbx_agent_home "$S" code /other/proj)"
assert_match "odd characters in basename are sanitized" '/a_b_c-[0-9a-f]{16}$' "$(sbx_agent_home "$S" code '/x/a b$c')"
assert_match "the root workdir has a key"       '/root-[0-9a-f]{16}$' "$(sbx_agent_home "$S" code /)"

# --- symlink check before mount -------------------------------------------
mkdir -p "$S/agent-home/code/real-0000000000000000"
assert_ok    "a plain directory is accepted" sbx_check_agent_home "$S" "$S/agent-home/code/real-0000000000000000"

mkdir -p "$T_TMP/elsewhere"
ln -s "$T_TMP/elsewhere" "$S/agent-home/code/link-0000000000000000"
assert_fails "a symlink is refused" sbx_check_agent_home "$S" "$S/agent-home/code/link-0000000000000000"
assert_match "the error message mentions symlink" 'symlink' "$T_ERR"

mkdir -p "$T_TMP/other-state"
ln -s "$T_TMP/other-state" "$S/agent-home/pentest"
mkdir -p "$T_TMP/other-state/x-0000000000000000"
assert_fails "a symlink in a parent under STATE_DIR is refused" \
  sbx_check_agent_home "$S" "$S/agent-home/pentest/x-0000000000000000"

t_summary
