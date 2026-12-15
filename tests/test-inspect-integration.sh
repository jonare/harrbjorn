#!/usr/bin/env bash
# tests/test-inspect-integration.sh — integration test for TLS inspection:
# real `harrbjorn code` sessions against a server on the host that routes
# on the Host header, the way a reverse proxy or ingress with virtual hosts
# does.
#
# The server answers "vhost=<Host>" over HTTPS (certificate from a test CA)
# and over plain HTTP, reached as host.containers.internal:<port> via the
# proxy (--net host:PORT). A Host other than the allowed one stands for
# another service behind the same address. Covers:
#  1. inspected (the default), without --ca-cert: the session trusts the
#     proxy's session CA and reaches the allowed Host
#  2. inspected: a Host the allowlist does not have is refused inside the
#     CONNECT tunnel
#  3. inspected: plain HTTP inside a CONNECT tunnel (curl -p) gets nowhere
#  4. inspected: a streamed response (SSE) arrives as it is written
#  5. --no-inspect (with --ca-cert for the origin): the tunnel is not looked
#     into — a foreign Host and plain HTTP over CONNECT reach the server (the
#     documented cost of the opt-out)
# An IP entry (192.0.2.7, never reached) is in the allowlist too, so the
# proxy must start with an IP in mitm_domains.
#
# Requires: podman, python3, openssl, built images harrbjorn/code:latest and
# harrbjorn/sbx-proxy:latest. Runtime as in production (SBX_RUNTIME).
# Run: bash tests/test-inspect-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

die() { echo "ABORT $1" >&2; exit 1; }
for img in harrbjorn/code:latest harrbjorn/sbx-proxy:latest; do
  podman image inspect "$img" >/dev/null 2>&1 || die "$img missing (build with harrbjorn code --rebuild)"
done

# ---- test CA and server certificate for host.containers.internal -----------
C="$T_TMP/certs"; mkdir -p "$C"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$C/ca.key" -out "$C/ca.pem" -days 2 -subj /CN=harrbjorn-test-ca \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign 2>/dev/null \
  || die "test CA"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$C/srv.key" -out "$C/srv.csr" -subj /CN=host.containers.internal 2>/dev/null
printf 'subjectAltName=DNS:host.containers.internal\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > "$C/ext"
openssl x509 -req -in "$C/srv.csr" -CA "$C/ca.pem" -CAkey "$C/ca.key" -CAcreateserial \
  -out "$C/srv.pem" -days 2 -extfile "$C/ext" 2>/dev/null || die "server certificate"

# ---- the server on the host: HTTPS and plain HTTP (0.0.0.0: pasta maps
# host.containers.internal to the host's primary address) ---------------------
# GET /stream writes one SSE event, waits 3s, writes another.
python3 - "$C/srv.pem" "$C/srv.key" > "$T_TMP/srv.out" 2>&1 <<'PY' &
import http.server, ssl, sys, threading, time
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/stream":
            self.send_response(200); self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            self.wfile.write(b"data: first\n\n"); self.wfile.flush()
            time.sleep(3)
            self.wfile.write(b"data: last\n\n")
            return
        b = ("vhost=" + self.headers.get("Host", "")).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
