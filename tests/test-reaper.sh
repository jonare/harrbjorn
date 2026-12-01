#!/usr/bin/env bash
# tests/test-reaper.sh — cleanup of orphaned session resources.
#
#  - only harrbjorn's own names are touched: sbx-<usecase>-<ts>-<pid>[-proxy]
#    and sbx-<usecase>-<ts>-<pid>-int — never other containers/networks with
#    "sbx-" in the name
#  - running containers are not touched
#  - a dead proxy's audit log is saved to .sandbox/logs/<session>.jsonl
#    before the container is removed (else the log of a crashed session is
#    lost); a log that exists already is not overwritten
# Run: bash tests/test-reaper.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

PODMAN="$T_REPO/tests/fake-podman"
export FAKE_PODMAN_LOG="$T_TMP/podman.log"
PLOG="$FAKE_PODMAN_LOG"
source "$T_REPO/tests/podman-log.sh"
STATE_DIR="$T_TMP/state"; mkdir -p "$STATE_DIR/logs"
echo "existing" > "$STATE_DIR/logs/code-5-6.jsonl"

reap() { : > "$PLOG"; sbx_reap_orphans >/dev/null 2>&1; }

export FAKE_PODMAN_PS="sbx-code-1-2-proxy sbx-pentest-3-4 my-sbx-db sbx-code-5-6-proxy sbx-tool"
export FAKE_PODMAN_NETS="sbx-code-1-2-int my-sbx-net-int sbx-int podman"
reap

assert_call    "a dead proxy is removed"           rm -f sbx-code-1-2-proxy
assert_call    "a dead sandbox is removed"         rm -f sbx-pentest-3-4
assert_no_call "a foreign container is untouched"  rm -f my-sbx-db
assert_no_call "sbx-tool is untouched"             rm -f sbx-tool
assert_call    "our own network is removed"        network rm sbx-code-1-2-int
assert_no_call "foreign networks are untouched"    network rm '(my-sbx-net-int|sbx-int|podman)'

assert_eq "the proxy's log is saved before rm" "log-of sbx-code-1-2-proxy" "$(cat "$STATE_DIR/logs/code-1-2.jsonl" 2>/dev/null)"
has_call logs sbx-code-1-2-proxy; logs_at="$CALL_AT"
has_call rm -f sbx-code-1-2-proxy; rm_at="$CALL_AT"
if [[ -n "$logs_at" && -n "$rm_at" ]] && (( logs_at < rm_at )); then ok "logs before rm"; else bad "logs before rm" "logs=$logs_at rm=$rm_at"; fi
assert_eq "an existing log is not overwritten" "existing" "$(cat "$STATE_DIR/logs/code-5-6.jsonl")"
if [[ -e "$STATE_DIR/logs/pentest-3-4.jsonl" ]]; then bad "no log for a sandbox container" "created"; else ok "no log for a sandbox container"; fi

# The saved log keeps control characters escaped as \u00XX (C0, DEL, C1),
# so nothing reading the file (cat, grep, a terminal) gets them raw. A JSON
# line keeps its value.
printf '{"requested_host":"a\xc2\x9bb\x7fc"}\nnot json \x1b[1m\r\n' > "$T_TMP/raw.log"
rm -f "$STATE_DIR/logs/code-1-2.jsonl"
FAKE_PODMAN_LOGS="$T_TMP/raw.log" FAKE_PODMAN_PS="sbx-code-1-2-proxy" reap
saved="$STATE_DIR/logs/code-1-2.jsonl"
if LC_ALL=C grep -q $'\xc2\x9b\|\x7f\|\x1b\|\r' "$saved" 2>/dev/null; then
  bad "saved log: no raw control characters" "$(od -c "$saved" | head -3)"
else ok "saved log: no raw control characters"; fi
assert_eq "saved log: the JSON value is unchanged" True \
  "$(python3 -I -c 'import json, sys; print(json.loads(open(sys.argv[1]).readline())["requested_host"] == "a\u009bb\u007fc")' "$saved" 2>&1)"
assert_match "saved log: other lines escaped too" 'not json \\u001b\[1m\\u000d' "$(sed -n 2p "$saved")"

FAKE_PODMAN_RUNNING=true FAKE_PODMAN_PS="sbx-code-7-8-proxy" reap
assert_no_call "a running container is untouched" rm -f sbx-code-7-8-proxy

t_summary
