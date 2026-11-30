#!/usr/bin/env bash
# tests/test-burp-chain-integration.sh — integration test for -p with an
# allowlist: production's sbx_start_proxy (upstream mode) and
# sbx_burp_chained against a fake Burp on the host (tests/fake-burp.py).
#
# The chain in a -p session: sandbox → relay → Burp → Smokescreen → target.
# Burp has harrbjorn's Smokescreen as its upstream proxy, so Smokescreen
# resolves and connects to the target itself: the ACL and IP filter apply to
# the IP it dials, and Burp's own DNS lookups play no part. The relay
# (sandbox → Burp) is unchanged and tested in test-relay-integration.sh;
# here the client is curl on the host.
#
# Rejected alternative: Smokescreen in front of Burp
# (--upstream-*-proxy-addr). Smokescreen passes the name on, so Burp
# resolves it again (DNS rebinding past the IP filter), and the IP filter
# also applies to Smokescreen's own dial to Burp — the exception for it
# (allow_addresses) lets the client reach Burp itself.
#
#   curl ─ fake-burp (127.0.0.1) ─ 127.0.0.1:<port> ─ Smokescreen ─ podman network ─ origin
#
# Covers:
#  1. Smokescreen published only on the host's loopback, only on the podman
#     network
#  2. an allowed target (IP literal, CONNECT and plain HTTP) is reached
#     through the chain
#  3. enforce: names outside the allowlist and loopback are refused
#  4. open (--net @all): the IP filter also lets loopback through (@all is
#     all), the allowed target is reached
#  5. the canary check: chained Burp is accepted, direct Burp is refused
#     (both modes)
#
# Runtime: SBX_RUNTIME (default krun) as in production, for Smokescreen and
# origin (the target, outside the sandbox) alike.
# Requires: podman, curl and python3 on the host, harrbjorn/sbx-proxy:latest,
# harrbjorn/code:latest (origin).
# Run: bash tests/test-burp-chain-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PODMAN="${PODMAN:-podman}"
die() { echo "ABORT $1" >&2; exit 1; }
command -v "$PODMAN" >/dev/null || die "podman not found"
command -v curl >/dev/null || die "curl not found on the host"

source "$T_REPO/lib/sandbox.sh"
set +e
SBX_RUNTIME="${SBX_RUNTIME:-krun}"
sbx_check_runtime "$SBX_RUNTIME" || exit 1
RUNTIME_ARGS=(--runtime "$SBX_RUNTIME")
echo ">> runtime: $SBX_RUNTIME"
for img in harrbjorn/sbx-proxy:latest harrbjorn/code:latest; do
  $PODMAN image inspect "$img" >/dev/null 2>&1 || die "image $img missing"
done

ID="sbxtest-chain-$$"
ORIGIN="$ID-origin"
BURPS=() STACKS=()
cleanup() {
  local c p
  for p in ${BURPS[@]+"${BURPS[@]}"}; do kill "$p" 2>/dev/null; done
  for c in ${STACKS[@]+"${STACKS[@]}"} "$ORIGIN"; do $PODMAN rm -f -t 1 "$c" >/dev/null 2>&1; done
  rm -rf "$T_TMP"
}
trap cleanup EXIT
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# ---- origin (the target) on the podman network ------------------------------
$PODMAN run -d --name "$ORIGIN" "${RUNTIME_ARGS[@]}" --network podman \
  -v "$T_REPO/tests/origin.py:/origin.py:ro,z" --read-only --cap-drop ALL \
  --entrypoint python3 harrbjorn/code:latest /origin.py 8080 >/dev/null || die "origin did not start"
O_IP="$($PODMAN inspect -f '{{(index .NetworkSettings.Networks "podman").IPAddress}}' "$ORIGIN")"

