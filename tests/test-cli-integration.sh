#!/usr/bin/env bash
# tests/test-cli-integration.sh — the CLI's behaviour, as a user runs it.
#
# Runs ./harrbjorn code|security from a copy of the repo (no .env, its own
# .sandbox/) in a workdir under a temp dir, and looks only at what a user
# sees: exit status, stdout/stderr, the workdir, .sandbox/ and the proxy's
# audit log. It never sources lib/, so refactors of lib/ leave it as is.
# The target is tests/origin.py on the host, reached with --net host:PORT
# and curl in the sandbox. Allowed public names are checked in the audit
# log (the proxy's decision), not by fetching them.
#
# Requires: podman, KVM (SBX_RUNTIME, default krun), python3 and the images
# harrbjorn/code, harrbjorn/pentest and harrbjorn/sbx-proxy (build them
# with `harrbjorn security --rebuild true`).
# Run: bash tests/test-cli-integration.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

die() { echo "ABORT $1" >&2; exit 1; }
command -v podman >/dev/null || die "podman not found"
command -v python3 >/dev/null || die "python3 not found"
for i in code pentest sbx-proxy; do
  podman image inspect "harrbjorn/$i:latest" >/dev/null 2>&1 \
    || die "image harrbjorn/$i:latest missing (build: harrbjorn security --rebuild true)"
done

# The caller's SBX_* settings would change what is tested; only the runtime
# passes through.
for v in $(compgen -v SBX_); do [[ "$v" == SBX_RUNTIME ]] || unset "$v"; done

# ---- repo copy, workdir, origin ---------------------------------------------
R="$T_TMP/repo" WD="$T_TMP/wd"
mkdir -p "$R" "$WD"
( cd "$T_REPO" && git ls-files -z --cached --others --exclude-standard \
    | while IFS= read -r -d '' f; do [[ -e "$f" ]] && printf '%s\0' "$f"; done \
    | xargs -0 cp --parents -t "$R" ) || die "could not copy the repo"

ORIGIN_PID=""
# The overlay leaves whiteouts owned by a subuid: remove through podman unshare.
trap '[[ -n "$ORIGIN_PID" ]] && kill "$ORIGIN_PID" 2>/dev/null; podman unshare rm -rf "$T_TMP"' EXIT
python3 -I "$T_REPO/tests/origin.py" > "$T_TMP/origin.out" 2>&1 &
ORIGIN_PID=$!
for _ in $(seq 1 50); do grep -q '^origin-port=' "$T_TMP/origin.out" && break; sleep 0.2; done
PORT="$(sed -n 's/^origin-port=//p' "$T_TMP/origin.out")"
[[ -n "$PORT" ]] || die "origin did not start ($(cat "$T_TMP/origin.out"))"
HOST_URL="http://host.containers.internal:$PORT/"

# hb ARGS... — run the copy's ./harrbjorn in $WD. Stdout in OUT, stderr in
# ERR, exit status in RC, the session id (">> session: ID") in SID.
hb() {
  OUT="$(cd "$WD" && "$R/harrbjorn" "$@" </dev/null 2>"$T_TMP/err")"; RC=$?
  ERR="$(<"$T_TMP/err")"
  SID="$(sed -n 's/^>> session: \([^ ]*\) .*/\1/p' <<< "$OUT")"
}
# val NAME — the value of a NAME=VALUE line the sandbox printed.
val() { sed -n "s/^$1=//p" <<< "$OUT" | tail -1; }
# In the sandbox: print NAME=<HTTP status> for each NAME=URL argument.
PROBE='for a; do echo "${a%%=*}=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "${a#*=}")"; done'
# decision HOST — allow/deny: the proxy's decision on HOST (with or without
# a port) in the session's audit log; nothing if HOST was never requested.
decision() {
  python3 -I -c '
import json, sys
log, host = sys.argv[1:3]
for line in open(log):
    try:
        d = json.loads(line)
    except ValueError:
        continue
    rh = d.get("requested_host", "")
    if d.get("msg") == "CANONICAL-PROXY-DECISION" and (rh == host or rh.startswith(host + ":")):
        print("allow" if d.get("allow") else "deny")
        break
' "$R/.sandbox/logs/$SID.jsonl" "$1" 2>/dev/null
}
# tree DIR — content hash of every file below DIR.
tree() { (cd "$1" && find . -type f -exec sha256sum {} + | sort); }

