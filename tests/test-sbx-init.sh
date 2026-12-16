#!/usr/bin/env bash
# tests/test-sbx-init.sh — the init step in the image (code/sbx-init.sh), run
# on the host with a temporary HOME (no container).
#
# The image is the source of truth for baked pi extensions. A session's HOME
# can be reused (--resume) and is agent-controlled between runs, so every
# run must:
#  - replace a baked package completely (changed files restored, extra files
#    removed, also when the package has been replaced by a symlink)
#  - force the baked packages' specifiers in the store's package.json and
#    the lockfile back to the baked ones (else pi's `npm install` may fetch
#    something else)
#  - keep the agent's own packages
# Run: bash tests/test-sbx-init.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

B="$T_TMP/baked"; H="$T_TMP/home"; ST="$H/.pi/agent/npm"
mkdir -p "$B/node_modules/pi-subagents" "$B/node_modules/@scope/pkg" \
         "$ST/node_modules/pi-subagents" "$ST/node_modules/agent-own" "$T_TMP/elsewhere"
echo '{"dependencies":{"pi-subagents":"^1.0.0","@scope/pkg":"^2.0.0"}}' > "$B/package.json"
echo '{"lockfileVersion":3,"from":"baked"}' > "$B/package-lock.json"
echo baked        > "$B/node_modules/pi-subagents/index.js"
echo baked-scoped > "$B/node_modules/@scope/pkg/index.js"

# The agent's state from a previous run:
echo modified > "$ST/node_modules/pi-subagents/index.js"
echo extra    > "$ST/node_modules/pi-subagents/extra.js"
echo own      > "$ST/node_modules/agent-own/index.js"
mkdir -p "$ST/node_modules/@scope"
ln -s "$T_TMP/elsewhere" "$ST/node_modules/@scope/pkg"
echo '{"name":"pi-extensions","dependencies":{"pi-subagents":"file:../somewhere","agent-own":"^3.0.0"}}' > "$ST/package.json"
echo '{"lockfileVersion":3,"from":"agent"}' > "$ST/package-lock.json"

init() { HOME="$H" SBX_PI_BAKED_STORE="$B" sh "$T_REPO/code/sbx-init.sh" true; }
assert_ok "init runs" init

assert_eq "changed file restored"          baked "$(cat "$ST/node_modules/pi-subagents/index.js")"
if [[ -e "$ST/node_modules/pi-subagents/extra.js" ]]; then bad "extra file removed" "exists"; else ok "extra file removed"; fi
if [[ -L "$ST/node_modules/@scope/pkg" ]]; then bad "symlink replaced by a real directory" "still a symlink"; else ok "symlink replaced by a real directory"; fi
assert_eq "scoped package restored"        baked-scoped "$(cat "$ST/node_modules/@scope/pkg/index.js" 2>/dev/null)"
assert_eq "the agent's own package kept"   own "$(cat "$ST/node_modules/agent-own/index.js")"
spec() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["dependencies"].get(sys.argv[2],""))' "$ST/package.json" "$1"; }
assert_eq "baked specifier forced"         '^1.0.0' "$(spec pi-subagents)"
assert_eq "baked scoped specifier"         '^2.0.0' "$(spec @scope/pkg)"
assert_eq "the agent's specifier kept"     '^3.0.0' "$(spec agent-own)"
assert_match "the lockfile is the baked one" '"from": ?"baked"' "$(cat "$ST/package-lock.json")"
assert_match "package list in pi settings"  'npm:pi-subagents' "$(cat "$H/.pi/agent/settings.json")"

