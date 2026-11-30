#!/usr/bin/env bash
# tests/test-host-python.sh — Python on the host never imports from workdir.
#
# sbx_main runs from the user's cwd, which is normally the workdir.
# `python3 -c` and `python3 -` put cwd first in sys.path, so a json.py the
# agent has put in the workdir (--work rw, or an applied overlay patch)
# would run on the host at the next start. The test plants stdlib names in
# the workdir and runs a session that hits all three host calls:
# sbx_uplink_dns (json, subprocess), sbx_private_addrs (ipaddress) and
# sbx_write_proxy_policy (ipaddress, re). Hermetic: fake podman
# (tests/main-harness.sh).
# Run: bash tests/test-host-python.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/tests/main-harness.sh"

MARK="$T_TMP/planted.log"
# plant MODULE... — put MODULE.py in the workdir (only these); each writes
# its name to $MARK when imported.
plant() {
  rm -f "$MARK" "$HH"/proj/*.py
  local m
  for m in "$@"; do
    printf 'open(%s, "a").write("%s\\n")\n' "'$MARK'" "$m" > "$HH/proj/$m.py"
  done
}

# --- sbx_uplink_dns alone: with no model the policy runs without
# ipaddress/re planted, and only the DNS lookup imports json and subprocess.
plant json subprocess
run_main true
assert_eq    "uplink-dns: no module imported from workdir" "" "$(cat "$MARK" 2>/dev/null)"
assert_eq    "uplink-dns: the session runs" 0 "$MAIN_RC"
assert_match "uplink-dns: DNS from resolvectl JSON" 'dns: 192\.0\.2\.53' "$MAIN_OUT"

# --- all three: external model on a name with a private address, so
# sbx_private_addrs runs too.
plant json subprocess ipaddress re
SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m FAKE_RESOLVE=10.1.2.3 \
  run_main true
assert_eq    "all: no module imported from workdir" "" "$(cat "$MARK" 2>/dev/null)"
assert_eq    "all: the session runs" 0 "$MAIN_RC"
# Not vacuous: the calls ran and gave the right answer.
assert_match "all: DNS from resolvectl JSON" 'dns: 192\.0\.2\.53' "$MAIN_OUT"
assert_match "all: policy has the model host" "'llm\.example\.net'" "$(cat "$PLOG.config/acl.yaml" 2>/dev/null)"
assert_match "all: private model address is port-limited" "'10\.1\.2\.3:443'" "$(cat "$PLOG.config/proxy.yaml" 2>/dev/null)"

# --- static: a new python3 call in lib/ without -I is caught here too. A
# call is python3 in command position: first on the line, after | ; & ( or $(.
# unisolated_calls FILE... — calls without -I, as file:line:text.
unisolated_calls() {
  grep -nE '(^[[:space:]]*|[|;&(][[:space:]]*)python3( |$)' "$@" \
    | grep -vE '^([^:]+:)?[0-9]+:[[:space:]]*#' \
    | grep -vE 'python3 -I( |$)' || true
}
assert_eq "static: all python3 calls in lib/ have -I" "" "$(unisolated_calls "$T_REPO"/lib/*.sh)"
# The check itself: without -I it finds the call.
printf 'x() {\n  python3 -c "import json"\n  echo hi | python3 - a <<EOF\n  # python3 -c ok\n  echo "error: python3 not found"\n}\n' > "$T_TMP/calls.sh"
assert_eq "static: the check finds calls without -I" 2 "$(unisolated_calls "$T_TMP/calls.sh" | wc -l)"

t_summary