# ---- network: only the model by default --------------------------------------
hb code --work none sh -c "$PROBE" _ host="$HOST_URL" pub=http://example.com/
assert_eq    "net default: exit 0"                       0 "$RC"
assert_eq    "net default: host port refused"            407 "$(val host)"
assert_eq    "net default: public name refused"          407 "$(val pub)"
assert_eq    "net default: refusal in the audit log"     deny "$(decision example.com)"
assert_eq    "net default: host refusal in the audit log" deny "$(decision host.containers.internal)"

# ---- network: host, @set, @path, host:PORT ------------------------------------
printf 'example.net\n' > "$R/net/sbxtest"
printf '# scope\nexample.org\n' > "$T_TMP/scope"
hb code --work none --net example.com,@sbxtest --net "@$T_TMP/scope" --net "host:$PORT" \
  sh -c "$PROBE" _ host="$HOST_URL" com=http://example.com/ net=http://example.net/ \
  org=http://example.org/ other=http://denied.invalid/
assert_eq    "net: exit 0"                               0 "$RC"
assert_eq    "net host:PORT: the host service answers"   200 "$(val host)"
assert_eq    "net host: allowed"                         allow "$(decision example.com)"
assert_eq    "net @name: allowed"                        allow "$(decision example.net)"
assert_eq    "net @path: allowed"                        allow "$(decision example.org)"
assert_eq    "net: anything else refused"                407 "$(val other)"
assert_eq    "net: refusal in the audit log"             deny "$(decision denied.invalid)"

printf 'x.example\n' > "$WD/scope"
hb code --work none --net @./scope true
assert_ne    "net @path inside the workdir: refused"     0 "$RC"
assert_match "net @path inside the workdir: says why"    'inside the workdir' "$ERR"
rm -f "$WD/scope"

# ---- network: @all ------------------------------------------------------------
hb code --work none --net @all sh -c "$PROBE" _ host="$HOST_URL" pub=http://example.com/
assert_eq    "net @all: exit 0"                          0 "$RC"
assert_eq    "net @all: the host without host:PORT"      200 "$(val host)"
assert_eq    "net @all: public name allowed"             allow "$(decision example.com)"
assert_match "net @all: warns"                           'warn: open egress' "$ERR"

# ---- limits: open files -----------------------------------------------------------
# The agent's process gets the nofile limit (65536, capped at the host's
# hard limit) — inside the krun guest too, not the kernel default 1024/4096.
want="$(ulimit -Hn)"; [[ "$want" == unlimited ]] || (( want > 65536 )) && want=65536
hb code --work none sh -c 'echo "nofile=$(ulimit -Sn):$(ulimit -Hn)"'
assert_eq    "nofile: exit 0"                            0 "$RC"
assert_eq    "nofile: the agent's limit"                 "$want:$want" "$(val nofile)"

# A guest that walks more than 65536 files (du over a source tree): krun's
# virtio-fs server holds one host fd for every inode the guest has looked
# up, so the VMM needs the host's hard limit, not the guest's 65536.
# Otherwise every open in the guest fails with EMFILE from then on, even
# loading libc for a new process.
if [[ "${SBX_RUNTIME:-krun}" == krun ]] && (( $(ulimit -Hn) >= 150000 )); then
  MANY="$T_TMP/many-files"; mkdir -p "$MANY"
  ( cd "$MANY" && seq -f 'f%.0f' 1 70000 | xargs touch )
  hb code --work none --ro "$MANY" sh -c 'du -s /ro/many-files >/dev/null 2>&1
/bin/true 2>/dev/null && echo spawn=ok || echo spawn=fail
echo "count=$(ls /ro/many-files 2>/dev/null | wc -l)"'
  assert_eq  "many files: exit 0"                        0 "$RC"
  assert_eq  "many files: processes start after du"      ok "$(val spawn)"
  assert_eq  "many files: all of them listed"            70000 "$(val count)"