# The pi model from SBX_MODEL_*: an OpenAI-compatible endpoint (vLLM etc.)
# as the default model. The key is referenced by env interpolation — never
# as text on disk; without a key pi gets a dummy (it requires one).
MJ="$H/.pi/agent/models.json"; SJ="$H/.pi/agent/settings.json"
jq_() { python3 -c 'import json,sys
v=json.load(open(sys.argv[1]))
for k in sys.argv[2:]: v=v[int(k)] if k.isdigit() else v[k]
print(v)' "$@" 2>/dev/null; }
model_init() { env HOME="$H" SBX_PI_BAKED_STORE="$B" "$@" sh "$T_REPO/code/sbx-init.sh" true 2>"$T_TMP/init.err"; }
echo '{"providers":{"egen":{"baseUrl":"http://x"}}}' > "$MJ"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m1 SBX_MODEL_API_KEY=sk-secret-x \
           SBX_MODEL_CONTEXT_WINDOW=65536 SBX_MODEL_MAX_TOKENS=8192
P=(providers harrbjorn)
assert_eq       "pi: OpenAI-compatible API"    openai-completions        "$(jq_ "$MJ" "${P[@]}" api)"
assert_eq       "pi: base URL"                 https://llm.example.net/v1 "$(jq_ "$MJ" "${P[@]}" baseUrl)"
assert_eq       "pi: key via env"              '${SBX_MODEL_API_KEY}'    "$(jq_ "$MJ" "${P[@]}" apiKey)"
assert_no_match "pi: the key is not on disk"   'sk-secret-x'             "$(cat "$MJ" "$SJ")"
assert_eq       "pi: model"                    m1                        "$(jq_ "$MJ" "${P[@]}" models 0 id)"
assert_eq       "pi: context window"           65536                     "$(jq_ "$MJ" "${P[@]}" models 0 contextWindow)"
assert_eq       "pi: max output"               8192                      "$(jq_ "$MJ" "${P[@]}" models 0 maxTokens)"
assert_eq       "pi: other providers kept"     http://x                  "$(jq_ "$MJ" providers egen baseUrl)"
assert_eq       "pi: default provider"         harrbjorn                 "$(jq_ "$SJ" defaultProvider)"
assert_eq       "pi: default model"            m1                        "$(jq_ "$SJ" defaultModel)"
model_init SBX_MODEL_BASE_URL=http://host.containers.internal:8000/v1 SBX_MODEL=m2
assert_eq       "pi: without a key: dummy"     none                      "$(jq_ "$MJ" "${P[@]}" apiKey)"
assert_eq       "pi: without limits: none"     ""                        "$(jq_ "$MJ" "${P[@]}" models 0 contextWindow)"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1
assert_match    "pi: without a model: warning" 'SBX_MODEL'               "$(cat "$T_TMP/init.err")"
rm -f "$MJ" "$SJ"
model_init ANTHROPIC_BASE_URL=https://llm.example.net ANTHROPIC_MODEL=m3 ANTHROPIC_API_KEY=k
assert_eq       "pi: ANTHROPIC_* is not used"  ""                        "$(jq_ "$MJ" "${P[@]}" baseUrl)"

# SBX_MODEL_REASONING_EFFORT: a reasoning model that starts at that level,
# which pi sends as reasoning_effort (xhigh and max only when the model maps
# them). The system prompt keeps the system role: for a reasoning model pi
# would otherwise send it as developer.
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m4 SBX_MODEL_REASONING_EFFORT=high
assert_eq       "effort: a reasoning model"     True    "$(jq_ "$MJ" "${P[@]}" models 0 reasoning)"
assert_eq       "effort: the system role kept"  False   "$(jq_ "$MJ" "${P[@]}" models 0 compat supportsDeveloperRole)"
assert_eq       "effort: the model's start level" high  "$(jq_ "$SJ" modelThinkingLevels harrbjorn/m4)"
echo '{"modelThinkingLevels":"garbage"}' > "$SJ"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m4 SBX_MODEL_REASONING_EFFORT=low
assert_eq       "effort: broken levels replaced" low    "$(jq_ "$SJ" modelThinkingLevels harrbjorn/m4)"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m4 SBX_MODEL_REASONING_EFFORT=max
assert_eq       "effort: max is mapped"         max     "$(jq_ "$MJ" "${P[@]}" models 0 thinkingLevelMap max)"
assert_eq       "effort: max as the start level" max    "$(jq_ "$SJ" modelThinkingLevels harrbjorn/m4)"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m4 SBX_MODEL_REASONING_EFFORT=extreme
assert_match    "effort: unknown: warning"      'SBX_MODEL_REASONING_EFFORT' "$(cat "$T_TMP/init.err")"
assert_eq       "effort: unknown: not reasoning" ""     "$(jq_ "$MJ" "${P[@]}" models 0 reasoning)"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m4
assert_eq       "effort: unset: not reasoning"  ""      "$(jq_ "$MJ" "${P[@]}" models 0 reasoning)"

# SBX_MODEL_COMPACTION_RESERVE: pi's compaction.reserveTokens, which caps the
# compaction summary (0.8x, the turn prefix 0.5x). A reasoning model's
# thinking counts against that cap.
rm -f "$SJ"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m5 SBX_MODEL_COMPACTION_RESERVE=40000
assert_eq       "reserve: written"              40000   "$(jq_ "$SJ" compaction reserveTokens)"
echo '{"compaction":{"enabled":false,"reserveTokens":1}}' > "$SJ"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m5 SBX_MODEL_COMPACTION_RESERVE=30000
assert_eq       "reserve: replaced"             30000   "$(jq_ "$SJ" compaction reserveTokens)"
assert_eq       "reserve: other keys kept"      False   "$(jq_ "$SJ" compaction enabled)"
echo '{"compaction":"garbage"}' > "$SJ"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m5 SBX_MODEL_COMPACTION_RESERVE=30000
assert_eq       "reserve: broken section replaced" 30000 "$(jq_ "$SJ" compaction reserveTokens)"
rm -f "$SJ"
model_init SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m5 SBX_MODEL_COMPACTION_RESERVE=lots
assert_eq       "reserve: not a number: unset"  ""      "$(jq_ "$SJ" compaction reserveTokens)"

# Empty HOME: the first run seeds everything.
rm -rf "$H"; mkdir -p "$H"
assert_ok "init on an empty HOME" init
assert_eq "seeded on an empty HOME"        baked "$(cat "$ST/node_modules/pi-subagents/index.js" 2>/dev/null)"

# pi's system prompt: a SYSTEM.md in the image's pi directory (e.g. from
# SBX_CODE_EXTEND_IMAGE / SBX_SECURITY_EXTEND_IMAGE) replaces pi's own. pi
# reads it only from $HOME/.pi/agent, which the agent controls between runs: every
# run installs the image's copy, replacing what is there (a planted symlink
# is replaced, not followed). Without one in the image, HOME's is kept.
PD="$T_TMP/pi-dir"; PS="$H/.pi/agent/SYSTEM.md"; mkdir -p "$PD"
baked_init() { HOME="$H" SBX_PI_BAKED_STORE="$B" SBX_PI_BAKED_DIR="$PD" sh "$T_REPO/code/sbx-init.sh" true; }
rm -rf "$PS"; baked_init
if [[ -e "$PS" ]]; then bad "prompt: none in the image, none installed" "exists"; else ok "prompt: none in the image, none installed"; fi
echo own > "$PS"; baked_init
assert_eq "prompt: none in the image, HOME's kept"     own "$(cat "$PS")"
echo image-prompt > "$PD/SYSTEM.md"
baked_init
assert_eq "prompt: the image's replaces HOME's"        image-prompt "$(cat "$PS")"
echo edited > "$PS"; baked_init
assert_eq "prompt: an edited copy is restored"         image-prompt "$(cat "$PS")"
rm -f "$PS"; ln -s "$T_TMP/elsewhere/planted.md" "$PS"; baked_init
if [[ -L "$PS" ]]; then bad "prompt: a planted symlink is replaced" "still a symlink"; else ok "prompt: a planted symlink is replaced"; fi
if [[ -e "$T_TMP/elsewhere/planted.md" ]]; then bad "prompt: the symlink is not followed" "target written"; else ok "prompt: the symlink is not followed"; fi
assert_eq "prompt: installed in its place"             image-prompt "$(cat "$PS" 2>/dev/null)"
rm -f "$PS"; mkdir -p "$PS/sub"; baked_init
assert_eq "prompt: a directory in its place is replaced" image-prompt "$(cat "$PS" 2>/dev/null)"
rm -rf "$H/.pi"; baked_init
assert_eq "prompt: installed on an empty HOME"         image-prompt "$(cat "$PS" 2>/dev/null)"

# pi extensions in the image: an extensions directory in the image's pi
# directory is listed in pi's settings at every run, so pi loads the code
# where it is, in the read-only image. The agent's own entries are kept.
SJ="$H/.pi/agent/settings.json"; PE="$PD/extensions"
ext_list() { python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("extensions",[])))' "$SJ" 2>/dev/null; }
rm -rf "$H/.pi"; baked_init
assert_eq "extensions: none in the image, none listed" "" "$(ext_list)"
mkdir -p "$PE"
echo '{"extensions":["/own/ext"],"theme":"dark"}' > "$SJ"; baked_init
assert_eq "extensions: the image's listed, the agent's kept" "/own/ext $PE" "$(ext_list)"
assert_match "extensions: other settings kept"        '"theme": ?"dark"' "$(cat "$SJ")"
baked_init
assert_eq "extensions: listed once"                   "/own/ext $PE" "$(ext_list)"
echo '{"extensions":"garbage"}' > "$SJ"; baked_init
assert_eq "extensions: a broken list is replaced"     "$PE" "$(ext_list)"
rm -rf "$H/.pi"; baked_init
assert_eq "extensions: listed on an empty HOME"       "$PE" "$(ext_list)"

