#!/usr/bin/env bash
# tests/test-ca-integration.sh — integration test for --ca-cert: a real
# `harrbjorn code` session against a TLS server on the host with a
# certificate from a generated test CA (stands in for a TLS-inspecting
# middlebox).
#
# The server is reached as https://host.containers.internal:<port> via the
# proxy (--net host:PORT). Covers, with and without --ca-cert:
#  1. curl (SSL_CERT_FILE/CURL_CA_BUNDLE)
#  2. node, TLS over a CONNECT tunnel (NODE_EXTRA_CA_CERTS)
#  3. python3 urllib (SSL_CERT_FILE)
#  4. git over HTTPS (GIT_SSL_CAINFO): no certificate errors
#
# Requires: podman, python3, openssl, built images harrbjorn/code:latest and
# harrbjorn/sbx-proxy:latest. Runtime as in production (SBX_RUNTIME).
# Run: bash tests/test-ca-integration.sh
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

# ---- TLS server on the host (0.0.0.0: pasta maps host.containers.internal
# to the host's primary address) ----------------------------------------------
python3 - "$C/srv.pem" "$C/srv.key" > "$T_TMP/tls.out" 2>&1 <<'PY' &
import http.server, ssl, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b = b"ca-ok"
        self.send_response(200); self.send_header("Content-Length", str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("0.0.0.0", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(sys.argv[1], sys.argv[2])
s.socket = ctx.wrap_socket(s.socket, server_side=True)
print(f"tls-port={s.server_address[1]}", flush=True)
s.serve_forever()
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
for _ in $(seq 1 25); do grep -q '^tls-port=' "$T_TMP/tls.out" && break; sleep 0.2; done
PORT="$(sed -n 's/^tls-port=//p' "$T_TMP/tls.out")"
[[ -n "$PORT" ]] || die "the TLS server did not start: $(cat "$T_TMP/tls.out")"
echo ">> TLS server: :$PORT"

# ---- probe in the sandbox ---------------------------------------------------
# shellcheck disable=SC2016  # expanded inside the sandbox
PROBE='h=host.containers.internal; u="https://$h:$1/"
echo "curl=$(curl -sS --max-time 10 "$u" 2>&1)"
echo "node=$(node -e "
const http=require(\"http\"),tls=require(\"tls\"),p=new URL(process.env.HTTPS_PROXY),[h,port]=process.argv.slice(1);
http.request({host:p.hostname,port:p.port,method:\"CONNECT\",path:h+\":\"+port}).on(\"connect\",(r,sock)=>{
  const t=tls.connect({socket:sock,servername:h},()=>t.write(\"GET / HTTP/1.0\\r\\nHost: \"+h+\"\\r\\n\\r\\n\"));
  let d=\"\";t.on(\"data\",c=>d+=c);t.on(\"end\",()=>console.log(d.split(\"\\r\\n\\r\\n\")[1]));t.on(\"error\",e=>console.log(\"ERR \"+e.code));
}).on(\"error\",e=>console.log(\"ERR \"+e.code)).end();" "$h" "$1")"
echo "python=$(python3 -c "import sys,urllib.request
try: print(urllib.request.urlopen(sys.argv[1],timeout=10).read().decode())
except Exception as e: print(\"ERR\",e)" "$u")"
echo "git=$(git ls-remote "${u}repo" 2>&1 | tr "\n" " ")"'

session() { # [--ca-cert FILE] -> probe output
  "$T_REPO/harrbjorn" code -w "$WD" --net "host:$PORT" "$@" sh -c "$PROBE" _ "$PORT" 2>"$T_TMP/session.err"
}
line() { sed -n "s/^$1=//p" <<< "$2"; }

out="$(session --ca-cert "$C/ca.pem")"
echo "$out"
assert_eq       "1: curl with CA"            ca-ok "$(line curl "$out")"
assert_eq       "2: node with CA"            ca-ok "$(line node "$out")"
assert_eq       "3: python with CA"          ca-ok "$(line python "$out")"
assert_no_match "4: git with CA: no certificate error" '[Cc]ertificate|SSL' "$(line git "$out")"
assert_match    "init reports the CA"        'extra CA installed' "$(cat "$T_TMP/session.err")"

out="$(session)"
echo "$out"
assert_match    "1: curl without CA fails"   'certificate' "$(line curl "$out")"
assert_match    "2: node without CA fails"   '^ERR ' "$(line node "$out")"
assert_match    "3: python without CA fails" 'CERTIFICATE_VERIFY_FAILED' "$(line python "$out")"
assert_match    "4: git without CA fails"    '[Cc]ertificate|SSL' "$(line git "$out")"

t_summary
