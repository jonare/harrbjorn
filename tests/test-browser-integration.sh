#!/usr/bin/env bash
# tests/test-browser-integration.sh — integration test for the headless
# browser (Playwright + Chromium headless shell, tests/test-image-tools.sh):
# real `harrbjorn code` and `harrbjorn security` sessions render an SPA on
# the host.
#
# The SPA is served over HTTPS with a certificate from a generated test CA
# (stands in for a TLS-inspecting middlebox or Burp) and reached as
# https://host.containers.internal:<port> via the proxy (--net host:PORT).
# Its content is built by JS from a fetch(), so curl never sees it. Covers:
#  1. with --ca-cert, in both images: a script in /work does
#     require('playwright'), Chromium goes out through the proxy env, trusts
#     the CA (NSS store from sbx-init.sh) and renders the SPA
#  2. curl gets the page without the content (it is built by JS)
#  3. without --ca-cert, resuming the session that had it (same HOME): the
#     certificate is refused (the previous run's CA is not left in the store)
#
# Requires: podman, python3, openssl, built images harrbjorn/code:latest,
# harrbjorn/pentest:latest (built after code) and harrbjorn/sbx-proxy:latest.
# Runtime as in production (SBX_RUNTIME).
# Run: bash tests/test-browser-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

die() { echo "ABORT $1" >&2; exit 1; }
for img in harrbjorn/code:latest harrbjorn/pentest:latest harrbjorn/sbx-proxy:latest; do
  podman image inspect "$img" >/dev/null 2>&1 || die "$img missing (build with harrbjorn security --rebuild true)"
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

# ---- the SPA on the host (0.0.0.0: pasta maps host.containers.internal to
# the host's primary address) --------------------------------------------------
python3 - "$C/srv.pem" "$C/srv.key" > "$T_TMP/spa.out" 2>&1 <<'PY' &
import http.server, ssl, sys
PAGES = {
    "/": ("text/html", b"<!doctype html><title>spa</title><div id=app>loading</div><script>"
          b"fetch('/api').then(r => r.json()).then(d => {"
          b"document.getElementById('app').textContent = 'rendered:' + d.v; });</script>"),
    "/api": ("application/json", b'{"v": "spa-ok"}'),
}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ctype, body = PAGES.get(self.path, ("text/plain", b"not found"))
        self.send_response(200 if self.path in PAGES else 404)
        self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("0.0.0.0", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(sys.argv[1], sys.argv[2])
s.socket = ctx.wrap_socket(s.socket, server_side=True)
print(f"spa-port={s.server_address[1]}", flush=True)
s.serve_forever()
PY
SRV=$!
WD="$T_TMP/wd"; mkdir -p "$WD"
cleanup() {
  kill "$SRV" 2>/dev/null
  ( source "$T_REPO/lib/sandbox.sh"; set +e
    for uc in code security; do podman unshare rm -rf "$(sbx_agent_home "$STATE_DIR" "$uc" "$WD")"; done )
  rm -rf "$T_TMP"
}
trap cleanup EXIT
for _ in $(seq 1 25); do grep -q '^spa-port=' "$T_TMP/spa.out" && break; sleep 0.2; done
PORT="$(sed -n 's/^spa-port=//p' "$T_TMP/spa.out")"
[[ -n "$PORT" ]] || die "the SPA server did not start: $(cat "$T_TMP/spa.out")"
echo ">> SPA: :$PORT"

# ---- the probe: a script in the workdir, as an agent would write it --------
cat > "$WD/render.js" <<'JS'
const { chromium } = require('playwright');
(async () => {
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage();
    await page.goto(process.argv[2], { timeout: 30000 });
    await page.waitForFunction(() => document.getElementById('app').textContent.startsWith('rendered:'),
                               null, { timeout: 30000 });
    console.log('browser=' + await page.textContent('#app'));
  } catch (e) {
    console.log('browser=ERR ' + e.message.split('\n')[0]);
  }
  await browser.close();
})();
JS
# shellcheck disable=SC2016  # expanded inside the sandbox
PROBE='u="https://host.containers.internal:$1/"
node render.js "$u"
[ -f "$HOME/.pki/nssdb/cert9.db" ] && echo nssdb=yes
echo "curl=$(curl -sS --max-time 10 "$u" 2>&1 | tr -d "\n")"'

session() { # usecase [harrbjorn flags...] -> probe output; harrbjorn's own output in OUT_HB
  local uc="$1"; shift
  "$T_REPO/harrbjorn" "$uc" -w "$WD" --net "host:$PORT" "$@" sh -c "$PROBE" _ "$PORT" > "$T_TMP/session.out" 2>&1
  sed -n '/^\(browser\|curl\|nssdb\)=/p' "$T_TMP/session.out"
  OUT_HB="$(cat "$T_TMP/session.out")"
}
line() { sed -n "s/^$1=//p" <<< "$2"; }

for uc in code security; do
  session "$uc" --ca-cert "$C/ca.pem" > "$T_TMP/probe.out"; out="$(cat "$T_TMP/probe.out")"
  echo "$out"
  assert_eq       "1: $uc: the browser renders the SPA with the CA" rendered:spa-ok "$(line browser "$out")"
  assert_match    "2: $uc: curl gets the page"                       'id=app>loading<' "$(line curl "$out")"
  assert_no_match "2: $uc: curl does not get the content"            'spa-ok' "$(line curl "$out")"

  session "$uc" --resume > "$T_TMP/probe.out"; out="$(cat "$T_TMP/probe.out")"
  echo "$out"
  assert_match    "3: $uc: the session is resumed"                   '>> session: [^ ]* \(resumed\)' "$OUT_HB"
  assert_eq       "3: $uc: the NSS store from the run with the CA is there" yes "$(line nssdb "$out")"
  assert_match    "3: $uc: without the CA the browser refuses the certificate" \
                  '^ERR .*ERR_CERT_AUTHORITY_INVALID' "$(line browser "$out")"
done

t_summary