# pi skills in the image: a skills directory in the image's pi directory is
# listed in pi's settings ("skills") at every run, like the extensions, so pi
# advertises them and reads them from the read-only image.
PK="$PD/skills"
skill_list() { python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("skills",[])))' "$SJ" 2>/dev/null; }
rm -rf "$H/.pi" "$PK"; baked_init
assert_eq "skills: none in the image, none listed"    "" "$(skill_list)"
mkdir -p "$PK/recon"; echo skill > "$PK/recon/SKILL.md"
echo '{"skills":["/own/skills"],"theme":"dark"}' > "$SJ"; baked_init
assert_eq "skills: the image's listed, the agent's kept" "/own/skills $PK" "$(skill_list)"
assert_match "skills: other settings kept"            '"theme": ?"dark"' "$(cat "$SJ")"
baked_init
assert_eq "skills: listed once"                       "/own/skills $PK" "$(skill_list)"
echo '{"skills":"garbage"}' > "$SJ"; baked_init
assert_eq "skills: a broken list is replaced"         "$PK" "$(skill_list)"
rm -rf "$H/.pi"; baked_init
assert_eq "skills: listed on an empty HOME"           "$PK" "$(skill_list)"

# pi-subagents custom agents in the image: pi-subagents discovers user agents
# only in $HOME/.pi/agent/agents/ (recursively), which the agent controls
# between runs. Every run installs the image's agents afresh in a
# subdirectory of their own (a planted symlink is replaced, not followed),
# and leaves the agent's own agents next to it alone. Without agents in the
# image, a copy from an earlier run is removed.
PA="$PD/agents"; HA="$H/.pi/agent/agents"; HI="$HA/image"
rm -rf "$H/.pi" "$PA"; baked_init
if [[ -e "$HI" ]]; then bad "agents: none in the image, none installed" "exists"; else ok "agents: none in the image, none installed"; fi
mkdir -p "$PA/sub"; echo hunter > "$PA/hunter.md"; echo nested > "$PA/sub/nested.md"
mkdir -p "$HA"; echo own > "$HA/own.md"; baked_init
assert_eq "agents: the image's installed"             hunter "$(cat "$HI/hunter.md" 2>/dev/null)"
assert_eq "agents: subdirectories installed"          nested "$(cat "$HI/sub/nested.md" 2>/dev/null)"
assert_eq "agents: the agent's own kept"              own "$(cat "$HA/own.md" 2>/dev/null)"
echo edited > "$HI/hunter.md"; echo extra > "$HI/extra.md"; baked_init
assert_eq "agents: an edited copy is restored"        hunter "$(cat "$HI/hunter.md" 2>/dev/null)"
if [[ -e "$HI/extra.md" ]]; then bad "agents: an added file is removed" "exists"; else ok "agents: an added file is removed"; fi
rm -rf "$HI"; ln -s "$T_TMP/elsewhere" "$HI"; baked_init
if [[ -L "$HI" ]]; then bad "agents: a planted symlink is replaced" "still a symlink"; else ok "agents: a planted symlink is replaced"; fi
if [[ -e "$T_TMP/elsewhere/hunter.md" ]]; then bad "agents: the symlink is not followed" "target written"; else ok "agents: the symlink is not followed"; fi
assert_eq "agents: installed in its place"            hunter "$(cat "$HI/hunter.md" 2>/dev/null)"
rm -rf "$PA"; baked_init
if [[ -e "$HI" ]]; then bad "agents: removed when the image has none" "exists"; else ok "agents: removed when the image has none"; fi
assert_eq "agents: the agent's own kept without image agents" own "$(cat "$HA/own.md" 2>/dev/null)"

