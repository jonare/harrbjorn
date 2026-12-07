#!/usr/bin/env bash
# tests/test-sessions.sh — one agent HOME per session: every session gets
# its own HOME under the key for usecase + workdir; resume is an explicit
# choice. Metadata lives on the host outside what is mounted (<base>/.index
# in most-recently-used order, <base>/.<ID>.lock while a run uses the
# session), so the agent cannot influence which session --resume picks. Next
# to it is <base>/.<ID>.caps: the capabilities the HOME has had (the union
# over the sessions that used it), so a --resume that widens them can warn.
# Run: bash tests/test-sessions.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

B="$T_TMP/base"; mkdir -p "$B"
mk() { mkdir -p "$B/$1"; sbx_session_touch "$B" "$1" "$2"; }

assert_fails "empty: no latest session"        sbx_session_latest "$B"

mk code-100-1 100; mk code-200-2 200; mk code-300-3 300
assert_eq "latest session"                     code-300-3 "$(sbx_session_latest "$B")"
sbx_session_touch "$B" code-100-1 400
assert_eq "resume moves the session last"      code-100-1 "$(sbx_session_latest "$B")"
assert_eq "each session once in the index"     1 "$(grep -c '^code-100-1 ' "$B/.index")"

rm -rf "$B/code-100-1"
assert_eq "a deleted directory is skipped"     code-300-3 "$(sbx_session_latest "$B")"
printf '../evil 999\nnot-an-id 998\n' >> "$B/.index"; mkdir -p "$B/not-an-id"
assert_eq "invalid IDs in the index are ignored" code-300-3 "$(sbx_session_latest "$B")"

out="$(sbx_session_list "$B")"
assert_eq    "list: newest first"              "code-300-3 code-200-2" "$(awk '{print $1}' <<< "$out" | tr '\n' ' ' | sed 's/ $//')"
assert_match "list: time and size"             '^code-300-3[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}[[:space:]]+[0-9.]+[KMG]?' "$out"

# Pruning: keep the KEEP most recently used; never a locked (in use) session.
mk code-400-4 400
sbx_session_prune "$B" 2 2>"$T_TMP/prune.err"
if [[ -d "$B/code-200-2" ]]; then bad "prune: oldest removed" "exists"; else ok "prune: oldest removed"; fi
assert_eq    "prune: index updated"            "code-300-3 code-400-4" "$(awk '{print $1}' "$B/.index" | grep -E '^code-' | tr '\n' ' ' | sed 's/ $//')"
assert_match "prune: reports what is removed"  'code-200-2' "$(cat "$T_TMP/prune.err")"
mkdir -p "$B/code-400-4/ro"; touch "$B/code-400-4/ro/f"; chmod 0500 "$B/code-400-4/ro"; touch "$B/code-300-3/x"

exec 9>"$B/.code-300-3.lock"; flock -n 9
sbx_session_prune "$B" 1 2>/dev/null
if [[ -d "$B/code-300-3" ]]; then ok "prune: a locked session is kept"; else bad "prune: a locked session is kept" "deleted"; fi
assert_fails "lock: a session in use is refused" sbx_session_lock "$B" code-300-3
exec 9>&-
assert_ok    "lock: a free session"            sbx_session_lock "$B" code-300-3

mk code-500-5 500
sbx_session_prune "$B" 1 2>/dev/null
if [[ -d "$B/code-400-4" ]]; then bad "prune: a read-only subdirectory is removed too" "exists"; else ok "prune: a read-only subdirectory is removed too"; fi

# Links inside a session are not followed on deletion.
mkdir -p "$T_TMP/outside"; echo keep > "$T_TMP/outside/f"
mk code-600-6 600; ln -s "$T_TMP/outside" "$B/code-500-5/link"
sbx_session_prune "$B" 1 2>/dev/null
assert_eq "prune: does not follow symlinks"    keep "$(cat "$T_TMP/outside/f" 2>/dev/null)"

# The metadata files do not follow symlinks (a previously mounted HOME may
# have become a key directory): a lock or tmp link to another file must
# neither truncate nor write to it.
B2="$T_TMP/base2"; mkdir -p "$B2/code-1-1"; echo precious > "$T_TMP/victim"
ln -s "$T_TMP/victim" "$B2/.index.lock"; ln -s "$T_TMP/victim" "$B2/.index.tmp"
ln -s "$T_TMP/victim" "$B2/.code-1-1.lock"
sbx_session_touch "$B2" code-1-1 100
( sbx_session_lock "$B2" code-1-1 )
sbx_session_prune "$B2" 5 2>/dev/null
assert_eq "metadata: link target untouched"    precious "$(cat "$T_TMP/victim")"
printf 'code-1-1 100\n$(id) junk\n' > "$B2/.index"
sbx_session_touch "$B2" code-1-1 200
assert_no_match "metadata: invalid lines are dropped on touch" 'junk' "$(cat "$B2/.index")"