else
  echo "SKIP  many files: needs krun and a host hard nofile limit >= 150000"
fi

# ---- workdir: overlay (default) --------------------------------------------------
mkdir -p "$WD/.git"; echo ref > "$WD/.git/HEAD"; echo old > "$WD/f.txt"
before="$(tree "$WD")"
hb code sh -c 'echo new > f.txt; echo hi > added.txt; echo planted > .git/HEAD'
assert_eq    "overlay: exit 0"                           0 "$RC"
assert_eq    "overlay: workdir untouched, .git too"      "$before" "$(tree "$WD")"
PATCH="$R/.sandbox/overlay/$SID.patch"
if [[ -f "$PATCH" ]]; then ok "overlay: patch kept"; else bad "overlay: patch kept" "no $PATCH"; fi
assert_match "overlay: patch has the change"             $'\n''\+new' "$(cat "$PATCH" 2>/dev/null)"
assert_match "overlay: patch has the new file"           'added\.txt' "$(cat "$PATCH" 2>/dev/null)"
assert_no_match "overlay: patch leaves .git out"         '\.git/HEAD' "$(cat "$PATCH" 2>/dev/null)"
assert_match "overlay: says how to apply"                "apply: +git -C .* apply .*$SID\.patch" "$ERR"
assert_ok    "overlay: the patch applies"                git -C "$WD" apply --check "$PATCH"
# A nested repository without a commit does not stop the patch (git add
# would fail on it); it is left out.
hb code sh -c 'mkdir -p n/.git/objects n/.git/refs; echo "ref: refs/heads/main" > n/.git/HEAD; echo in-n > n/x; echo newer > f.txt'
assert_eq    "overlay: nested repo without a commit: exit 0" 0 "$RC"
PATCH="$R/.sandbox/overlay/$SID.patch"
assert_match "overlay: nested repo: the rest in the patch" $'\n''\+newer' "$(cat "$PATCH" 2>/dev/null)"
assert_no_match "overlay: nested repo: left out"         '(^|/)n/' "$(git -C / apply --numstat "$PATCH" 2>/dev/null | cut -f3)"

# ---- workdir: ro and none ---------------------------------------------------------
WRITE='touch /work/x 2>/dev/null && echo work=rw || echo work=ro; echo "files=$(ls -A /work | wc -l)"; echo result > /out/r.txt'
hb code --work ro sh -c "$WRITE"
assert_eq    "work ro: exit 0"                           0 "$RC"
assert_eq    "work ro: /work not writable"               ro "$(val work)"
assert_ne    "work ro: /work has the workdir"            0 "$(val files)"
assert_eq    "work ro: /out kept"                        result "$(cat "$R/.sandbox/out/$SID/r.txt" 2>/dev/null)"
assert_match "work ro: /out shown"                       "/out is kept at .*$SID" "$ERR"
assert_eq    "work ro: workdir untouched"                "$before" "$(tree "$WD")"

hb code --work none sh -c "$WRITE"
assert_eq    "work none: exit 0"                         0 "$RC"
assert_eq    "work none: /work not writable"             ro "$(val work)"
assert_eq    "work none: /work empty"                    0 "$(val files)"
assert_eq    "work none: /out kept"                      result "$(cat "$R/.sandbox/out/$SID/r.txt" 2>/dev/null)"

# ---- --ro: another directory, read-only ---------------------------------------------
SRC="$T_TMP/shared-lib"; mkdir -p "$SRC"; echo source > "$SRC/a.txt"
hb code --work none --ro "$SRC" sh -c 'echo "read=$(cat /ro/shared-lib/a.txt)"
touch /ro/shared-lib/x 2>/dev/null && echo ro=rw || echo ro=ro
echo changed > /ro/shared-lib/a.txt 2>/dev/null && echo edit=rw || echo edit=ro'
assert_eq    "ro: exit 0"                                0 "$RC"
assert_eq    "ro: readable at /ro/<name>"                source "$(val read)"
assert_eq    "ro: no new files"                          ro "$(val ro)"
assert_eq    "ro: no edits"                              ro "$(val edit)"
assert_eq    "ro: the directory untouched"               "a.txt:source" "$(cd "$SRC" && for f in *; do printf '%s:%s' "$f" "$(cat "$f")"; done)"

