#!/usr/bin/env bash
# tests/test-host-python.sh — Python på hosten importerer aldri fra workdir.
#
# sbx_main kjører fra brukerens cwd, som normalt er workdir. `python3 -c`
# og `python3 -` legger cwd først i sys.path, så en json.py som agenten har
# lagt i workdir (--work rw, eller en anvendt overlay-patch), ville kjørt på
# hosten ved neste oppstart. Testen planter stdlib-navn i workdir og kjører
# en økt som treffer alle tre host-kallene: sbx_uplink_dns (json,
# subprocess), sbx_private_addrs (ipaddress) og sbx_write_proxy_policy
# (ipaddress, re). Hermetisk: fake podman (tests/main-harness.sh).
# Kjør: bash tests/test-host-python.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/tests/main-harness.sh"

MARK="$T_TMP/planted.log"
# plant MODUL... — legg MODUL.py i workdir (bare disse); hver skriver navnet
# sitt til $MARK når den importeres.
plant() {
  rm -f "$MARK" "$HH"/proj/*.py
  local m
  for m in "$@"; do
    printf 'open(%s, "a").write("%s\\n")\n' "'$MARK'" "$m" > "$HH/proj/$m.py"
  done
}

# --- sbx_uplink_dns alene: uten modell kjører policyen uten ipaddress/re
# plantet, og DNS-oppslaget er det eneste som importerer json og subprocess.
plant json subprocess
run_main true
assert_eq    "uplink-dns: ingen modul fra workdir importert" "" "$(cat "$MARK" 2>/dev/null)"
assert_eq    "uplink-dns: økten går" 0 "$MAIN_RC"
assert_match "uplink-dns: DNS fra resolvectl-JSON" 'dns: 192\.0\.2\.53' "$MAIN_OUT"

# --- alle tre: ekstern modell på et navn med privat adresse, så også
# sbx_private_addrs kjører.
plant json subprocess ipaddress re
SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m FAKE_RESOLVE=10.1.2.3 \
  run_main true
assert_eq    "alle: ingen modul fra workdir importert" "" "$(cat "$MARK" 2>/dev/null)"
assert_eq    "alle: økten går" 0 "$MAIN_RC"
# Ikke tomt: kallene kjørte og ga riktig svar.
assert_match "alle: DNS fra resolvectl-JSON" 'dns: 192\.0\.2\.53' "$MAIN_OUT"
assert_match "alle: policy med modellhosten" "'llm\.example\.net'" "$(cat "$PLOG.config/acl.yaml" 2>/dev/null)"
assert_match "alle: privat modelladresse portbegrenset" "'10\.1\.2\.3:443'" "$(cat "$PLOG.config/proxy.yaml" 2>/dev/null)"

# --- statisk: et nytt python3-kall i lib/ uten -I fanges også her. Et kall
# er python3 i kommandoposisjon: først på linja, etter | ; & ( eller $(.
# unisolated_calls FIL... — kall uten -I, som fil:linje:tekst.
unisolated_calls() {
  grep -nE '(^[[:space:]]*|[|;&(][[:space:]]*)python3( |$)' "$@" \
    | grep -vE '^([^:]+:)?[0-9]+:[[:space:]]*#' \
    | grep -vE 'python3 -I( |$)' || true
}
assert_eq "statisk: alle python3-kall i lib/ har -I" "" "$(unisolated_calls "$T_REPO"/lib/*.sh)"
# Sjekken selv: uten -I finner den kallet.
printf 'x() {\n  python3 -c "import json"\n  echo hi | python3 - a <<EOF\n  # python3 -c ok\n  echo "error: python3 not found"\n}\n' > "$T_TMP/calls.sh"
assert_eq "statisk: sjekken finner kall uten -I" 2 "$(unisolated_calls "$T_TMP/calls.sh" | wc -l)"

t_summary