tls = http.server.ThreadingHTTPServer(("0.0.0.0", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(sys.argv[1], sys.argv[2])
tls.socket = ctx.wrap_socket(tls.socket, server_side=True)
plain = http.server.ThreadingHTTPServer(("0.0.0.0", 0), H)
threading.Thread(target=plain.serve_forever, daemon=True).start()
print(f"tls-port={tls.server_address[1]}", flush=True)
print(f"plain-port={plain.server_address[1]}", flush=True)
tls.serve_forever()
PY
SRV=$!
WD="$T_TMP/wd"; mkdir -p "$WD"
cleanup() {
  kill "$SRV" 2>/dev/null
  ( source "$T_REPO/lib/sandbox.sh"; set +e
    podman unshare rm -rf "$(sbx_agent_home "$STATE_DIR" code "$WD")" )
  rm -rf "$T_TMP"
}
trap cleanup EXIT
for _ in $(seq 1 25); do grep -q '^plain-port=' "$T_TMP/srv.out" && break; sleep 0.2; done
TLS_PORT="$(sed -n 's/^tls-port=//p' "$T_TMP/srv.out")"
PLAIN_PORT="$(sed -n 's/^plain-port=//p' "$T_TMP/srv.out")"
[[ -n "$TLS_PORT" && -n "$PLAIN_PORT" ]] || die "the server did not start: $(cat "$T_TMP/srv.out")"
echo ">> server: https :$TLS_PORT, http :$PLAIN_PORT"

# ---- probe in the sandbox ---------------------------------------------------
# shellcheck disable=SC2016  # expanded inside the sandbox
PROBE='h=host.containers.internal; foreign=banana.example.com
c() { curl -sS --max-time 10 -w " code=%{http_code}" "$@" 2>&1 | tr "\n" " "; }
echo "own=$(c "https://$h:$1/")"
echo "foreign=$(c -H "Host: $foreign" "https://$h:$1/")"
echo "tunnel=$(c -p -H "Host: $foreign" "http://$h:$2/")"
echo "stream=$(python3 -c "import sys,time,urllib.request
t=time.monotonic(); r=urllib.request.urlopen(sys.argv[1],timeout=15)
r.readline(); a=time.monotonic()-t; r.read(); b=time.monotonic()-t
print(f\"{a:.1f} {b:.1f}\")" "https://$h:$1/stream" 2>&1 | tail -1)"'

session() { # [harrbjorn options] -> probe output
  "$T_REPO/harrbjorn" code -w "$WD" --net "host:$TLS_PORT,host:$PLAIN_PORT,192.0.2.7" "$@" \
    sh -c "$PROBE" _ "$TLS_PORT" "$PLAIN_PORT" 2>"$T_TMP/session.err"
}
line() { sed -n "s/^$1=//p" <<< "$2"; }

out="$(session)"
echo "$out"
assert_eq       "1: inspected: the allowed Host"            "vhost=host.containers.internal:$TLS_PORT code=200" "$(line own "$out")"
# Refused by the proxy inside the tunnel: TLS worked, the answer is the
# proxy's, not the server's.
assert_match    "2: inspected: a foreign Host is refused by the proxy" ' code=4[0-9][0-9]' "$(line foreign "$out")"
assert_no_match "2: inspected: ... and never reaches the server" 'vhost=' "$(line foreign "$out")"
assert_no_match "3: inspected: plain HTTP over CONNECT"     'vhost=' "$(line tunnel "$out")"
read -r first total <<< "$(line stream "$out")"
if [[ "$first" =~ ^[0-9.]+$ && "$total" =~ ^[0-9.]+$ ]] \
   && awk -v f="$first" -v t="$total" 'BEGIN { exit !(f < 2 && t >= 3) }'; then
  ok "4: inspected: the stream arrives as it is written (first ${first}s, all ${total}s)"
else
  bad "4: inspected: the stream arrives as it is written" "got '$(line stream "$out")'"
fi
assert_no_match "inspected: no opt-out warning"             'no-inspect' "$(cat "$T_TMP/session.err")"

out="$(session --no-inspect --ca-cert "$C/ca.pem")"
echo "$out"
assert_eq       "5: --no-inspect: the allowed Host"         "vhost=host.containers.internal:$TLS_PORT code=200" "$(line own "$out")"
assert_eq       "5: --no-inspect: a foreign Host gets through" "vhost=banana.example.com code=200" "$(line foreign "$out")"
assert_eq       "5: --no-inspect: plain HTTP over CONNECT"  "vhost=banana.example.com code=200" "$(line tunnel "$out")"
assert_match    "5: --no-inspect: warned about"             'warn: --no-inspect' "$(cat "$T_TMP/session.err")"

t_summary