# ---- workdir: rw and rw+git ---------------------------------------------------------
RW='echo rw > /work/rw.txt; echo planted > /work/.git/HEAD 2>/dev/null && echo git=rw || echo git=ro'
hb code --work rw sh -c "$RW"
assert_eq    "work rw: exit 0"                           0 "$RC"
assert_eq    "work rw: the workdir is written"           rw "$(cat "$WD/rw.txt" 2>/dev/null)"
assert_eq    "work rw: .git read-only"                   ro "$(val git)"
assert_eq    "work rw: .git untouched"                   ref "$(cat "$WD/.git/HEAD")"
assert_no_match "work rw: no warning"                    'warn: --work' "$ERR"
hb code --work rw+git sh -c "$RW"
assert_eq    "work rw+git: .git writable"                rw "$(val git)"
assert_match "work rw+git: warns"                        'warn: --work rw\+git' "$ERR"
echo ref > "$WD/.git/HEAD"; rm -f "$WD/rw.txt"
# Nested repositories and .git files are read-only too; a .git the agent
# creates is a warning afterwards (code) or renamed (security).
mkdir -p "$WD/sub/.git" "$WD/mod"; echo ref > "$WD/sub/.git/HEAD"; echo 'gitdir: ../.git' > "$WD/mod/.git"
NESTED='echo planted > /work/sub/.git/HEAD 2>/dev/null && echo sub=rw || echo sub=ro
echo "gitdir: /tmp" > /work/mod/.git 2>/dev/null && echo mod=rw || echo mod=ro
mkdir -p /work/new/.git && echo "[core]" > /work/new/.git/config'
hb code --work rw sh -c "$NESTED"
assert_eq    "work rw: exit 0 (nested)"                  0 "$RC"
assert_eq    "work rw: a nested .git read-only"          ro "$(val sub)"
assert_eq    "work rw: a .git file read-only"            ro "$(val mod)"
assert_eq    "work rw: the nested .git untouched"        ref "$(cat "$WD/sub/.git/HEAD")"
assert_match "work rw: code warns about the new .git"    "warn: git: the agent created .git entries.*"$'\n'".*$WD/new/\.git" "$ERR"
if [[ -d "$WD/new/.git" ]]; then ok "work rw: code leaves it"; else bad "work rw: code leaves it" "gone"; fi
rm -rf "$WD/new"
hb security --work rw sh -c "$NESTED"
assert_eq    "work rw: security: exit 0"                 0 "$RC"
assert_match "work rw: security renames the new .git"    '>> git: .*renamed' "$ERR"
if [[ ! -e "$WD/new/.git" && -f "$WD/new/.git.harrbjorn-$SID/config" ]]; then ok "work rw: security: git no longer finds it"; else bad "work rw: security: git no longer finds it" "$(ls -a "$WD/new" 2>&1)"; fi
rm -rf "$WD/new" "$WD/sub" "$WD/mod"

# ---- sessions: --resume with more capabilities ----------------------------------------
hb code true
first="$SID"
hb code --resume --work rw --net "host:$PORT" true
assert_eq    "resume: exit 0"                            0 "$RC"
assert_eq    "resume: same session"                      "$first" "$SID"
assert_match "resume: warns about the widening"          "warn: --resume: session $first gets capabilities its HOME has not had" "$ERR"
assert_match "resume: the warning lists --work"          'has not had: [^'$'\n'']*work rw' "$ERR"
assert_match "resume: the warning lists host:PORT"       'has not had: [^'$'\n'']*host:'"$PORT" "$ERR"
hb code --sessions
assert_match "sessions: lists the session"               "$first" "$OUT"