# pi-subagents config in the image: pi-subagents reads it only from
# $HOME/.pi/agent/extensions/subagent/config.json, which the agent controls
# between runs. A subagent-config.json in the image's pi directory is merged
# into it at every run: the image's keys win, the agent's other keys are
# kept, a planted symlink is replaced, not followed. Without one in the
# image, HOME's is kept.
PC="$PD/subagent-config.json"; HCD="$H/.pi/agent/extensions/subagent"; HC="$HCD/config.json"
sa_key() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],""))' "$HC" "$1" 2>/dev/null; }
rm -rf "$H/.pi" "$PC"; baked_init
if [[ -e "$HC" ]]; then bad "subagent config: none in the image, none installed" "exists"; else ok "subagent config: none in the image, none installed"; fi
mkdir -p "$HCD"; echo '{"timeoutMs":60000}' > "$HC"; baked_init
assert_eq "subagent config: none in the image, HOME's kept" 60000 "$(sa_key timeoutMs)"
echo '{"timeoutMs":7200000}' > "$PC"
echo '{"timeoutMs":60000,"forceTopLevelAsync":true}' > "$HC"; baked_init
assert_eq "subagent config: the image's key wins"     7200000 "$(sa_key timeoutMs)"
assert_eq "subagent config: the agent's other keys kept" True "$(sa_key forceTopLevelAsync)"
echo garbage > "$HC"; baked_init
assert_eq "subagent config: a broken file is replaced" 7200000 "$(sa_key timeoutMs)"
rm -f "$HC"; echo '{"x":1}' > "$T_TMP/elsewhere/planted.json"; ln -s "$T_TMP/elsewhere/planted.json" "$HC"; baked_init
if [[ -L "$HC" ]]; then bad "subagent config: a planted symlink is replaced" "still a symlink"; else ok "subagent config: a planted symlink is replaced"; fi
assert_eq "subagent config: the symlink is not followed" '{"x":1}' "$(cat "$T_TMP/elsewhere/planted.json")"
assert_eq "subagent config: the symlink's target not read" "" "$(sa_key x)"
rm -rf "$HCD"; ln -s "$T_TMP/elsewhere" "$HCD"; baked_init
if [[ -L "$HCD" ]]; then bad "subagent config: a planted directory symlink is replaced" "still a symlink"; else ok "subagent config: a planted directory symlink is replaced"; fi
if [[ -e "$T_TMP/elsewhere/config.json" ]]; then bad "subagent config: the directory symlink is not followed" "target written"; else ok "subagent config: the directory symlink is not followed"; fi
rm -rf "$H/.pi"; baked_init
assert_eq "subagent config: installed on an empty HOME" 7200000 "$(sa_key timeoutMs)"
echo '[1]' > "$PC"; rm -rf "$H/.pi"
assert_match "subagent config: a non-object in the image warns" 'not a JSON object' "$(baked_init 2>&1)"
if [[ -e "$HC" ]]; then bad "subagent config: a non-object in the image is not installed" "exists"; else ok "subagent config: a non-object in the image is not installed"; fi
rm -f "$PC"

