#!/usr/bin/env bash
# tests/test-probe.sh — what tests/probe.sh, the integration tests' client,
# sends. Hermetic: PROBE_CONN points it at a file instead of the proxy, so
# the request lands there and nothing answers.
# Run: bash tests/test-probe.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# probe ARGS... — run probe.sh (the proxy's IP first); the request it sent,
# without CRs, in REQ.
probe() {
  : > "$T_TMP/conn"
  PROBE_CONN="$T_TMP/conn" bash "$T_REPO/tests/probe.sh" 192.0.2.1 "$@" >/dev/null 2>&1
  REQ="$(tr -d '\r' < "$T_TMP/conn")"
}

probe get http://h.example:8080/known.txt
assert_eq "get: absolute URI"     "GET http://h.example:8080/known.txt HTTP/1.1" "$(head -n 1 <<< "$REQ")"
assert_eq "get: Host from the URL" "Host: h.example:8080" "$(grep '^Host:' <<< "$REQ")"

# The Host-spoofing cases send a URL and a Host header that disagree.
probe get http://127.0.0.1:8080/known.txt spoofed.example
assert_eq "get HOST: the URL is kept" "GET http://127.0.0.1:8080/known.txt HTTP/1.1" "$(head -n 1 <<< "$REQ")"
assert_eq "get HOST: Host is HOST"   "Host: spoofed.example" "$(grep '^Host:' <<< "$REQ")"

t_summary