# ---- Smokescreen via production's sbx_start_proxy (upstream mode) ----------
# As in sbx_main with -p: the target as an IP literal (--net), no other
# entries, and no trusted host ports (they go via the relay).
STATE_DIR="$T_TMP/state" NET_NAME="" NOFILE="$(sbx_nofile_limit "$(ulimit -Hn)")"
start_stack() { # name open(0|1) port
  PROXY_NAME="$1"; STACKS+=("$1")
  ( sbx_proxy_config "$1" "$2" "" "$O_IP:8080" && sbx_start_proxy "$1" "$SBX_RUNTIME" "$NOFILE" "$2" "$3" ) \
    || die "sbx_start_proxy ($1)"
}
# start_burp UPSTREAM_PORT|"" — fake Burp on the host's loopback; sets BURP_PORT
start_burp() {
  BURP_PORT="$(free_port)"; local out="$T_TMP/burp-$BURP_PORT.out" _
  BIND=127.0.0.1 UPSTREAM="${1:+127.0.0.1:$1}" python3 "$T_REPO/tests/fake-burp.py" "$BURP_PORT" > "$out" 2>&1 &
  BURPS+=($!)
  for _ in $(seq 1 25); do grep -q listening "$out" && return 0; sleep 0.2; done
  die "fake-burp did not start ($(cat "$out"))"
}
via() { # burp-port curl-args...
  local b="$1"; shift
  curl -sS -i --max-time 15 --noproxy '' -x "http://127.0.0.1:$b" "$@" 2>&1
}

P_ENF="$(free_port)"; start_stack "$ID-enf" 0 "$P_ENF"
start_burp "$P_ENF"; B_ENF="$BURP_PORT"
P_OPEN="$(free_port)"; start_stack "$ID-open" 1 "$P_OPEN"
start_burp "$P_OPEN"; B_OPEN="$BURP_PORT"
start_burp ""; B_DIRECT="$BURP_PORT"
echo ">> origin $O_IP; enforce 127.0.0.1:$P_ENF (burp :$B_ENF); open 127.0.0.1:$P_OPEN (burp :$B_OPEN); direct burp :$B_DIRECT"

# ---- 1. publishing ----------------------------------------------------------
assert_eq "1: published only on loopback" "127.0.0.1:$P_ENF" "$($PODMAN port "$ID-enf" 3128/tcp)"
assert_eq "1: only on the podman network" podman \
  "$($PODMAN inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$ID-enf" | xargs)"

# ---- 2. allowed target through the chain ------------------------------------
assert_match "2: plain HTTP to an allowed IP literal" origin-home "$(via "$B_ENF" "http://$O_IP:8080/")"
assert_match "2: CONNECT to an allowed IP literal"    origin-home "$(via "$B_ENF" -p "http://$O_IP:8080/")"

# ---- 3. enforce -------------------------------------------------------------
out="$(via "$B_ENF" http://denied.example/)"
assert_match    "3: enforce: name outside the allowlist refused" 'X-Smokescreen-Error: [^[:cntrl:]]*denied\.example' "$out"
out="$(via "$B_ENF" http://127.0.0.1:9/)"
assert_match    "3: enforce: loopback refused"                   'X-Smokescreen-Error' "$out"

# ---- 4. open ----------------------------------------------------------------
# Nothing listens on the proxy's own 127.0.0.1:9, so the answer is an error;
# what is checked is that the IP filter did not stop it and that the proxy
# let it through.
out="$(via "$B_OPEN" http://127.0.0.1:9/)"
assert_no_match "4: open: loopback not stopped by the IP filter" 'Not Global Unicast' "$out"
assert_match "4: open: the proxy lets loopback through" '"allow":true[^}]*"requested_host":"127\.0\.0\.1:9"' \
  "$($PODMAN logs "$ID-open" 2>&1 | grep CANONICAL-PROXY-DECISION)"
assert_match "4: open: the allowed target is reached"  origin-home "$(via "$B_OPEN" "http://$O_IP:8080/")"

# ---- 5. the canary check ----------------------------------------------------
assert_ok    "5: enforce: chained Burp accepted" sbx_burp_chained "$ID-enf"  "127.0.0.1:$B_ENF"
assert_fails "5: enforce: direct Burp refused"   sbx_burp_chained "$ID-enf"  "127.0.0.1:$B_DIRECT"
assert_ok    "5: open: chained Burp accepted"    sbx_burp_chained "$ID-open" "127.0.0.1:$B_OPEN"
assert_fails "5: open: direct Burp refused"      sbx_burp_chained "$ID-open" "127.0.0.1:$B_DIRECT"

t_summary
