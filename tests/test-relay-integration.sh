#!/usr/bin/env bash
# tests/test-relay-integration.sh — integration test for the -p relay:
# real podman, production's sbx_start_relay.
#
# Setup as in a -p session: an --internal session network, the relay on the
# internal + podman networks, the client (sandbox stand-in) only on the
# internal network with host.containers.internal -> the relay. Two test
# servers on the host (tests/origin.py): A is relayed (on its own port and
# on 443), B is not.
#
# Covers:
#  1. a relayed port reaches A (also port < 1024 — unprivileged relay)
#  2. a host port that is not relayed (B) is not reachable
#  3. no direct egress to the internet from the client
#  4. without the relay the client does not reach the host either (layer 1,
#     control)
#  5. the relay is hardened (read-only rootfs, uid 65534; root in the krun
#     guest)
#
# Readiness is checked with curl (HTTP against the test server) instead of
# sbx_wait_tcp: the test only needs "the relay forwards", and plain HTTP
# clients keep the test free of raw socket tricks.
#
# Requires: podman, python3, harrbjorn/sbx-relay:latest (built from relay/
# when needed), a curl client image (SBX_CLIENT_IMAGE). Runtime as in
# production (SBX_RUNTIME, default krun; SBX_RUNTIME=crun without KVM).
# Run: bash tests/test-relay-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PODMAN="${PODMAN:-podman}"
CLIENT="${SBX_CLIENT_IMAGE:-docker.io/curlimages/curl:latest}"
die() { echo "ABORT $1" >&2; exit 1; }
command -v "$PODMAN" >/dev/null || die "podman not found"

source "$T_REPO/lib/sandbox.sh"
set +e
SBX_RUNTIME="${SBX_RUNTIME:-krun}"
sbx_check_runtime "$SBX_RUNTIME" || exit 1
RUNTIME_ARGS=(--runtime "$SBX_RUNTIME")
echo ">> runtime: $SBX_RUNTIME"

$PODMAN image inspect harrbjorn/sbx-relay:latest >/dev/null 2>&1 \
  || $PODMAN build -q -t harrbjorn/sbx-relay:latest "$T_REPO/relay" >/dev/null \
  || die "could not build harrbjorn/sbx-relay:latest"
$PODMAN image inspect "$CLIENT" >/dev/null 2>&1 || $PODMAN pull -q "$CLIENT" >/dev/null \
  || die "could not pull $CLIENT"

# ---- test servers on the host ------------------------------------------------
ORIGINS=()
start_origin() { # -> port on stdout
  local out="$T_TMP/origin-$1.out"
  python3 "$T_REPO/tests/origin.py" > "$out" 2>&1 &
  ORIGINS+=($!)
  for _ in $(seq 1 25); do grep -q '^origin-port=' "$out" && break; sleep 0.2; done
  sed -n 's/^origin-port=//p' "$out"
}
PA="$(start_origin a)"; PB="$(start_origin b)"
[[ -n "$PA" && -n "$PB" ]] || die "the test servers did not start"
echo ">> test servers: A=:$PA (relayed), B=:$PB (not relayed)"

S="relaytest-$(date +%s)-$$"
NET_NAME="sbx-$S-int"
cleanup() {
  [[ -n "$RELAY_NAME" ]] && $PODMAN rm -f "$RELAY_NAME" >/dev/null 2>&1
  $PODMAN network rm "$NET_NAME" >/dev/null 2>&1
  for p in "${ORIGINS[@]}"; do kill "$p" 2>/dev/null; done
  rm -rf "$T_TMP"
}
trap cleanup EXIT

sbx_wait_tcp() { # runtime net ip port... — HTTP readiness via curl (see header)
  local runtime="$1" net="$2" ip="$3" p; shift 3
  for p in "$@"; do
    $PODMAN run --rm --runtime "$runtime" --network "$net" --entrypoint sh "$CLIENT" -c '
      for _ in $(seq 1 60); do
        curl -s -o /dev/null --max-time 2 "http://$1:$2/" && exit 0; sleep 0.5
      done; exit 1' _ "$ip" "$p" || return 1
  done
}

$PODMAN network create --internal "$NET_NAME" >/dev/null || die "network create"
RELAY_NAME="sbx-$S-relay"   # before the subshell: cleanup must find it even when startup fails
( sbx_start_relay "$SBX_RUNTIME" "$PA:host.containers.internal:$PA" "443:host.containers.internal:$PA" ) \
  || die "the relay did not start"
RELAY_IP="$(sbx_container_ip "$RELAY_NAME" "$NET_NAME")"
echo ">> relay: $RELAY_NAME ($RELAY_IP)"

client() { # curl-args... — client on the internal network, host -> relay; same
           # runtime as the sandbox (--add-host must work in the krun guest)
  $PODMAN run --rm "${RUNTIME_ARGS[@]}" --network "$NET_NAME" --add-host "host.containers.internal:$RELAY_IP" \
    "$CLIENT" -sS --noproxy '*' --max-time 5 "$@" 2>&1
}

# 1. relayed port
assert_eq "1: relayed port reaches A"        "origin-home" "$(client "http://host.containers.internal:$PA/")"
assert_eq "1: relayed port 443 reaches A"    "origin-home" "$(client "http://host.containers.internal:443/")"

# 2. host port that is not relayed
out="$(client "http://host.containers.internal:$PB/")"; rc=$?
assert_ne    "2: port not relayed: fails"       0 "$rc"
assert_no_match "2: port not relayed: no answer from B" 'origin-home' "$out"

# 3. no direct egress
out="$(client -I https://example.com/)"; rc=$?
assert_ne    "3: no direct egress to the internet" 0 "$rc"

# 4. control: without the relay the client does not reach the host
out="$($PODMAN run --rm "${RUNTIME_ARGS[@]}" --network "$NET_NAME" "$CLIENT" -sS --noproxy '*' --max-time 5 "http://host.containers.internal:$PA/" 2>&1)"; rc=$?
assert_ne    "4: without relay: host not reachable" 0 "$rc"

# 5. hardening
assert_eq "5: read-only rootfs" true    "$($PODMAN inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$RELAY_NAME")"
# krun: root in the guest (guest kernel ignores --sysctl), see sbx_start_relay
want_user=65534:65534; [[ "$SBX_RUNTIME" == krun ]] && want_user=0:0
assert_eq "5: user ($SBX_RUNTIME)" "$want_user" "$($PODMAN inspect -f '{{.Config.User}}' "$RELAY_NAME")"

t_summary
