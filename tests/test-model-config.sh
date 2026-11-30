#!/usr/bin/env bash
# tests/test-model-config.sh — the model endpoint (pi) from SBX_MODEL_*.
#
#  - sbx_trusted_model_port URL: the port becomes a trusted host port ONLY
#    when the host is host.containers.internal, also with a path in the URL
#  - sbx_model_url URL: a loopback http URL is pointed at
#    host.containers.internal (pasta's host address); anything else as is
#  - sbx_url_port URL: the explicit port, else the scheme's (443/80)
#  - sbx_private_addrs NAME: only the private addresses (RFC 1918, CGNAT,
#    ULA) the name resolves to — never loopback or link-local (the proxy
#    itself, the host, metadata)
#  - in sbx_main the values are never in podman's argv: only -e NAME; the
#    value is in podman's environment.
# Run: bash tests/test-model-config.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/lib/sandbox.sh"
set +e

# ------------------------------------------------------------- trust
p() { sbx_trusted_model_port "$1"; }
assert_eq "hci with port"           8000 "$(p http://host.containers.internal:8000)"
assert_eq "hci with port and path"  8000 "$(p http://host.containers.internal:8000/v1)"
assert_eq "hci with port and /"     8000 "$(p http://host.containers.internal:8000/)"
assert_eq "a remote host is not trusted" "" "$(p https://api.example.com:8443)"
assert_eq "hci without a port is not trusted" "" "$(p http://host.containers.internal)"
assert_eq "empty URL"               ""   "$(p '')"
assert_eq "bad port"                ""   "$(p http://host.containers.internal:99999)"

# ----------------------------------------------------------- loopback
u() { sbx_model_url "$1"; }
assert_eq "localhost is rewritten"  http://host.containers.internal:8000/v1 "$(u http://localhost:8000/v1)"
assert_eq "127.0.0.1 is rewritten"  http://host.containers.internal:8000/v1 "$(u http://127.0.0.1:8000/v1)"
assert_eq "a remote URL as is"      https://llm.example.net/v1 "$(u https://llm.example.net/v1)"
assert_eq "an empty URL as is"      "" "$(u '')"

# --------------------------------------------------------------- port
assert_eq "explicit port"           8443 "$(sbx_url_port https://llm.example.net:8443/v1)"
assert_eq "https without port: 443" 443  "$(sbx_url_port https://llm.example.net/v1)"
assert_eq "http without port: 80"   80   "$(sbx_url_port http://llm.example.net/v1)"
assert_eq "userinfo is not a port"  443  "$(sbx_url_port https://u:p@llm.example.net/v1)"

# --------------------------------------------------- private addresses
_sbx_resolve() { printf '%s\n' 10.1.2.3 192.0.2.1 127.0.0.1 169.254.169.254 169.254.1.2 \
                                172.16.0.1 100.64.0.1 192.168.1.1 fd00::5 ::1 fe80::1 2001:db8::1; }
assert_eq "only private addresses" "10.1.2.3 172.16.0.1 100.64.0.1 192.168.1.1 fd00::5" \
  "$(sbx_private_addrs llm.example.net | tr '\n' ' ' | sed 's/ $//')"
_sbx_resolve() { :; }
assert_eq "unknown name: nothing" "" "$(sbx_private_addrs nope.example.net)"

# ------------------------------------------------ values not in podman's argv
source "$T_REPO/tests/main-harness.sh"
SBX_MODEL_BASE_URL=http://localhost:8000/v1 SBX_MODEL=qwen SBX_MODEL_API_KEY=sk-test-value \
FAKE_PODMAN_ENV_KEYS="SBX_MODEL_API_KEY SBX_MODEL_BASE_URL SBX_MODEL" run_main true
sandbox_run SR
assert_eq    "sbx_main: exit 0"                    0 "$MAIN_RC"
assert_fails "the API key is not in argv"          any_arg '.*sk-test-value.*'
assert_opt   "-e SBX_MODEL_API_KEY without a value" SR -e SBX_MODEL_API_KEY
assert_eq    "the value is in podman's environment" sk-test-value "$(cat "$PLOG.env-SBX_MODEL_API_KEY" 2>/dev/null)"
assert_eq    "the base URL is rewritten for the container" http://host.containers.internal:8000/v1 "$(cat "$PLOG.env-SBX_MODEL_BASE_URL" 2>/dev/null)"
assert_eq    "the model is passed"                 qwen "$(cat "$PLOG.env-SBX_MODEL" 2>/dev/null)"
assert_match "trusted port from a URL with a path" "169\.254\.1\.2:8000" "$(cat "$PLOG.config/proxy.yaml" 2>/dev/null || echo "<no policy>")"

SBX_MODEL_BASE_URL=https://llm.example.net/v1 run_main true
sandbox_run SR
assert_no_opt "no key: no -e SBX_MODEL_API_KEY"    SR -e 'SBX_MODEL_API_KEY.*'

t_summary