# ---- fail-closed and refusals: nothing starts -------------------------------------------
free="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
logs_before="$(ls "$R/.sandbox/logs" | wc -l)"
hb code -p "127.0.0.1:$free" true
assert_ne    "-p without a listener: fails"              0 "$RC"
assert_match "-p without a listener: fail-closed"        'no forward proxy answering.*fail-closed' "$ERR"
assert_no_match "-p without a listener: no proxy started" '>> proxy' "$OUT"
assert_eq    "-p without a listener: no session"         "$logs_before" "$(ls "$R/.sandbox/logs" | wc -l)"

hb code -w "$HOME" true
assert_ne    "workdir \$HOME: refused"                   0 "$RC"
assert_match "workdir \$HOME: says why"                  'refusing workdir' "$ERR"
assert_no_match "workdir \$HOME: no proxy started"       '>> proxy' "$OUT"

# ---- agent tools (tests/test-image-tools.sh) -----------------------------------------------
# In both images: pentest builds FROM code, but a stale pentest image would
# miss what was added to code since.
TOOLS="git curl jq python3 node npm rg fd fdfind ps pgrep pkill tree xxd tmux strace pdftotext playwright certutil"
TOOLS_PROBE='for t; do command -v "$t" >/dev/null && echo "tool-$t=yes"; done
command -v ssh >/dev/null && echo tool-ssh=yes; true'
for uc in code security; do
  hb "$uc" --work none sh -c "$TOOLS_PROBE" sh $TOOLS
  assert_eq    "$uc: tools probe exit 0"                 0 "$RC"
  for t in $TOOLS; do
    assert_eq  "$uc: $t on PATH"                         yes "$(val "tool-$t")"
  done
  assert_eq    "$uc: no ssh on PATH"                     "" "$(val tool-ssh)"
done

# ---- security usecase ---------------------------------------------------------------------
hb security --work none sh -c 'command -v nmap >/dev/null && echo nmap=yes'
assert_eq    "security: exit 0"                          0 "$RC"
assert_match "security: the pentest image"               '>> sandbox \[pentest\]: image=harrbjorn/pentest:latest' "$OUT"
assert_eq    "security: pentest tools"                   yes "$(val nmap)"

# ---- extending the image: pi's system prompt and extensions ---------------------------------
# SBX_SECURITY_EXTEND_IMAGE: a layer built on top of the pentest image. Its
# SYSTEM.md lands where pi reads it, pi loads its extension from the
# read-only image (`--list-models` loads extensions without a model), and
# the pentest tools are still there.
LY="$T_TMP/layer"; mkdir -p "$LY/extensions"
printf '%s\n' 'ARG BASE' 'FROM ${BASE}' \
  'COPY SYSTEM.md /usr/local/share/pi/agent/SYSTEM.md' \
  'COPY extensions/ /usr/local/share/pi/agent/extensions/' > "$LY/Dockerfile"
echo "layer-prompt-$$" > "$LY/SYSTEM.md"
printf '%s\n' 'import { writeFileSync } from "node:fs";' \
  'export default function () { writeFileSync("/tmp/ext-loaded", "yes"); }' > "$LY/extensions/probe.ts"
SBX_SECURITY_EXTEND_IMAGE="$LY" hb security --work none sh -c '
  echo "prompt=$(cat ~/.pi/agent/SYSTEM.md)"
  pi --list-models >/dev/null 2>&1; echo "ext=$(cat /tmp/ext-loaded 2>/dev/null)"
  command -v nmap >/dev/null && echo nmap=yes'
assert_eq    "layer: exit 0"                             0 "$RC"
assert_match "layer: runs the layer image"               '>> sandbox \[pentest\]: image=harrbjorn/pentest-extended:latest' "$OUT"
assert_eq    "layer: pi's system prompt installed"       "layer-prompt-$$" "$(val prompt)"
assert_eq    "layer: pi loads its extension"             yes "$(val ext)"
assert_eq    "layer: on top of the pentest image"        yes "$(val nmap)"
podman rmi harrbjorn/pentest-extended:latest >/dev/null 2>&1

t_summary
