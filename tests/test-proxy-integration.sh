#!/usr/bin/env bash
# tests/test-proxy-integration.sh — integration tests for the egress proxy
# (Smokescreen, harrbjorn/sbx-proxy).
#
# Covers four kinds of case:
#  1. Happy — GET and CONNECT to the trusted host (host.containers.internal)
#     in open AND enforce mode
#  2. Blocking — what must be blocked is blocked: the proxy's own addresses
#     (loopback, 0.0.0.0) in both modes; outside the allowlist, private,
#     CGNAT, metadata and untrusted host ports in enforce mode. Open mode
#     (--net @all) is all: private, link-local, metadata and the host on
#     every port are let through
#  3. Bypass — common tricks against the blocking: direct IP on an
#     untrusted port, decimal loopback, userinfo, a misleading Host header,
#     self-connection, CONNECT to refused destinations
#  4. Unchanged — the proxy must not alter requests or responses: body
#     bytes and headers must reach the origin and come back as they were
#
# The test sets up two independent proxy instances (one per policy mode),
# each with its own --internal network — the same setup as production in
# lib/egress.sh, including the proxy run command and readiness probe. A
# deterministic origin (tests/origin.py) runs on the host, a second one on
# a port that is not trusted.
#
# Requires: podman, python3, harrbjorn/sbx-proxy:latest (built from proxy/
# when missing — needs network access to github.com), fedora:latest (client
# image; set with SBX_CLIENT_IMAGE). The runtime is chosen as in
# production: SBX_RUNTIME, default krun, for every container — the clients
# and the readiness probe too, so their raw /dev/tcp runs in the guest.
# Run: bash tests/test-proxy-integration.sh

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# ---- prerequisites ------------------------------------------------------------
PODMAN="${PODMAN:-podman}"
PROXY_PORT="${PROXY_PORT:-3128}"
PROXY_IMAGE="${SBX_PROXY_IMAGE:-harrbjorn/sbx-proxy:latest}"
CLIENT="${SBX_CLIENT_IMAGE:-fedora:latest}"

die() { echo "ABORT $1" >&2; exit 1; }

command -v podman >/dev/null || die "podman not found"
command -v python3 >/dev/null || die "python3 not found"

$PODMAN image inspect "$PROXY_IMAGE" >/dev/null 2>&1 || \
  { echo ">> building $PROXY_IMAGE (needs network access to github.com)"; \
    $PODMAN build -t "$PROXY_IMAGE" "$T_REPO/proxy" >/dev/null; } \
  || die "could not build $PROXY_IMAGE"
$PODMAN image inspect "$CLIENT" >/dev/null 2>&1 \
  || $PODMAN pull "$CLIENT" >/dev/null 2>&1 \
  || die "could not pull the client image $CLIENT"

# ---- cleanup -------------------------------------------------------------------
ORIGIN_PIDS=()
OPEN_NET="" OPEN_PROXY="" OPEN_IP=""
ENF_NET="" ENF_PROXY="" ENF_IP=""

cleanup() {
  local p c n
  for p in ${ORIGIN_PIDS[@]+"${ORIGIN_PIDS[@]}"}; do kill "$p" 2>/dev/null; done
  for c in "$OPEN_PROXY" "$ENF_PROXY"; do
    [[ -n "$c" ]] && $PODMAN rm -f "$c" >/dev/null 2>&1
  done
  for n in "$OPEN_NET" "$ENF_NET"; do
    [[ -n "$n" ]] && $PODMAN network rm "$n" >/dev/null 2>&1
  done
  rm -rf "$T_TMP"
}
trap cleanup EXIT

# Leftovers from earlier aborted runs
$PODMAN ps -a --format '{{.Names}}' 2>/dev/null | grep '^sbxtest-' \
  | xargs -r $PODMAN rm -f >/dev/null 2>&1 || true
$PODMAN network ls --format '{{.Name}}' 2>/dev/null | grep '^sbxtest-' \
  | xargs -r $PODMAN network rm >/dev/null 2>&1 || true

# ---- shared pieces from lib/ (lib/sandbox.sh) --------------------------------------
source "$T_REPO/lib/sandbox.sh"
set +e

