#!/usr/bin/env bash
# tests/test-pi-model-integration.sh — pi in the code image against the
# model config sbx-init.sh writes from SBX_MODEL_*: real pi, a fake
# OpenAI-compatible server inside the same container (no network, no host
# service).
#
# Covers that pi, without flags:
#  1. uses the harrbjorn provider and SBX_MODEL as the default
#  2. speaks the OpenAI API (POST .../v1/chat/completions)
#  3. sends the key as `Authorization: Bearer` (what vLLM's --api-key checks)
#  4. sends no reasoning_effort without SBX_MODEL_REASONING_EFFORT, and the
#     level with it — the system prompt as role system either way
#
# sbx-init.sh is taken from the source (mounted), not from the image, so the
# test covers the code in the repo; pi is the image's.
#
# Requires: podman, harrbjorn/code:latest. Runtime SBX_RUNTIME (default krun;
# SBX_RUNTIME=crun without KVM).
# Run: bash tests/test-pi-model-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PODMAN="${PODMAN:-podman}"
IMAGE="${SBX_IMAGE:-harrbjorn/code:latest}"
die() { echo "ABORT $1" >&2; exit 1; }
command -v "$PODMAN" >/dev/null || die "podman not found"
"$PODMAN" image exists "$IMAGE" || die "$IMAGE missing (harrbjorn code --rebuild)"

# Fake server: logs path, Authorization and body; answers with a
# minimal streamed chat completion.
cat > "$T_TMP/fake.py" <<'PY'
import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with open("/tmp/req.log", "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("Authorization"),
                                "body": json.loads(body or b"{}")}) + "\n")
        chunk = lambda d, fr: "data: " + json.dumps({"id": "x", "object": "chat.completion.chunk",
            "created": 0, "model": "m", "choices": [{"index": 0, "delta": d, "finish_reason": fr}]}) + "\n\n"
        out = chunk({"role": "assistant", "content": "OK"}, None) + chunk({}, "stop") + "data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(out.encode())
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 18080), H).serve_forever()
PY

run_pi() { # [-e NAME=VALUE ...] -> out, req (pi's first request)
  out="$("$PODMAN" run --rm --runtime "${SBX_RUNTIME:-krun}" --network none --userns=keep-id:uid=1000,gid=1000 \
    -v "$T_REPO/code:/opt/sbx-src:ro,z" -v "$T_TMP:/opt/t:ro,z" \
    -e SBX_MODEL_BASE_URL=http://127.0.0.1:18080/v1 -e SBX_MODEL=m-test -e SBX_MODEL_API_KEY=test-key-123 \
    -e PI_TELEMETRY=0 -e PI_SKIP_VERSION_CHECK=1 "$@" \
    --entrypoint sh "$IMAGE" /opt/sbx-src/sbx-init.sh sh -c '
      python3 /opt/t/fake.py & sleep 1
      timeout 60 pi -p "hei" >/tmp/pi.out 2>&1; echo "rc=$?"
      echo "--- pi"; cat /tmp/pi.out; echo "--- req"; cat /tmp/req.log 2>/dev/null' 2>&1)"
  req="$(sed -n '/^--- req$/,$p' <<< "$out" | sed 1d | head -1)"
}
field() { python3 -c 'import json,sys; v=json.loads(sys.argv[1])
for k in sys.argv[2:]: v=v[int(k)] if k.isdigit() else v[k]
print(v)' "$req" "$@" 2>/dev/null; }

run_pi

assert_ne    "pi sent a request"           "" "$req"
assert_eq    "OpenAI chat completions"     /v1/chat/completions "$(field path)"
assert_eq    "the key as Bearer"           "Bearer test-key-123" "$(field auth)"
assert_eq    "SBX_MODEL as the default"    m-test "$(field body model)"
assert_match "pi got the answer"           '(^|'$'\n'')OK($|'$'\n'')' "$(sed -n '/^--- pi$/,/^--- req$/p' <<< "$out")"
assert_eq    "no effort: no reasoning_effort" "" "$(field body reasoning_effort)"
assert_eq    "no effort: role system"      system "$(field body messages 0 role)"
(( t_fail )) && echo "$out" >&2

f0=$t_fail
run_pi -e SBX_MODEL_REASONING_EFFORT=high
assert_eq    "effort: reasoning_effort sent" high "$(field body reasoning_effort)"
assert_eq    "effort: role still system"   system "$(field body messages 0 role)"
(( t_fail > f0 )) && echo "$out" >&2

t_summary