# Extra CA from the host (SBX_EXTRA_CA_PEM, from --ca-cert/SBX_CA_CERTS): one
# combined bundle (system store + CA) in $HOME, and the tools' CA variables
# point at it. Without a CA nothing is touched.
echo SYSTEM-STORE > "$T_TMP/system.pem"
pem="$(openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null \
       -out /dev/stdout -days 2 -subj /CN=extra 2>/dev/null)"
CA_VARS="SSL_CERT_FILE REQUESTS_CA_BUNDLE NODE_EXTRA_CA_CERTS CURL_CA_BUNDLE GIT_SSL_CAINFO"
show_ca_env() { # -> VAR=value per line, as seen by the command init execs
  env -u SSL_CERT_FILE -u REQUESTS_CA_BUNDLE -u NODE_EXTRA_CA_CERTS -u CURL_CA_BUNDLE -u GIT_SSL_CAINFO \
    HOME="$H" SBX_PI_BAKED_STORE="$B" SBX_SYSTEM_CA_BUNDLE="$T_TMP/system.pem" "$@" \
    sh "$T_REPO/code/sbx-init.sh" sh -c 'for v in '"$CA_VARS"'; do eval "echo $v=\${$v:-}"; done'
}
out="$(show_ca_env SBX_EXTRA_CA_PEM="$pem" 2>"$T_TMP/init.err")"
for v in $CA_VARS; do
  assert_match "CA: $v points at the bundle" "(^|"$'\n'")$v=$H/\.sbx-ca-bundle\.pem($|"$'\n'")" "$out"