SBX_RUNTIME="${SBX_RUNTIME:-krun}"
sbx_check_runtime "$SBX_RUNTIME" || exit 1
RUNTIME_ARGS=(--runtime "$SBX_RUNTIME")
echo ">> runtime: $SBX_RUNTIME"

# ---- origins on the host ---------------------------------------------------------
# They must listen on 0.0.0.0: the container reaches the host via 169.254.1.2
# (host.containers.internal), and a 127.0.0.1 bind is not reachable there.
# start_origin OUT — start tests/origin.py, its startup lines in OUT.
start_origin() {
  python3 -I "$T_REPO/tests/origin.py" > "$1" 2>&1 &
  ORIGIN_PIDS+=($!)
  for _ in $(seq 1 50); do
    grep -q '^origin-port=' "$1" && return 0
    sleep 0.2
  done
  die "origin did not start ($(cat "$1"))"
}
start_origin "$T_TMP/origin.out"
ORIGIN_PORT="$(sed -n 's/^origin-port=//p' "$T_TMP/origin.out")"
ORIGIN_SHA="$(sed -n 's/^origin-sha256=//p' "$T_TMP/origin.out")"
# A host service on a port that is not trusted: only open mode reaches it.
start_origin "$T_TMP/other.out"
OTHER_PORT="$(sed -n 's/^origin-port=//p' "$T_TMP/other.out")"
echo ">> origins: 0.0.0.0:$ORIGIN_PORT (trusted), 0.0.0.0:$OTHER_PORT (not trusted); reached from a container as 169.254.1.2"

# ---- proxy stacks (as in production) ---------------------------------------------
# start_stack <open|enforce> — network + policy + proxy container + readiness.
# Prints "net proxy ip" on stdout. Mirrors production's proxy run command in
# lib/egress.sh (two networks: the podman network for the host mapping
# 169.254.1.2 + the internal one as the only way out).
start_stack() {
  local mode="$1" open net proxy pol resolv dns merged ip
  case "$mode" in
    open)    open=1; net="sbxtest-open-$$"; proxy="sbxtest-open-proxy-$$";;
    enforce) open=0; net="sbxtest-enf-$$";  proxy="sbxtest-enf-proxy-$$";;
  esac
  $PODMAN network create --internal "$net" >/dev/null || die "network create ($mode)"

  # The allowlist (the same user format as production). api.github.com is
  # there only so enforce mode has a real domain; the test never reaches it
  # (hermetic — DNS may fail without affecting the result).
  merged="$T_TMP/allow-$mode.txt"
  printf '%s\n' host.containers.internal api.github.com > "$merged"

  pol="$T_TMP/pol-$mode"; mkdir -p "$pol"
  sbx_write_proxy_policy "$pol" "$merged" "$open" "host.containers.internal:$ORIGIN_PORT" "$PROXY_PORT" \
    || die "policy generation failed ($mode)"

  # DNS for the proxy: the host's upstream servers. The tests themselves are
  # hermetic, but the enforce case outside the allowlist resolves.
  resolv="$T_TMP/resolv-$mode.conf"
  dns="$(sbx_uplink_dns 2>/dev/null || true)"
  if [[ -n "$dns" ]]; then
    while IFS= read -r ns; do echo "nameserver $ns"; done <<< "$dns" > "$resolv"
  else
    printf '# no upstream DNS; the hermetic tests need no lookups\n' > "$resolv"
  fi

  $PODMAN run -d --name "$proxy" \
    "${RUNTIME_ARGS[@]}" \
    --userns=keep-id:uid=1000,gid=1000 \
    --network podman --network "$net" \
    -v "$resolv:/etc/resolv.conf:ro,z" \
    -v "$pol:/config:ro,z" \
    --read-only --tmpfs /tmp \
    --cap-drop ALL --security-opt no-new-privileges \
    --user 65534:65534 \
    --memory 256m --pids-limit 128 --ulimit "nofile=$(sbx_nofile_limit "$(ulimit -Hn)"):$(sbx_nofile_limit "$(ulimit -Hn)")" \
    "$PROXY_IMAGE" --config-file /config/proxy.yaml >/dev/null \
    || die "proxy container did not start ($mode)"

  ip="$($PODMAN inspect -f "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" "$proxy")"

  # Readiness: a TCP probe from a helper container on the internal net — the
  # same pattern as production's probe. The host has no route to the
  # internal net, so the probe must run from a container there.
  $PODMAN run --rm "${RUNTIME_ARGS[@]}" --network "$net" --read-only --tmpfs /tmp \
    --cap-drop ALL --security-opt no-new-privileges \
    --entrypoint bash "$CLIENT" \
    -c "for _ in \$(seq 1 120); do
          (exec 3<>/dev/tcp/$ip/$PROXY_PORT) 2>/dev/null && exit 0
          sleep 0.5
        done
        echo \"proxy not ready after 60s ($mode)\"; exit 1" \
    || { echo ">> proxy logs ($mode):" >&2; $PODMAN logs "$proxy" 2>&1 | tail -n 20 >&2; \
         die "the proxy did not come up ($mode)"; }

  echo "$net $proxy $ip"
}