# ------------------------------------------------------- capabilities
caps() { sbx_caps_lines "$@" | tr '\n' '|'; }
assert_eq "caps: lines"  "host 8000|host 9443|net example.com|net registry.npmjs.org|work overlay|" \
  "$(caps overlay 0 host.containers.internal:8000,host.containers.internal:9443 "" registry.npmjs.org example.com)"
assert_eq "caps: @all"    "open|work rw|" "$(caps rw 1 "" "")"
assert_eq "caps: --ro, one per line" "ro /a b|ro /c|work none|" "$(caps none 0 "" $'/c\n/a b')"

C="$T_TMP/caps"; mkdir -p "$C/code-1-1"
assert_fails "caps: no file on the first load"  sbx_session_caps_load "$C" code-1-1
sbx_session_caps_save "$C" code-1-1 "$(sbx_caps_lines overlay 0 "" "" a.example)"
assert_eq "caps: saved and loaded" "net a.example|work overlay|" "$(sbx_session_caps_load "$C" code-1-1 | tr '\n' '|')"
sbx_session_caps_save "$C" code-1-1 "$(sbx_caps_lines rw 0 "" "" b.example)"
assert_eq "caps: saving is a union" "net a.example|net b.example|work overlay|work rw|" "$(sbx_session_caps_load "$C" code-1-1 | tr '\n' '|')"
sbx_session_caps_save "$C" code-1-1 "$(sbx_caps_lines rw 0 "" "/src/x y")"
assert_match "caps: a --ro directory is saved and loaded" '\|ro /src/x y\|' "|$(sbx_session_caps_load "$C" code-1-1 | tr '\n' '|')"
printf 'work overlay\n$(id) junk\nwork bogus\n' > "$C/.code-1-1.caps"
assert_eq "caps: invalid lines are dropped" "work overlay|" "$(sbx_session_caps_load "$C" code-1-1 | tr '\n' '|')"
echo precious > "$T_TMP/victim2"; rm -f "$C/.code-1-1.caps"; ln -s "$T_TMP/victim2" "$C/.code-1-1.caps"
sbx_session_caps_save "$C" code-1-1 "work ro"
assert_eq "caps: saving does not follow a symlink" precious "$(cat "$T_TMP/victim2")"

# widened OLD-ARGS... -- NEW-ARGS... (the arguments to sbx_caps_lines)
widened() {
  local o=(); while [[ "$1" != -- ]]; do o+=("$1"); shift; done; shift
  sbx_caps_widened "$(sbx_caps_lines "${o[@]}")" "$(sbx_caps_lines "$@")" | tr '\n' ' '
}
assert_eq "widened: equal caps"                 "" "$(widened overlay 0 "" "" -- overlay 0 "" "")"
assert_eq "widened: narrower work"              "" "$(widened rw 0 "" "" -- ro 0 "" "")"
assert_eq "widened: none < ro < overlay"        "work overlay " "$(widened ro 0 "" "" -- overlay 0 "" "")"
assert_eq "widened: rw after overlay"           "work rw " "$(widened overlay 0 "" "" -- rw 0 "" "")"
assert_eq "widened: rw+git after rw"            "work rw+git " "$(widened rw 0 "" "" -- rw+git 0 "" "")"
assert_eq "widened: @all"                       "@all " "$(widened overlay 0 "" "" -- overlay 1 "" "")"
assert_eq "widened: new host port"              "host:9443 " "$(widened overlay 0 host.containers.internal:8000 "" -- overlay 0 host.containers.internal:8000,host.containers.internal:9443 "")"
assert_eq "widened: new entry"                  "b.example " "$(widened overlay 0 "" "" a.example -- overlay 0 "" "" a.example b.example)"
assert_eq "widened: a name after @all is covered" "" "$(widened overlay 1 "" "" -- overlay 0 "" "" github.com)"
assert_eq "widened: an IP literal after @all is covered" "" \
  "$(widened overlay 1 "" "" -- overlay 0 "" "" 10.0.0.5:8080 '[fd00::1]:443')"
assert_eq "widened: a host port after @all is covered" "" \
  "$(widened overlay 1 "" "" -- overlay 0 host.containers.internal:9443 "")"
assert_eq "widened: a new --ro directory"      "ro /b " "$(widened overlay 0 "" /a -- overlay 0 "" $'/a\n/b')"
assert_eq "widened: the same --ro directory"   "" "$(widened overlay 0 "" /a -- overlay 0 "" /a)"
assert_eq "widened: --ro after @all is still new" "ro /a " "$(widened overlay 1 "" "" -- overlay 0 "" /a)"
assert_eq "widened: work after @all is still new" "work rw " "$(widened overlay 1 "" "" -- rw 0 "" "")"

# Pruning also removes the caps file.
mk code-700-7 700; mk code-800-8 800
sbx_session_caps_save "$B" code-700-7 "work ro"
sbx_session_prune "$B" 1 2>/dev/null
if [[ -e "$B/.code-700-7.caps" ]]; then bad "prune: the caps file is removed" "exists"; else ok "prune: the caps file is removed"; fi

t_summary