done
assert_eq    "CA: the bundle starts with the system store" SYSTEM-STORE "$(head -1 "$H/.sbx-ca-bundle.pem" 2>/dev/null)"
assert_match "CA: the bundle has the CA"    'BEGIN CERTIFICATE' "$(cat "$H/.sbx-ca-bundle.pem" 2>/dev/null)"
assert_match "CA: message on stderr"        '>> extra CA installed' "$(cat "$T_TMP/init.err")"
rm -f "$H/.sbx-ca-bundle.pem"
out="$(show_ca_env 2>/dev/null)"
assert_match "CA: without a CA no SSL_CERT_FILE" '(^|'$'\n'')SSL_CERT_FILE=($|'$'\n'')' "$out"
if [[ -e "$H/.sbx-ca-bundle.pem" ]]; then bad "CA: without a CA no bundle" "exists"; else ok "CA: without a CA no bundle"; fi

# Chromium (Playwright) ignores those variables: on Linux it trusts the NSS
# store in $HOME/.pki/nssdb. The same CAs go in there, one entry each under
# harrbjorn's own nicknames, replaced on every run (none left when the run
# has none); the agent's own entries are kept. A fake certutil (state in
# <db>/cert9.db, one "nickname<TAB>trust<TAB>subject" line per entry)
# stands in for libnss3-tools, which the host need not have.
FB="$T_TMP/fakebin"; mkdir -p "$FB"
cat > "$FB/certutil" <<'SH'
#!/usr/bin/env bash
op="" d="" n="" t="" i=""
while (($#)); do
  case "$1" in
    -N|-L|-A|-D) op="$1" ;;
    -d) d="${2#sql:}"; shift ;;
    -n) n="$2"; shift ;;
    -t) t="$2"; shift ;;
    -i) i="$2"; shift ;;
  esac
  shift