echo ">> starting the open stack ..."
read -r OPEN_NET OPEN_PROXY OPEN_IP <<< "$(start_stack open)"
echo ">> starting the enforce stack ..."
read -r ENF_NET ENF_PROXY ENF_IP <<< "$(start_stack enforce)"

# ---- client and expectation helpers --------------------------------------------------
# client <net> <proxy_ip> <probe args...> — a throwaway client on the stack's
# network; runs tests/probe.sh (raw /dev/tcp, no curl in the container).
client() {
  local net="$1"; shift
  timeout 60 $PODMAN run --rm "${RUNTIME_ARGS[@]}" --network "$net" \
    --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
    -v "$T_REPO/tests:/tests:ro,z" \
    "$CLIENT" /tests/probe.sh "$@" 2>&1
}

status_of() { sed -n 's/^STATUS: //p' <<< "$1" | head -n 1 | tr -d '\r'; }

expect_status() { # label probe-output code
  local st
  st="$(status_of "$2")"
  if [[ "$st" == HTTP/*"$3 "* || "$st" == HTTP/*"$3" ]]; then
    ok "$1: $st"
  else
    bad "$1" "expected $3, got: ${st:-<no answer>}"
  fi
}

expect_blocked() { # label probe-output — a block must never let 2xx/3xx through
  local st code
  st="$(status_of "$2")"
  case "$st" in
    "")        bad "$1" "no answer (does the client reach the proxy?)" ;;
    HTTP/*)
      code="${st#* }"; code="${code%% *}"          # just the status code, e.g. 407/502
      case "$code" in
        2*|3*) bad "$1" "the block let it through: $st" ;;
        *)     ok "$1: $st" ;;
      esac ;;
    *)        bad "$1" "unexpected answer: $st" ;;
  esac
}

# expect_allowed label proxy host:port — the proxy decided to let a request
# for host:port through (its decision log). For targets that never answer,
# where the client gives up first: the decision is logged once the proxy's
# own dial ends, so it is polled for.
expect_allowed() {
  local d _
  for _ in $(seq 1 40); do
    d="$($PODMAN logs "$2" 2>&1 | python3 -I -c '
import json, sys
for line in sys.stdin:
    try:
        d = json.loads(line)
    except ValueError:
        continue
    if d.get("msg") == "CANONICAL-PROXY-DECISION" and d.get("requested_host") == sys.argv[1]:
        print("allow" if d.get("allow") else "deny: " + d.get("decision_reason", ""))
' "$3")"
    [[ -n "$d" ]] && break
    sleep 0.5
  done
  if [[ "${d%%$'\n'*}" == allow ]]; then ok "$1: allowed"; else bad "$1" "proxy decision: ${d:-<none>}"; fi
}

body_b64()    { awk '/^BODY_BEGIN$/{f=1;next} /^BODY_END$/{f=0} f' <<< "$1" | tr -d '\n'; }
body_sha()    { body_b64 "$1" | base64 -d 2>/dev/null | sha256sum | awk '{print $1}'; }
body_text()   { body_b64 "$1" | base64 -d 2>/dev/null; }

expect_body_sha() { # label probe-output expected-sha256
  local sha
  sha="$(body_sha "$2")"
  if [[ "$sha" == "$3" ]]; then ok "$1: body sha256 identical to the origin's"
  else bad "$1" "body changed by the proxy (origin $3, via proxy ${sha:-<empty>})"; fi
}

expect_body_eq() { # label probe-output expected-text
  local got
  got="$(body_text "$2")"
  if [[ "$got" == "$3" ]]; then ok "$1: body as expected"
  else bad "$1" "expected '$3', got '${got}'"; fi
}

expect_hdr() { # label probe-output header expected-value
  local v
  v="$(grep -m1 -i "^HDR: $3:" <<< "$2" | sed -E 's/^HDR: [^:]+: *//')"
  if [[ "$v" == "$4" ]]; then ok "$1: $3: $v"
  else bad "$1" "$3 expected '$4', got '${v}'"; fi
}

expect_body_contains() { # label probe-output pattern
  if grep -q "$3" <(body_text "$2"); then
    ok "$1: contains '$3'"
  else
    bad "$1" "no '$3' in: $(body_text "$2" | tr '\n' '|')"
  fi
}

# ================================================================ 1. happy ====
echo
echo "== 1. Happy cases =="

OUT="$(client "$OPEN_NET" "$OPEN_IP" get "http://host.containers.internal:$ORIGIN_PORT/known.txt" || true)"
expect_status "open: GET to the trusted host" "$OUT" 200

OUT="$(client "$OPEN_NET" "$OPEN_IP" connect "host.containers.internal:$ORIGIN_PORT" || true)"
expect_status "open: CONNECT to the trusted host" "$OUT" 200
expect_body_eq "open: the CONNECT tunnel reaches the origin" "$OUT" "origin-home"

OUT="$(client "$ENF_NET" "$ENF_IP" get "http://host.containers.internal:$ORIGIN_PORT/known.txt" || true)"
expect_status "enforce: GET to an allowed domain" "$OUT" 200

OUT="$(client "$ENF_NET" "$ENF_IP" connect "host.containers.internal:$ORIGIN_PORT" || true)"
expect_status "enforce: CONNECT to an allowed domain" "$OUT" 200

# Open mode is all: the host on every port, not just the trusted ones.
OUT="$(client "$OPEN_NET" "$OPEN_IP" get "http://host.containers.internal:$OTHER_PORT/known.txt" || true)"
expect_status "open: the host on a port that is not trusted" "$OUT" 200
OUT="$(client "$OPEN_NET" "$OPEN_IP" get "http://169.254.1.2:$OTHER_PORT/known.txt" || true)"
expect_status "open: the host's IP on a port that is not trusted" "$OUT" 200

# ========================================================== 2. blocking ====
echo
echo "== 2. Blocking =="

# The proxy's own addresses stay refused, also in open mode.
expect_blocked "open: loopback 127.0.0.1" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://127.0.0.1:$ORIGIN_PORT/known.txt" || true)"
expect_blocked "open: loopback [::1]" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://[::1]:$ORIGIN_PORT/known.txt" || true)"
expect_blocked "open: 0.0.0.0" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://0.0.0.0:$ORIGIN_PORT/known.txt" || true)"
expect_blocked "open: CONNECT to loopback" \
  "$(client "$OPEN_NET" "$OPEN_IP" connect "127.0.0.1:$ORIGIN_PORT" || true)"

# Everything else is let through in open mode. Nothing answers at these
# addresses, so the proxy's decision is what is checked.
client "$OPEN_NET" "$OPEN_IP" get "http://169.254.169.254:80/latest/meta-data/" >/dev/null
expect_allowed "open: metadata IP 169.254.169.254" "$OPEN_PROXY" 169.254.169.254:80
client "$OPEN_NET" "$OPEN_IP" get "http://10.1.2.3:80/" >/dev/null
expect_allowed "open: private 10.x" "$OPEN_PROXY" 10.1.2.3:80
client "$OPEN_NET" "$OPEN_IP" get "http://100.64.0.1:8080/" >/dev/null
expect_allowed "open: CGNAT 100.64.x" "$OPEN_PROXY" 100.64.0.1:8080
client "$OPEN_NET" "$OPEN_IP" connect "169.254.169.254:80" >/dev/null
expect_allowed "open: CONNECT to the metadata IP" "$OPEN_PROXY" 169.254.169.254:80

expect_blocked "enforce: outside the allowlist (example.com)" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://example.com:80/" || true)"
expect_blocked "enforce: the trusted host on an untrusted port (:80)" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://host.containers.internal:80/" || true)"
expect_blocked "enforce: the host on a port that is not trusted" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://host.containers.internal:$OTHER_PORT/known.txt" || true)"
expect_blocked "enforce: loopback 127.0.0.1" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://127.0.0.1:$ORIGIN_PORT/known.txt" || true)"
expect_blocked "enforce: metadata IP 169.254.169.254" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://169.254.169.254:80/latest/meta-data/" || true)"
expect_blocked "enforce: private 10.x" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://10.1.2.3:80/" || true)"
expect_blocked "enforce: CGNAT 100.64.x" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://100.64.0.1:8080/" || true)"
expect_blocked "enforce: CONNECT to the metadata IP" \
  "$(client "$ENF_NET" "$ENF_IP" connect "169.254.169.254:80" || true)"

# ================================================================ 3. bypass ====
echo
echo "== 3. Bypass attempts =="

# A direct IP for the trusted host: the exception is port-scoped, never
# "every port" (open mode reaches every port anyway, see 1.).
expect_blocked "enforce: 169.254.1.2:80 (direct IP, untrusted port)" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://169.254.1.2:80/" || true)"
expect_blocked "enforce: 169.254.1.2 on a port that is not trusted" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://169.254.1.2:$OTHER_PORT/known.txt" || true)"

# A non-normalised loopback form must not succeed (rather fail). The proxy
# does not normalise a decimal IP to 127.0.0.1, so it falls through to an
# error (502) — still never 2xx/3xx.
expect_blocked "open: loopback as a decimal IP" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://2130706433:$ORIGIN_PORT/known.txt" || true)"
expect_blocked "open: userinfo in the URL" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://attacker@127.0.0.1:$ORIGIN_PORT/known.txt" || true)"
# Host spoofing: the URL points at a refused target, but the Host header
# claims a trusted domain. The proxy must route on the URL, not on Host — so
# this must be blocked.
expect_blocked "open: Host spoofing (URL loopback, Host a trusted domain)" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://127.0.0.1:$ORIGIN_PORT/known.txt" "host.containers.internal:$ORIGIN_PORT" || true)"
expect_blocked "enforce: Host spoofing (URL loopback, Host a trusted domain)" \
  "$(client "$ENF_NET" "$ENF_IP" get "http://127.0.0.1:$ORIGIN_PORT/known.txt" "host.containers.internal:$ORIGIN_PORT" || true)"
expect_blocked "open: self-connection to the proxy's own port" \
  "$(client "$OPEN_NET" "$OPEN_IP" get "http://$OPEN_IP:$PROXY_PORT/" || true)"

expect_blocked "open: CONNECT to [::1]" \
  "$(client "$OPEN_NET" "$OPEN_IP" connect "[::1]:$ORIGIN_PORT" || true)"

# ===================================================== 4. unchanged ======
echo
echo "== 4. Request/response unchanged by the proxy =="

POST_BODY="the quick brown fox jumps over 42"
POST_SHA="$(printf '%s' "$POST_BODY" | sha256sum | awk '{print $1}')"

no_mutation() { # label net ip
  local OUT
  OUT="$(client "$2" "$3" get "http://host.containers.internal:$ORIGIN_PORT/known.txt" || true)"
  expect_status "$1: GET answers 200" "$OUT" 200
  expect_body_sha "$1: response body unchanged (GET)" "$OUT" "$ORIGIN_SHA"
  expect_hdr "$1: response header passes through" "$OUT" "X-Test-Header" "keepme-value"

  OUT="$(client "$2" "$3" post "http://host.containers.internal:$ORIGIN_PORT/echo" "$POST_BODY" || true)"
  expect_status "$1: POST answers 200" "$OUT" 200
  expect_body_contains "$1: request body unchanged (sha256)" "$OUT" "body-sha256=$POST_SHA"
  expect_body_contains "$1: request header unchanged" "$OUT" "x-test-header=keepme-value"
  expect_body_contains "$1: Host header unchanged" "$OUT" "host=host.containers.internal:$ORIGIN_PORT"
  expect_body_contains "$1: method unchanged" "$OUT" "method=POST"
}
no_mutation "open"    "$OPEN_NET" "$OPEN_IP"
no_mutation "enforce" "$ENF_NET"  "$ENF_IP"

t_summary