done
db="$d/cert9.db"
case "$op" in
  -N) [[ -d "$d" && ! -e "$db" ]] || exit 1; : > "$db" ;;
  -L) [[ -f "$db" ]] || exit 255
      printf '\n%-60s %s\n%-60s %s\n\n' "Certificate Nickname" "Trust Attributes" "" "SSL,S/MIME,JAR/XPI"
      while IFS=$'\t' read -r nn tt _; do printf '%-60s %s\n' "$nn" "$tt"; done < "$db" ;;
  -A) [[ -f "$db" && -f "$i" ]] || exit 255
      printf '%s\t%s\t%s\n' "$n" "$t" "$(openssl x509 -noout -subject -in "$i")" >> "$db" ;;
  -D) [[ -f "$db" ]] && grep -q "^$n"$'\t' "$db" || exit 255
      awk -F'\t' -v n="$n" '!done && $1 == n { done = 1; next } 1' "$db" > "$db.new" && mv "$db.new" "$db" ;;
  *) exit 2 ;;
esac
SH
chmod 755 "$FB/certutil"
NSS="$H/.pki/nssdb/cert9.db"
ca_pem() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null \
             -out /dev/stdout -days 2 -subj "/CN=$1" 2>/dev/null; }
nss_init() { env PATH="$FB:$PATH" HOME="$H" SBX_PI_BAKED_STORE="$B" SBX_SYSTEM_CA_BUNDLE="$T_TMP/system.pem" "$@" \
               sh "$T_REPO/code/sbx-init.sh" true 2>/dev/null; }
nss_entries() { cut -f1-3 --output-delimiter=' ' "$NSS" 2>/dev/null | sed 's/subject= *//' | sort | tr '\n' ';'; }
rm -rf "$H/.pki"
nss_init
if [[ -e "$NSS" ]]; then bad "NSS: without a CA no store is created" "exists"; else ok "NSS: without a CA no store is created"; fi
nss_init SBX_EXTRA_CA_PEM="$(ca_pem one; ca_pem two)"
assert_eq "NSS: the store is created, one trusted CA entry per certificate" \
  'harrbjorn-ca-1 C,, CN=one;harrbjorn-ca-2 C,, CN=two;' "$(nss_entries)"
printf 'own-ca\tC,,\tCN=own\n' >> "$NSS"
nss_init SBX_EXTRA_CA_PEM="$(ca_pem three)"
assert_eq "NSS: the previous run's CAs replaced, the agent's own kept" \
  'harrbjorn-ca-1 C,, CN=three;own-ca C,, CN=own;' "$(nss_entries)"
nss_init
assert_eq "NSS: a run without a CA leaves none of harrbjorn's" 'own-ca C,, CN=own;' "$(nss_entries)"

# pi's terminal UI starts in regular mode (the terminal's own selection and
# scrollback): pi's fullscreen mode captures the mouse and copies through
# wl-copy (no display in the sandbox) or OSC 52 (only where the terminal
# allows it). A mode the user chose (pi's /settings) is kept.
SJ="$H/.pi/agent/settings.json"
rm -f "$SJ"; init
assert_eq "pi: regular TUI by default"     regular    "$(jq_ "$SJ" tuiMode)"
echo '{"tuiMode":"fullscreen"}' > "$SJ"; init
assert_eq "pi: the user's TUI mode kept"   fullscreen "$(jq_ "$SJ" tuiMode)"

t_summary
