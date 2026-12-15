#!/usr/bin/env bash
# tests/test-sbx-main.sh — the wiring in sbx_main: which podman calls and
# arguments a session actually produces. Hermetic: fake podman, fake
# crun/resolvectl, a copy of the repo in a temp dir (tests/main-harness.sh).
# Run: bash tests/test-sbx-main.sh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$T_REPO/tests/main-harness.sh"

SESSION_NET='sbx-code-[0-9]+-[0-9]+-int'

# ---------------------------------------------------------------- baseline
run_main true
assert_eq   "baseline: exit 0"                     0 "$MAIN_RC"
assert_call "baseline: internal network"           network create --internal "$SESSION_NET"
proxy_run P
assert_arg  "baseline: proxy started"              P 'harrbjorn/sbx-proxy:latest'
sandbox_run SR
assert_tail "baseline: sandbox runs the command"   SR harrbjorn/code:latest true

# nofile: 65536, but never above the host's hard limit — rootless podman
# cannot raise it, and setrlimit then fails at startup (krun and crun).
assert_eq "nofile: hard limit above the cap gives 65536" 65536 "$(bash -c 'source "$1/lib/sandbox.sh"; sbx_nofile_limit 1048576' _ "$HR")"
assert_eq "nofile: unlimited gives 65536"         65536 "$(bash -c 'source "$1/lib/sandbox.sh"; sbx_nofile_limit unlimited' _ "$HR")"
assert_eq "nofile: a lower hard limit is used"    16384 "$(bash -c 'source "$1/lib/sandbox.sh"; sbx_nofile_limit 16384' _ "$HR")"
( ulimit -Sn 2048 && ulimit -Hn 2048 && run_main true )
sandbox_run SR; proxy_run P
assert_opt "nofile: sandbox within the host's limit" SR --ulimit 'nofile=2048:2048'
assert_opt "nofile: proxy within the host's limit"   P  --ulimit 'nofile=2048:2048'
assert_no_opt "nofile/crun: no KRUN_RLIMITS (sandbox)" SR -e 'KRUN_RLIMITS=.*'
assert_no_opt "nofile/crun: no KRUN_RLIMITS (proxy)"   P  -e 'KRUN_RLIMITS=.*'
# krun drops the OCI rlimits on the way into the guest: --ulimit only sets
# the VMM process on the host, and the guest's processes would start with
# the kernel default 1024/4096 (EMFILE in node). libkrun's guest init sets
# them from KRUN_RLIMITS (7 = RLIMIT_NOFILE).
( ulimit -Sn 2048 && ulimit -Hn 2048 && MAIN_RUNTIME=krun run_main true )
sandbox_run SR; proxy_run P
assert_opt "nofile/krun: sandbox guest limit"       SR -e 'KRUN_RLIMITS=7=2048:2048'
assert_opt "nofile/krun: proxy guest limit"         P  -e 'KRUN_RLIMITS=7=2048:2048'
assert_opt "nofile/krun: sandbox VMM limit kept"    SR --ulimit 'nofile=2048:2048'
assert_opt "nofile/krun: proxy VMM limit kept"      P  --ulimit 'nofile=2048:2048'
# Under krun the VMM's limit is the host's hard limit, not the guest's: its
# virtio-fs server holds one host fd for every inode the guest has looked up,
# so a guest walking a tree of more than 65536 files (du over a source tree)
# exhausts a 65536 limit and every open in the guest fails with EMFILE. The
# guest keeps 65536. Capped at 1048576, the kernel's default fs.nr_open.
nofile_args() { bash -c 'source "$1/lib/sandbox.sh"; sbx_nofile_args "$2" "$3" | tr "\0" " "' _ "$HR" "$@"; }
vmm_limit() { bash -c 'source "$1/lib/sandbox.sh"; sbx_vmm_nofile_limit "$2"' _ "$HR" "$1"; }
assert_eq "nofile: VMM limit is the host's hard limit"  524288  "$(vmm_limit 524288)"
assert_eq "nofile: VMM limit capped at 1048576"         1048576 "$(vmm_limit 4194304)"
assert_eq "nofile: VMM limit for unlimited is the cap"  1048576 "$(vmm_limit unlimited)"
assert_eq "nofile/krun: VMM gets the hard limit, guest 65536" \
  "--ulimit nofile=1048576:1048576 -e KRUN_RLIMITS=7=65536:65536 " "$(nofile_args krun 1048576)"
assert_eq "nofile/crun: the container gets 65536" \
  "--ulimit nofile=65536:65536 " "$(nofile_args crun 1048576)"
assert_eq "nofile/krun: a low hard limit for both" \
  "--ulimit nofile=2048:2048 -e KRUN_RLIMITS=7=2048:2048 " "$(nofile_args krun 2048)"
# The wiring: sbx_main passes the host's hard limit, so the VMMs get it.
# Needs a host hard limit above 65536 to tell the two apart.
if (( $(ulimit -Hn) >= 100000 )); then
  ( ulimit -Sn 100000 && ulimit -Hn 100000 && MAIN_RUNTIME=krun run_main true )
  sandbox_run SR; proxy_run P
  assert_opt "nofile/krun: sandbox VMM gets the hard limit" SR --ulimit 'nofile=100000:100000'
  assert_opt "nofile/krun: proxy VMM gets the hard limit"   P  --ulimit 'nofile=100000:100000'
  assert_opt "nofile/krun: sandbox guest stays at 65536"    SR -e 'KRUN_RLIMITS=7=65536:65536'
  assert_opt "nofile/krun: proxy guest stays at 65536"      P  -e 'KRUN_RLIMITS=7=65536:65536'
else
  echo "SKIP  nofile/krun wiring above 65536: host hard limit $(ulimit -Hn)"
fi

# Without a model (SBX_MODEL_BASE_URL) the sandbox still starts (bash, pi
# against a provider the agent logs in to itself): only a warning, and no
# model variables are passed in. No Anthropic variables in any case.
run_main true
sandbox_run SR
assert_eq     "no model: exit 0"                   0 "$MAIN_RC"
assert_match  "no model: warns"                    'no SBX_MODEL_BASE_URL' "$MAIN_ERR"
assert_no_opt "no model: no model variables"       SR -e 'SBX_MODEL.*'
assert_tail   "no model: sandbox runs"             SR harrbjorn/code:latest true
SBX_MODEL_BASE_URL=https://llm.example.net/v1 SBX_MODEL=m SBX_MODEL_API_KEY=k \
SBX_MODEL_CONTEXT_WINDOW=65536 SBX_MODEL_MAX_TOKENS=8192 ANTHROPIC_API_KEY=a run_main true
sandbox_run SR
for v in SBX_MODEL_BASE_URL SBX_MODEL SBX_MODEL_API_KEY SBX_MODEL_CONTEXT_WINDOW SBX_MODEL_MAX_TOKENS; do
  assert_opt  "with model: -e $v"                  SR -e "$v"
done
assert_no_opt "with model: no ANTHROPIC_*"         SR -e 'ANTHROPIC_.*'
assert_match  "with model: logged"                 '>> model: m at https://llm\.example\.net/v1' "$MAIN_OUT"

# The readiness probe (sbx_wait_tcp) uses raw /dev/tcp. It must run in the
# sandbox's runtime: under krun the socket use happens inside the guest, not
# as a bash process on the host kernel.
find_call PR run --entrypoint bash --network "$SESSION_NET"
assert_opt "probe: same runtime as the sandbox"    PR --runtime crun

# ------------------------------------------------- session files removed on exit
# The proxy's per-session files in .sandbox go with the session (the EXIT
# trap); the reaper is only for sessions that never ran it.
run_main true
for f in 'allowlist-*' 'resolv-*' 'proxy-*'; do
  if compgen -G "$HR/.sandbox/$f" >/dev/null; then
    bad "cleanup: no $f left" "$(cd "$HR/.sandbox" && echo $f)"
  else ok "cleanup: no $f left"; fi
done

# ------------------------------------------------------- workdir guard wired
run_main -w "$HH" true
assert_ne      "workdir: -w \$HOME refused"           0 "$MAIN_RC"
assert_match   "workdir: message"                     'refusing workdir' "$MAIN_ERR"
assert_no_call "workdir: nothing created before the guard" network create

run_main -w "$HR" true
assert_ne      "workdir: -w <harrbjorn repo> refused" 0 "$MAIN_RC"

# --------------------------------------------- nothing before sbx_preflight
# Every phase up to sbx_preflight only checks and resolves: podman's first
# call is preflight's `podman info`, and when that fails nothing exists.
run_main true
assert_call    "preflight: podman info is podman's first call" info
assert_eq      "preflight: ... and the very first"     1 "$CALL_AT"
find "$HR/.sandbox" > "$T_TMP/before" 2>/dev/null
FAKE_PODMAN_INFO_RC=1 run_main --net example.com,host:9443 --work ro true
assert_ne      "preflight: podman info fails: refused" 0 "$MAIN_RC"
assert_match   "preflight: message"                    'podman info failed' "$MAIN_ERR"
assert_eq      "preflight: no podman call but info"    "info " "$(podman_calls)"
find "$HR/.sandbox" > "$T_TMP/after" 2>/dev/null
assert_eq      "preflight: nothing created on the host" "$(cat "$T_TMP/before")" "$(cat "$T_TMP/after")"

# ---------------------------------------------------- flat agent HOME mounted
run_main true
sandbox_run SR
assert_opt "agent HOME: flat, one per session below the workdir key" \
  SR -v "$HR/\.sandbox/agent-home/code/proj-[0-9a-f]{16}/code-[0-9]+-[0-9]+:/home/agent:z"

# ------------------------------------------------------- --work (workdir mode)
# The workdir is a capability: overlay is the default (workdir untouched,
# changes as a patch), ro and none get a writable /out per session instead,
# rw is writable with .git read-only, and rw+git drops the .git cover
# (with a warning). The mounts per mode come from sbx_mount_args.
# mounts WORK — fill M with sbx_mount_args for --work WORK on $HH/proj, with
# /ovl as the overlay directory, /o as /out and the workdir's covered .git
# entries (sbx_git_covered).
mounts() {
  M=()
  _sbx_read0_t < <(bash -c 'source "$1/lib/sandbox.sh"; _sbx_read0 g < <(sbx_git_covered "$3"); sbx_mount_args "$2" "$3" /ovl /o ${g[@]+"${g[@]}"}' _ "$HR" "$1" "$HH/proj")
}
_sbx_read0_t() { local x; while IFS= read -r -d '' x; do M+=("$x"); done; }
mounts overlay
assert_opt    "work overlay: /work is an overlay"  M -v "$HH/proj:/work:O,upperdir=/ovl/up,workdir=/ovl/wk"
assert_no_opt "work overlay: no rw bind"           M -v '.*:/work:z'
assert_no_opt "work overlay: no /out"              M -v '.*:/out:.*'
mounts rw
assert_opt    "work rw: workdir rw"                M -v "$HH/proj:/work:z"
assert_no_opt "work rw: no .git mount without .git" M -v '.*:/work/\.git(:.*)?'
assert_no_opt "work rw: no /out"                   M -v '.*:/out:.*'
mkdir -p "$HH/proj/.git"
mounts rw
assert_opt    "work rw: .git mounted read-only"    M -v "$HH/proj/\.git:/work/\.git:ro"
mounts rw+git
assert_opt    "work rw+git: workdir rw"            M -v "$HH/proj:/work:z"
assert_no_opt "work rw+git: no ro mount"           M -v '.*:/work/\.git:ro'
mounts ro
assert_no_opt "work ro: no .git mount of its own"  M -v '.*:/work/\.git(:.*)?'
rmdir "$HH/proj/.git"; ln -s /tmp "$HH/proj/.git"
mounts rw
assert_no_opt "work rw: a .git symlink is not mounted" M -v '.*:/work/\.git(:.*)?'
rm "$HH/proj/.git"
# Nested repositories and .git files (submodules, worktrees) too.
mkdir -p "$HH/proj/sub/.git" "$HH/proj/mod"; echo 'gitdir: /x' > "$HH/proj/mod/.git"
mounts rw
assert_opt    "work rw: a nested .git read-only"   M -v "$HH/proj/sub/\.git:/work/sub/\.git:ro"
assert_opt    "work rw: a .git file read-only"     M -v "$HH/proj/mod/\.git:/work/mod/\.git:ro"
mounts rw+git
assert_no_opt "work rw+git: nested not covered"    M -v '.*:/work/.*\.git:ro'
rm -rf "$HH/proj/sub" "$HH/proj/mod"
mounts ro
assert_opt    "work ro: workdir read-only"         M -v "$HH/proj:/work:ro,z"
assert_opt    "work ro: writable /out"             M -v '/o:/out:z'
mounts none
assert_no_opt "work none: workdir not mounted"     M -v '.*:/work(:.*)?'
# podman refuses -w /work when nothing is mounted there (stat against the
# rootfs), so /work is an empty, read-only tmpfs.
assert_opt    "work none: empty read-only /work"   M --tmpfs '/work:ro,size=1m,mode=0555'
assert_opt    "work none: writable /out"           M -v '/o:/out:z'

# Wired into sbx_main: the mounts reach the sandbox, the session's overlay
# and /out directories exist, and /out is shown or removed afterwards.
OUTD="$HR/\.sandbox/out/code-[0-9]+-[0-9]+"
run_main true
sandbox_run SR
assert_opt    "work: overlay is the default"       SR -v "$HH/proj:/work:O,upperdir=$HR/\.sandbox/overlay/code-[0-9]+-[0-9]+/up,workdir=.*"
assert_opt    "work: working directory /work"      SR -w /work

mkdir -p "$HH/proj/.git"
run_main --work rw true
sandbox_run SR
assert_eq     "work rw: exit 0"                    0 "$MAIN_RC"
assert_opt    "work rw: .git read-only in the sandbox" SR -v "$HH/proj/\.git:/work/\.git:ro"
assert_no_match "work rw: no warning"              'warn: --work' "$MAIN_ERR"
run_main --work rw+git true
assert_eq     "work rw+git: exit 0"                0 "$MAIN_RC"
assert_match  "work rw+git: warns"                 'warn: --work rw\+git' "$MAIN_ERR"
rmdir "$HH/proj/.git"
run_main --work rw+git true
assert_no_match "work rw+git: no warning without .git" 'warn: --work' "$MAIN_ERR"

# A .git the agent creates (lib/workdir.sh, sbx_new_git): afterwards a
# warning (code, the fallback) or a rename (SBX_NEW_GIT=rename, security).
# One that existed is covered, not reported; one podman -v cannot mount
# (':' in its path) is said at the start and handled like a new one.
mkdir -p "$HH/proj/old/.git" "$HH/proj/a:b/.git"
FAKE_PODMAN_SANDBOX_DO="mkdir -p '$HH/proj/new/.git'" run_main --work rw true
sandbox_run SR
assert_eq       "new .git: exit 0"                 0 "$MAIN_RC"
assert_opt      "new .git: an existing one covered" SR -v "$HH/proj/old/\.git:/work/old/\.git:ro"
assert_no_opt   "new .git: ':' not mounted"        SR -v ".*a:b.*"
assert_match    "new .git: ':' said at the start"  "warn: git: .*$HH/proj/a:b/\.git.*not read-only" "$MAIN_ERR"
assert_match    "new .git: code warns"             "warn: git: the agent created .git entries" "$MAIN_ERR"
assert_match    "new .git: the new one listed"     "$HH/proj/new/\.git" "$MAIN_ERR"
assert_match    "new .git: the uncovered one listed" "     $HH/proj/a:b/\.git" "$MAIN_ERR"
assert_no_match "new .git: the covered one not listed" "     $HH/proj/old/\.git" "$MAIN_ERR"
if [[ -d "$HH/proj/new/.git" ]]; then ok "new .git: code renames nothing"; else bad "new .git: code renames nothing" "gone"; fi
rm -rf "$HH/proj/new" "$HH/proj/a:b"

FAKE_PODMAN_SANDBOX_DO="mkdir -p '$HH/proj/new/.git'" SBX_NEW_GIT=rename run_main --work rw true
assert_match    "new .git: rename says so"         '>> git: .*renamed' "$MAIN_ERR"
if compgen -G "$HH/proj/new/.git.harrbjorn-code-*" >/dev/null && [[ ! -e "$HH/proj/new/.git" ]]; then ok "new .git: renamed"; else bad "new .git: renamed" "$(ls -a "$HH/proj/new")"; fi
if [[ -d "$HH/proj/old/.git" ]]; then ok "new .git: the covered one kept"; else bad "new .git: the covered one kept" "gone"; fi
rm -rf "$HH/proj/new"

FAKE_PODMAN_SANDBOX_DO="mkdir -p '$HH/proj/new/.git'" run_main --work rw+git true
assert_no_match "new .git: rw+git leaves git alone" 'warn: git:' "$MAIN_ERR"
rm -rf "$HH/proj/new" "$HH/proj/old"

# The session ends before harrbjorn looks (here: TERM to harrbjorn while
# the sandbox runs): said on the way out.
FAKE_PODMAN_SANDBOX_DO='kill -TERM "$(ps -o ppid= -p "$PPID")"' run_main --work rw true
assert_match    "new .git: not checked when cut short" "warn: git: the session ended before .* checked" "$MAIN_ERR"

rm -rf "$HR/.sandbox/out"
run_main --work ro true
sandbox_run SR
assert_eq     "work ro: exit 0"                    0 "$MAIN_RC"
assert_opt    "work ro: the session's /out"        SR -v "$OUTD:/out:z"
assert_match  "work ro: an empty /out is reported" 'out: nothing written to /out' "$MAIN_ERR"
if compgen -G "$HR/.sandbox/out/code-*" >/dev/null; then bad "work ro: an empty /out is removed" "exists"; else ok "work ro: an empty /out is removed"; fi

FAKE_PODMAN_SANDBOX_DO='mkdir -p "$1/x/.git"' run_main --work ro true
assert_match  "work ro: a .git in /out is reported" "warn: git: .*"$'\n'".*$OUTD/x/\.git" "$MAIN_ERR"
FAKE_PODMAN_SANDBOX_DO='mkdir -p "$1/x/.git"' SBX_NEW_GIT=rename run_main --work none true
if compgen -G "$HR/.sandbox/out/code-*/x/.git.harrbjorn-code-*" >/dev/null; then ok "work none: a .git in /out renamed"; else bad "work none: a .git in /out renamed" "not renamed"; fi
rm -rf "$HR/.sandbox/out"

FAKE_PODMAN_OUT_FILE=result.txt run_main --work none true
sandbox_run SR
assert_eq     "work none: exit 0"                  0 "$MAIN_RC"
assert_opt    "work none: the session's /out"      SR -v "$OUTD:/out:z"
assert_match  "work none: /out shown afterwards"   "out: .*$OUTD" "$MAIN_ERR"
assert_match  "work none: its content listed"      'result\.txt' "$MAIN_ERR"
if compgen -G "$HR/.sandbox/out/code-*/result.txt" >/dev/null; then ok "work none: /out kept"; else bad "work none: /out kept" "gone"; fi
assert_opt    "work none: the workdir keys the session" SR -v "$HR/\.sandbox/agent-home/code/proj-[0-9a-f]{16}/.*"
rm -rf "$HR/.sandbox/out"

run_main --work bogus true
assert_ne      "work: unknown mode refused"        0 "$MAIN_RC"
assert_match   "work: message names the mode"      "--work.*bogus" "$MAIN_ERR"
assert_no_call "work: unknown mode: nothing created" network create
run_main --work
assert_ne      "work: refused without an argument" 0 "$MAIN_RC"
for f in --overlay --git-rw; do
  run_main "$f" true
  assert_ne    "work: $f is gone"                  0 "$MAIN_RC"
  assert_match "work: $f is unknown"               "unknown option: $f" "$MAIN_ERR"
done

# ---------------------------------------------------------------- --ro DIR
# Each --ro directory read-only at /ro/<its name>, in every --work mode:
# its physical path (sbx_ro_dir), relative to the current directory. The
# same directory twice is one mount; two with the same name are refused, as
# is anything the workdir guard refuses, before anything is created.
mkdir -p "$HH/lib" "$HH/docs" "$HH/other/lib"; ln -sfn "$HH/docs" "$HH/docs-link"
ro_mounts() { count_arg "$1" '.*:/ro/.*'; }
run_main true
sandbox_run SR
assert_eq     "ro: nothing at /ro without --ro"    0 "$(ro_mounts SR)"
run_main --ro "$HH/lib" --ro ../docs-link --ro "$HH/lib/" true
sandbox_run SR
assert_eq     "ro: exit 0"                         0 "$MAIN_RC"
assert_opt    "ro: read-only at /ro/<name>"        SR -v "$HH/lib:/ro/lib:ro,z"
assert_opt    "ro: relative, its physical path"    SR -v "$HH/docs:/ro/docs:ro,z"
assert_eq     "ro: the same directory once"        2 "$(ro_mounts SR)"
assert_match  "ro: shown at startup"               ">> ro: $HH/lib at /ro/lib" "$MAIN_OUT"
for w in overlay ro none rw rw+git; do
  run_main --work "$w" --ro "$HH/lib" true
  sandbox_run SR
  assert_opt  "ro: with --work $w"                 SR -v "$HH/lib:/ro/lib:ro,z"
done
run_main --ro "$HH/lib" --ro "$HH/other/lib" true
assert_ne      "ro: two with one name refused"     0 "$MAIN_RC"
assert_match   "ro: message names both"            "--ro: .*/other/lib and .*/lib would both be /ro/lib" "$MAIN_ERR"
assert_no_call "ro: nothing created"               network create
run_main --ro "$HH" true
assert_ne      "ro: \$HOME refused"               0 "$MAIN_RC"
assert_match   "ro: message"                       '--ro: refusing' "$MAIN_ERR"
assert_no_call "ro: nothing created before the guard" network create
run_main --ro "$HH/nope" true
assert_ne      "ro: a missing directory refused"   0 "$MAIN_RC"
run_main --ro
assert_ne      "ro: refused without an argument"   0 "$MAIN_RC"

# ---------------------------------------------------- -p keeps --internal
# With an external proxy (Burp) the session net stays --internal: a relay
# (socat) on the internal net + the podman net forwards ONLY fixed ports —
# the external proxy, the model port and the host ports (--net host:PORT).
# In the sandbox host.containers.internal points at the relay, so model URLs
# and host:PORT URLs work unchanged, and the agent reaches nothing else
# directly.
#
# The allowlist holds with -p too: harrbjorn's Smokescreen is Burp's
# upstream proxy (sandbox → relay → Burp → Smokescreen → target), published
# on the host's loopback only and not attached to the session net — the
# sandbox reaches it only through Burp. Trusted host ports go through the
# relay, never through Smokescreen. Before the sandbox starts, a canary
# checks that Burp really sends on to Smokescreen; otherwise fail-closed.
# The sandbox's proxy settings (sbx_proxy_env): by default the per-session
# Smokescreen, and the host only through it; with -p the relay, the host
# straight to the relay.
penv() { # URL [RELAY_IP] — fill PE with sbx_proxy_env
  PE=()
  local x
  while IFS= read -r -d '' x; do PE+=("$x"); done \
    < <(bash -c 'source "$1/lib/sandbox.sh"; shift; sbx_proxy_env "$@"' _ "$HR" "$@")
}
penv http://sbx-x-proxy:3128
for v in HTTP_PROXY http_proxy HTTPS_PROXY https_proxy; do
  assert_opt  "proxy env: $v -> Smokescreen"        PE -e "$v=http://sbx-x-proxy:3128"
done
assert_opt    "proxy env: NO_PROXY is loopback only" PE -e 'NO_PROXY=localhost,127\.0\.0\.1,::1'
assert_opt    "proxy env: no_proxy is loopback only" PE -e 'no_proxy=localhost,127\.0\.0\.1,::1'
assert_no_arg "proxy env: no --add-host"            PE --add-host
assert_no_opt "proxy env: no SBX_EXTERNAL_PROXY"    PE -e 'SBX_EXTERNAL_PROXY.*'
penv http://sbx-x-relay:4321 10.89.0.9
assert_opt    "proxy env -p: HTTPS_PROXY -> relay"  PE -e 'HTTPS_PROXY=http://sbx-x-relay:4321'
assert_opt    "proxy env -p: SBX_EXTERNAL_PROXY"    PE -e 'SBX_EXTERNAL_PROXY=http://sbx-x-relay:4321'
assert_opt    "proxy env -p: NO_PROXY has the host" PE -e 'NO_PROXY=localhost,127\.0\.0\.1,::1,host\.containers\.internal'
assert_opt    "proxy env -p: the host is the relay" PE --add-host 'host\.containers\.internal:10\.89\.0\.9'
run_main true
sandbox_run SR
assert_opt    "proxy env: wired to the session's proxy" SR -e 'HTTP_PROXY=http://sbx-code-[0-9]+-[0-9]+-proxy:3128'

export SBX_MODEL_BASE_URL=http://localhost:8000

run_main -p 127.0.0.1:4321 --net host:9443 true
assert_eq     "-p: exit 0"                          0 "$MAIN_RC"
assert_call   "-p: the network is --internal"       network create --internal "$SESSION_NET"
proxy_run U
assert_arg    "-p: Smokescreen started"             U 'harrbjorn/sbx-proxy:latest'
assert_opt    "-p: Smokescreen published on loopback only" U -p '127\.0\.0\.1:3129:3128'
assert_opt    "-p: Smokescreen on the podman network" U --network podman
assert_no_opt "-p: Smokescreen not on the session network" U --network "$SESSION_NET"
assert_arg    "-p: Smokescreen hardened (--read-only)" U --read-only
for f in '--cap-drop ALL' '--security-opt no-new-privileges' '--user 65534:65534'; do
  # shellcheck disable=SC2086  # OPT VALUE, split on purpose
  assert_opt  "-p: Smokescreen hardened ($f)"      U $f
done
assert_no_match "-p: no trusted host ports in Smokescreen" '169\.254\.1\.2' "$(cat "$PLOG.config/proxy.yaml" 2>/dev/null)"
assert_match    "-p: the allowlist is enforced"     'action: enforce' "$(cat "$PLOG.config/acl.yaml" 2>/dev/null)"
assert_no_match "-p: only the model by default (local model)" 'allowed_domains' "$(cat "$PLOG.config/acl.yaml" 2>/dev/null)"
assert_call   "-p: canary against Burp at the host's address" burp-chained 'sbx-code-[0-9]+-[0-9]+-proxy' '127\.0\.0\.1:4321'
canary_at="$CALL_AT"; sandbox_run SR
if [[ -n "$canary_at" && -n "$CALL_AT" ]] && (( canary_at < CALL_AT )); then
  ok "-p: canary before the sandbox"; else bad "-p: canary before the sandbox" "canary call '$canary_at', sandbox call '$CALL_AT'"; fi
assert_call   "-p: Smokescreen's audit log saved"   logs 'sbx-code-[0-9]+-[0-9]+-proxy'
assert_call   "-p: Smokescreen removed"             rm 'sbx-code-[0-9]+-[0-9]+-proxy'
relay_run R
assert_arg    "-p: relay image"                     R 'harrbjorn/sbx-relay:latest'
assert_opt    "-p: relay on the podman network"     R --network podman
assert_opt    "-p: relay on the internal network"   R --network "$SESSION_NET"
assert_arg    "-p: relay hardened (--read-only)"    R --read-only
for f in '--cap-drop ALL' '--security-opt no-new-privileges' '--user 65534:65534' '--pids-limit [0-9]+' '--memory [0-9]+m'; do
  # shellcheck disable=SC2086  # OPT VALUE, split on purpose
  assert_opt  "-p: relay hardened ($f)"            R $f
done
assert_arg    "-p: relay -> Burp"                   R '4321:host\.containers\.internal:4321'
assert_arg    "-p: relay -> model port"             R '8000:host\.containers\.internal:8000'
assert_arg    "-p: relay -> host port"              R '9443:host\.containers\.internal:9443'
assert_no_arg "-p: no other ports"                  R '[0-9]+:.+:(22|80|443)'
sandbox_run SR
assert_opt    "-p: HTTP_PROXY -> relay"             SR -e 'HTTP_PROXY=http://sbx-code-[0-9]+-[0-9]+-relay:4321'
assert_opt    "-p: SBX_EXTERNAL_PROXY -> relay"     SR -e 'SBX_EXTERNAL_PROXY=http://sbx-code-[0-9]+-[0-9]+-relay:4321'
assert_opt    "-p: host.containers.internal -> relay" SR --add-host 'host\.containers\.internal:10\.89\.0\.2'
assert_opt    "-p: NO_PROXY has host.containers.internal" SR -e 'NO_PROXY=.*host\.containers\.internal.*'
assert_opt    "-p: sandbox on the internal network" SR --network "$SESSION_NET"
assert_no_opt "-p: sandbox not on the podman network" SR --network podman
assert_call   "-p: relay stopped"                   stop -t 1 'sbx-code-[0-9]+-[0-9]+-relay'
assert_call   "-p: relay removed"                   rm 'sbx-code-[0-9]+-[0-9]+-relay'

# Under krun --sysctl applies to the network namespace on the host, not to
# the guest kernel (where ip_unprivileged_port_start is 1024), and
# --cap-drop/--user grant no caps in the guest: the relay must run as root
# in the guest to listen below 1024 (--net host:443). The host side (the VMM
# process) still has no caps, NNP, seccomp.
start_relay_with() { # RUNTIME ARR — fill ARR with the relay's podman run under RUNTIME
  : > "$PLOG"
  ( PODMAN="$HB/podman" FAKE_PODMAN_LOG="$PLOG" bash -c '
      source "$1/lib/sandbox.sh"
      NET_NAME=sbx-t-int RELAY_NAME=sbx-t-relay
      sbx_wait_tcp() { return 0; }
      sbx_start_relay "$2" 443:host.containers.internal:9443
    ' _ "$HR" "$1" >/dev/null 2>&1 )
  run_args "$2" sbx-t-relay
}
start_relay_with krun R
assert_opt "-p/krun: relay as root in the guest"   R --user 0:0
assert_opt "-p/krun: VMM still without caps"       R --cap-drop ALL
assert_opt "-p/krun: VMM still no-new-privileges"  R --security-opt no-new-privileges
start_relay_with crun R
assert_opt "-p/crun: relay as 65534"               R --user 65534:65534
assert_opt "-p/crun: sysctl for low ports"         R --sysctl 'net\.ipv4\.ip_unprivileged_port_start=0'

# A host port equal to the model port is the same port: one relay listener,
# not two (socat cannot listen twice on one port).
run_main -p 127.0.0.1:4321 --net host:9443,host:8000 true
relay_run R
assert_eq    "-p: host port = model port relayed once" 1 "$(count_arg R '8000:host\.containers\.internal:8000')"

run_main -p 192.0.2.10:8080 true
relay_run R
assert_arg   "-p: a non-loopback proxy is relayed to its address" R '8080:192\.0\.2\.10:8080'

run_main -p 192.0.2.10:8000 true
assert_ne    "-p: port collision with the model port refused" 0 "$MAIN_RC"
assert_match "-p: collision message"                'port 8000' "$MAIN_ERR"

FAKE_TCP_PROBE_RC=1 run_main -p 127.0.0.1:4321 true
assert_ne      "-p: fail-closed when the proxy does not answer" 0 "$MAIN_RC"
assert_no_call "-p: fail-closed: nothing created"   network create

run_main -p 127.0.0.1:4321 --net example.com true
assert_no_match "-p: --net gives no «no effect» warning" 'no effect' "$MAIN_ERR"
assert_match    "-p: --net lands in the allowlist"   "'example\.com'" "$(cat "$PLOG.config/acl.yaml" 2>/dev/null)"
run_main -p 127.0.0.1:4321 --net @all true
assert_match    "-p: --net @all gives open egress"   'action: open' "$(cat "$PLOG.config/acl.yaml" 2>/dev/null)"
assert_match    "-p: open egress is warned about"    'warn: open egress' "$MAIN_ERR"
run_main -p localhost:4321 true
assert_call     "-p localhost: canary to localhost:4321" burp-chained '[^ ]+' 'localhost:4321'

SBX_UPSTREAM_PORT=4000 run_main -p 127.0.0.1:4321 true
proxy_run U
assert_opt     "-p: SBX_UPSTREAM_PORT picks the port" U -p '127\.0\.0\.1:4000:3128'
SBX_UPSTREAM_PORT=0 run_main -p 127.0.0.1:4321 true
assert_ne      "-p: bad SBX_UPSTREAM_PORT refused"   0 "$MAIN_RC"
assert_no_call "-p: bad port: nothing created"       network create

FAKE_BURP_CHAINED_RC=1 run_main -p 127.0.0.1:4321 true
assert_ne    "-p: fail-closed when Burp is not chained" 0 "$MAIN_RC"
assert_match "-p: the message points at the upstream setting" 'Upstream proxy servers.*127\.0\.0\.1:3129' "$MAIN_ERR"
assert_fails "-p: no sandbox without the chain"      sandbox_run SR
unset SBX_MODEL_BASE_URL

# --------------------------------------------- --net: only the model by default
# Without --net only the model endpoint is open, derived from
# SBX_MODEL_BASE_URL: a local model → trusted port; a remote base URL → the
# API host, and when the name points at private addresses they are opened
# on the model port only; no base URL → nothing (no implicit @anthropic).
# Everything else is explicit on the command line: --net host,@set,host:PORT,@all.
acl() { cat "$PLOG.config/acl.yaml" 2>/dev/null; }
pyaml() { cat "$PLOG.config/proxy.yaml" 2>/dev/null; }
acl_action() { sed -n 's/^ *action: *//p' "$PLOG.config/acl.yaml" 2>/dev/null | head -1; }
run_main true
assert_eq       "net: enforced by default"             enforce "$(acl_action)"
assert_no_match "net: enforced: no open ranges"        '0\.0\.0\.0/0|::/0' "$(pyaml)"
assert_no_match "net: no base URL: no @anthropic"      'anthropic|claude' "$(acl)"
assert_no_match "net: no dev hosts by default"         'github|npmjs|pypi|debian' "$(acl)"
assert_no_match "net: no open-egress warning"          'open egress' "$MAIN_ERR"
run_main --net @anthropic true
assert_match    "net: @anthropic can be opened explicitly" "'api\.anthropic\.com'" "$(acl)"

SBX_MODEL_BASE_URL=http://localhost:8000 run_main true
assert_eq       "net: local model: exit 0"             0 "$MAIN_RC"
assert_no_match "net: local model: no hosts"           'anthropic|claude|github|npmjs|pypi' "$(acl)"
assert_match    "net: local model: the model port is trusted" '169\.254\.1\.2:8000' "$(pyaml)"

SBX_MODEL_BASE_URL=https://LLM.example.net:8443/v1 run_main true
assert_match    "net: remote base URL: the API host"   "'llm\.example\.net'" "$(acl)"
assert_no_match "net: remote base URL: not @anthropic" 'anthropic|claude' "$(acl)"
assert_no_match "net: remote base URL: no port warning" 'all ports' "$MAIN_ERR"
assert_no_match "net: public name: no address exceptions" 'allow_addresses' "$(pyaml)"
SBX_MODEL_BASE_URL=http://10.0.0.9:8000 run_main true
assert_match    "net: base URL on a private IP keeps the port" '10\.0\.0\.9:8000' "$(pyaml)"

# A name on private addresses (an internal model server over https):
# Smokescreen refuses private addresses whatever the ACL says, so the
# addresses the name resolves to on the host are opened — on the model port
# only, never loopback/link-local.
FAKE_RESOLVE="10.20.30.40 127.0.0.1 169.254.169.254" SBX_MODEL_BASE_URL=https://llm.example.net/v1 run_main true
assert_eq       "net: private name: exit 0"            0 "$MAIN_RC"
assert_match    "net: private name: the name in the ACL" "'llm\.example\.net'" "$(acl)"
assert_match    "net: private name: the address on 443" "'10\.20\.30\.40:443'" "$(pyaml)"
assert_no_match "net: private name: not loopback"      '127\.0\.0\.1' "$(pyaml)"
assert_no_match "net: private name: not metadata"      '169\.254\.169\.254' "$(pyaml)"
assert_no_match "net: private name: no port warning"   'all ports' "$MAIN_ERR"
FAKE_RESOLVE="10.20.30.40" SBX_MODEL_BASE_URL=https://llm.example.net:8443/v1 run_main true
assert_match    "net: private name: explicit port"     "'10\.20\.30\.40:8443'" "$(pyaml)"
FAKE_RESOLVE="10.20.30.40" SBX_MODEL_BASE_URL=http://llm.example.net/v1 run_main true
assert_match    "net: private name: http gives 80"     "'10\.20\.30\.40:80'" "$(pyaml)"

export SBX_MODEL_BASE_URL=http://localhost:8000
run_main --net @dev true
assert_match    "net: @dev opens the dev hosts"        "'github\.com'.*" "$(acl | tr '\n' ' ')"
assert_match    "net: @dev: npm"                       "'registry\.npmjs\.org'" "$(acl)"
assert_match    "net: the sets are logged"             '>> net: .*@dev' "$MAIN_OUT"
run_main --net example.com --net @npm,192.0.2.7 true
assert_match    "net: repeated --net, host"            "'example\.com'" "$(acl)"
assert_match    "net: repeated --net, set"             "'registry\.npmjs\.org'" "$(acl)"
assert_match    "net: repeated --net, IP"              "192\.0\.2\.7" "$(acl)"
run_main --net host:9443 true
assert_match    "net: host:PORT trusted"               '169\.254\.1\.2:9443' "$(pyaml)"
assert_match    "net: host:PORT logged"                'host ports: 9443' "$MAIN_OUT"
run_main --net @all true
assert_eq       "net: @all gives open egress"          open "$(acl_action)"
assert_match    "net: @all warned about"               'warn: open egress' "$MAIN_ERR"
assert_match    "net: @all: the warning names the LAN and the host" 'open egress.*private.*host' "$MAIN_ERR"
assert_match    "net: @all: every IPv4 address"        "'0\.0\.0\.0/0'" "$(pyaml)"
assert_match    "net: @all: every IPv6 address"        "'::/0'" "$(pyaml)"
assert_no_match "net: @all: no allowed_domains"        'allowed_domains' "$(acl)"
run_main --net @all,host:9443 true
assert_eq       "net: @all + host:PORT: open"          open "$(acl_action)"
assert_match    "net: @all + host:PORT: the host port" '169\.254\.1\.2:9443' "$(pyaml)"
run_main --net '*.example.org' true
assert_eq       "net: '*.x' is only a domain"          enforce "$(acl_action)"
unset SBX_MODEL_BASE_URL

for bad in '*' @all,example.com @nope host:0; do
  run_main --net "$bad" true
  assert_ne      "net: --net $bad refused"             0 "$MAIN_RC"
  assert_no_call "net: --net $bad: nothing created"    network create
done
printf 'x.example\n' > "$HH/proj/scope"
run_main --net @./scope true
assert_ne       "net: a set file in the workdir is refused" 0 "$MAIN_RC"
rm -f "$HH/proj/scope"
run_main --net
assert_ne       "net: refused without an argument"     0 "$MAIN_RC"
for f in -a -f -H; do
  run_main "$f" x true
  assert_match  "net: $f is gone"                      "unknown option: $f" "$MAIN_ERR"
done
run_main --no-default-allowlist true
assert_match    "net: --no-default-allowlist is gone"  'unknown option: --no-default-allowlist' "$MAIN_ERR"

# Open egress is only --net @all on the command line, never env:
# SBX_OPEN_NETWORK from env/.env is ignored with a warning, so an export from
# one session cannot quietly open another.
SBX_OPEN_NETWORK=1 run_main true
assert_eq       "egress: SBX_OPEN_NETWORK does not open" enforce "$(acl_action)"
assert_match    "egress: SBX_OPEN_NETWORK warns"       'warn: SBX_OPEN_NETWORK is ignored.*open egress: --net @all' "$MAIN_ERR"

# ------------------------------------ one HOME per session; resume is explicit
# A new session starts with an empty HOME (seeded from the image): earlier
# sessions do not affect it. --resume reuses the last used session's HOME
# (as it was), --resume=ID a given one; --sessions lists them. Sessions sit
# side by side and are pruned by SBX_KEEP_SESSIONS (the last used are kept).
HBASE="$HR/.sandbox/agent-home/code"
home_of() { local SR v; sandbox_run SR || return 0; v="$(opt_value SR -v '.*:/home/agent:z')"; echo "${v%:/home/agent:z}"; }
rm -rf "$HBASE"
run_main true; H1="$(home_of)"
assert_match    "sessions: a new session gets its own HOME" "^$HBASE/proj-[0-9a-f]{16}/code-[0-9]+-[0-9]+\$" "$H1"
assert_match    "sessions: the session id is shown at the end" "session $(basename "$H1").*--resume" "$MAIN_ERR"
run_main true; H2="$(home_of)"
assert_ne       "sessions: the next session gets a new HOME" "$H1" "$H2"
run_main --resume true
assert_eq       "sessions: --resume takes the last used" "$H2" "$(home_of)"
run_main "--resume=$(basename "$H1")" true
assert_eq       "sessions: --resume=ID takes that session" "$H1" "$(home_of)"
run_main --resume true
assert_eq       "sessions: resume makes the session the last used" "$H1" "$(home_of)"

run_main --sessions
assert_eq       "sessions: --sessions: exit 0"         0 "$MAIN_RC"
assert_match    "sessions: --sessions lists the sessions" "$(basename "$H1").*"$'\n'".*$(basename "$H2")" "$MAIN_OUT"
assert_no_call  "sessions: --sessions starts nothing"  run

run_main --resume=code-1-1 true
assert_ne       "sessions: an unknown session is refused" 0 "$MAIN_RC"
assert_match    "sessions: message for an unknown session" 'no session code-1-1' "$MAIN_ERR"
assert_no_call  "sessions: nothing created for an unknown session" network create
run_main '--resume=../../x' true
assert_ne       "sessions: a bad id is refused"        0 "$MAIN_RC"

exec 9>"$(dirname "$H1")/.$(basename "$H1").lock"; flock -n 9
run_main "--resume=$(basename "$H1")" true
assert_ne       "sessions: a session in use is refused" 0 "$MAIN_RC"
assert_match    "sessions: message for a session in use" 'in use' "$MAIN_ERR"
exec 9>&-

rm -rf "$HBASE"
run_main --resume true
assert_ne       "sessions: --resume without sessions is refused" 0 "$MAIN_RC"
assert_match    "sessions: message without sessions"   'no session to resume' "$MAIN_ERR"

# Capabilities per session: host-side (<base>/.<ID>.caps, never mounted) and
# the union over the sessions that used the HOME. A --resume that gives the
# HOME more than it has had (e.g. a HOME from --net @all resumed with --work
# rw) warns, listing what is added.
rm -rf "$HBASE"
SBX_MODEL_BASE_URL=https://llm.example.net/v1 run_main true; H1="$(home_of)"; ID1="$(basename "$H1")"
CAPS="$(dirname "$H1")/.$ID1.caps"
assert_eq       "caps: a new session records work"     "work overlay" "$(grep -x 'work overlay' "$CAPS" 2>/dev/null)"
assert_eq       "caps: a new session records the network" "net llm.example.net" "$(grep -x 'net llm\.example\.net' "$CAPS" 2>/dev/null)"
run_main --resume true
assert_no_match "caps: resume with the same caps: no warning" 'capabilities' "$MAIN_ERR"
run_main --resume --work rw --net @all,host:9443 true
assert_match    "caps: a widened resume warns"         "warn: --resume: session $ID1 gets capabilities its HOME has not had" "$MAIN_ERR"
assert_match    "caps: the warning lists work"         'capabilities .*work rw' "$MAIN_ERR"
assert_match    "caps: the warning lists @all"         'capabilities .*@all' "$MAIN_ERR"
assert_match    "caps: the warning lists the host port" 'capabilities .*host:9443' "$MAIN_ERR"
assert_eq       "caps: the resume runs anyway"         0 "$MAIN_RC"
run_main --resume --work rw true
assert_no_match "caps: the union is recorded"          'capabilities' "$MAIN_ERR"
run_main --resume --work rw --ro "$HH/lib" true
assert_match    "caps: the warning lists a new --ro"   "capabilities .*ro $HH/lib" "$MAIN_ERR"
assert_eq       "caps: --ro is recorded"               "ro $HH/lib" "$(grep -x "ro $HH/lib" "$CAPS" 2>/dev/null)"
rm -f "$CAPS"
run_main --resume true
assert_match    "caps: a session without a caps file warns" "warn: --resume: session $ID1 has no recorded capabilities" "$MAIN_ERR"
assert_eq       "caps: the caps file is created then"  "work overlay" "$(grep -x 'work overlay' "$CAPS" 2>/dev/null)"
rm -rf "$HBASE"

for _ in 1 2 3; do SBX_KEEP_SESSIONS=2 run_main true; done
assert_eq       "sessions: SBX_KEEP_SESSIONS keeps the newest" 2 "$(find "$HBASE"/proj-* -mindepth 1 -maxdepth 1 -type d | wc -l)"
assert_match    "sessions: the newest is kept"         "$(basename "$(home_of)")" "$(ls "$HBASE"/proj-*)"
rm -rf "$HBASE"

# --------------------------------------------------------- overlay (default)
# /work is an overlay: the workdir on the host is not touched during the
# session, and the agent can write .git (in the overlay). Afterwards a
# networkless helper container builds a patch (lib/overlay-diff.sh); the
# host shows a summary and the apply command.
OVL="$HR/\.sandbox/overlay/code-[0-9]+-[0-9]+"
helper_run() { find_call "$1" run --network none -v '.*:/lower:O'; }
rm -rf "$HR/.sandbox/overlay"
mkdir -p "$HH/proj/.git"
FAKE_PODMAN_PATCH=none run_main true
sandbox_run SR
assert_opt    "overlay: /work as an overlay"       SR -v "$HH/proj:/work:O,upperdir=$OVL/up,workdir=$OVL/wk"
assert_no_opt "overlay: no rw bind of the workdir" SR -v '.*:/work:z'
assert_no_opt "overlay: no .git mount of its own"  SR -v '.*:/work/\.git(:.*)?'
helper_run H
assert_opt    "overlay: helper in the same runtime" H --runtime crun
assert_opt    "overlay: helper without network"    H --network none
assert_opt    "overlay: helper sees lower"         H -v "$HH/proj:/lower:O"
assert_opt    "overlay: helper sees merged"        H -v "$HH/proj:/merged:O,upperdir=$OVL/up,workdir=$OVL/wk"
assert_arg    "overlay: helper hardened (--read-only)" H --read-only
assert_opt    "overlay: helper hardened (--cap-drop ALL)" H --cap-drop ALL
assert_opt    "overlay: helper hardened (no-new-privileges)" H --security-opt no-new-privileges
assert_opt    "overlay: helper runs bash"          H --entrypoint bash
assert_opt    "overlay: helper runs the image's bash -c" H harrbjorn/code:latest -c
assert_eq     "overlay: helper runs lib/overlay-diff.sh" "$(cat "$T_REPO/lib/overlay-diff.sh")" "$(opt_value H -c '.*')"
# FAKE_PODMAN_PATCH=none: no patch — an error, the changes are kept.
assert_ne     "overlay: no patch: exit ≠ 0"        0 "$MAIN_RC"
assert_match  "overlay: no patch: error with the upperdir" "overlay: could not build the patch.*$OVL/up" "$MAIN_ERR"
if compgen -G "$HR/.sandbox/overlay/code-*/up" >/dev/null; then ok "overlay: upperdir kept on failure"; else bad "overlay: upperdir kept on failure" "gone"; fi
rm -rf "$HR/.sandbox/overlay"
# The kept upperdir is the agent's: a .git in it is dealt with too.
FAKE_PODMAN_PATCH=none FAKE_PODMAN_SANDBOX_DO="for d in '$HR'/.sandbox/overlay/code-*/up; do mkdir -p \"\$d/x/.git\"; done" run_main true
assert_match  "overlay: no patch: a .git in the upperdir reported" "warn: git: .*"$'\n'".*$OVL/up/x/\.git" "$MAIN_ERR"
rm -rf "$HR/.sandbox/overlay"

mkdir -p "$T_TMP/pl" "$T_TMP/pm"; echo x > "$T_TMP/pm/.envrc"
bash "$T_REPO/lib/overlay-diff.sh" "$T_TMP/pl" "$T_TMP/pm" "$T_TMP/fake.patch"
FAKE_PODMAN_PATCH="$T_TMP/fake.patch" run_main true
assert_eq     "overlay: exit 0"                    0 "$MAIN_RC"
assert_match  "overlay: report"                    '>> overlay: the workdir was not touched' "$MAIN_ERR"
assert_match  "overlay: sensitive file flagged"    '! \.envrc' "$MAIN_ERR"
assert_match  "overlay: patch saved alongside"     "read: +less -\+R $OVL\.patch" "$MAIN_ERR"
if compgen -G "$HR/.sandbox/overlay/code-*.patch" >/dev/null; then ok "overlay: the patch file exists"; else bad "overlay: the patch file exists" "missing"; fi
assert_call   "overlay: upperdir removed through podman unshare" unshare rm -rf "$OVL"
rm -rf "$HR/.sandbox/overlay"

: > "$T_TMP/empty.patch"
FAKE_PODMAN_PATCH="$T_TMP/empty.patch" run_main true
assert_match  "overlay: no changes"                'overlay: no changes' "$MAIN_ERR"
if compgen -G "$HR/.sandbox/overlay/code-*.patch" >/dev/null; then bad "overlay: no empty patch file" "exists"; else ok "overlay: no empty patch file"; fi

FAKE_PODMAN_SANDBOX_RC=3 FAKE_PODMAN_PATCH="$T_TMP/empty.patch" run_main true
assert_eq     "overlay: the agent's exit status is kept" 3 "$MAIN_RC"
assert_ok     "overlay: a patch is built when the agent fails too" helper_run H

rmdir "$HH/proj/.git"; rm -rf "$HR/.sandbox/overlay"

# ----------------------------------------------- extra CA (--ca-cert / SBX_CA_CERTS)
# For networks with a TLS-inspecting middlebox: the CAs are validated before
# anything is created, reach the sandbox as env (the value outside argv) and
# the image builds as a build secret (never in a layer; the file is removed
# afterwards).
mkca() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$T_TMP/$1.key" -out "$T_TMP/$1.pem" -days 2 -subj "/CN=$1" 2>/dev/null; }
mkca ca1; mkca ca2
CA_ENV="$PLOG.env-SBX_EXTRA_CA_PEM"
ca_count() { grep -c -- '-----BEGIN CERTIFICATE-----' "$CA_ENV" 2>/dev/null; }
FAKE_PODMAN_ENV_KEYS=SBX_EXTRA_CA_PEM run_main --ca-cert "$T_TMP/ca1.pem" true
sandbox_run SR; proxy_run P
assert_eq     "CA: exit 0"                         0 "$MAIN_RC"
assert_opt    "CA: the sandbox gets SBX_EXTRA_CA_PEM by name" SR -e SBX_EXTRA_CA_PEM
assert_fails  "CA: the PEM is not in argv"         any_arg '.*BEGIN CERTIFICATE.*'
assert_match  "CA: the PEM is in podman's environment" '^-----BEGIN CERTIFICATE-----' "$(cat "$CA_ENV" 2>/dev/null)"
assert_eq     "CA: one certificate"                1 "$(ca_count)"
assert_no_arg "CA: the proxy does not get it"      P '.*SBX_EXTRA_CA_PEM.*'

FAKE_PODMAN_ENV_KEYS=SBX_EXTRA_CA_PEM SBX_CA_CERTS="$T_TMP/ca1.pem:$T_TMP/ca2.pem" run_main --ca-cert "$T_TMP/ca2.pem" true
assert_eq     "CA: SBX_CA_CERTS + --ca-cert"       3 "$(ca_count)"

run_main true
sandbox_run SR
assert_no_arg "CA: no CA, no variable"             SR '.*SBX_EXTRA_CA_PEM.*'

echo junk > "$T_TMP/junk.pem"
run_main --ca-cert "$T_TMP/junk.pem" true
assert_ne      "CA: a bad file is refused"         0 "$MAIN_RC"
assert_match   "CA: message"                       'no certificate' "$MAIN_ERR"
assert_no_call "CA: nothing created before the validation" network create

run_main --rebuild --ca-cert "$T_TMP/ca1.pem" true
find_call B build -t 'harrbjorn/code:latest'
assert_opt    "CA: code is built with the secret"  B --secret "id=sbx_ca,src=$HR/\.sandbox/.+"
find_call B build -t 'harrbjorn/sbx-proxy:latest'
assert_opt    "CA: the proxy is built with the secret" B --secret 'id=sbx_ca,src=.+'
assert_eq     "CA: the secret is the CA"           "$(cat "$T_TMP/ca1.pem")" "$(cat "$PLOG.secret-sbx_ca" 2>/dev/null)"
if compgen -G "$HR/.sandbox/build-ca-*" >/dev/null; then bad "CA: the build file is removed" "exists"; else ok "CA: the build file is removed"; fi
run_main --rebuild true
assert_ok     "CA: images are rebuilt"             find_call B build -t 'harrbjorn/code:latest'
assert_fails  "CA: no CA, no secret"               find_call B build --secret '.*'

# ------------------------------- extending the image (SBX_CODE_EXTEND_IMAGE)
# A directory with a Dockerfile (ARG BASE, FROM ${BASE}) built on top of the
# usecase's image and run instead of it. Built every session: the layer
# cache keeps an unchanged layer cheap, and a changed layer or a rebuilt
# base is never stale. The layer is a build input (the host builds it, with
# network), so it may not lie inside the workdir, nor the workdir inside it.
LY="$T_TMP/layer"; mkdir -p "$LY"; printf 'ARG BASE\nFROM ${BASE}\n' > "$LY/Dockerfile"
run_main true
assert_fails  "layer: none without SBX_CODE_EXTEND_IMAGE" find_call B build -t '.*-extended:latest'
SBX_CODE_EXTEND_IMAGE="$LY" run_main true
sandbox_run SR
assert_eq     "layer: exit 0"                      0 "$MAIN_RC"
assert_ok     "layer: built although it exists"    find_call B build -t 'harrbjorn/code-extended:latest'
find_call B build -t 'harrbjorn/code-extended:latest'
assert_opt    "layer: on top of the usecase image" B --build-arg 'BASE=harrbjorn/code:latest'
assert_tail   "layer: from the layer directory"    B "$LY"
assert_fails  "layer: the base is not rebuilt"     find_call B build -t 'harrbjorn/code:latest'
assert_tail   "layer: the sandbox runs the layer"  SR harrbjorn/code-extended:latest true
assert_match  "layer: logged"                      "image=harrbjorn/code-extended:latest" "$MAIN_OUT"
SBX_CODE_EXTEND_IMAGE="$LY" run_main --rebuild --ca-cert "$T_TMP/ca1.pem" true
find_call B build -t 'harrbjorn/code:latest'; base_at=$CALL_AT
find_call B build -t 'harrbjorn/code-extended:latest'
assert_eq     "layer: built after the base"        1 "$(( CALL_AT > base_at ))"
assert_opt    "layer: built with the CA secret"    B --secret 'id=sbx_ca,src=.+'
echo "SBX_CODE_EXTEND_IMAGE=$LY" > "$HR/.env"
run_main true
rm -f "$HR/.env"
assert_ok     "layer: from .env"                   find_call B build -t 'harrbjorn/code-extended:latest'

SBX_CODE_EXTEND_IMAGE="$T_TMP/no-such-layer" run_main true
assert_ne      "layer: missing: refused"           0 "$MAIN_RC"
assert_match   "layer: missing: message"           "SBX_CODE_EXTEND_IMAGE: no Dockerfile in $T_TMP/no-such-layer" "$MAIN_ERR"
assert_no_call "layer: missing: nothing created"   network create
mkdir -p "$HH/proj/layer"; cp "$LY/Dockerfile" "$HH/proj/layer/"
SBX_CODE_EXTEND_IMAGE="$HH/proj/layer" run_main true
assert_ne      "layer: inside the workdir: refused" 0 "$MAIN_RC"
assert_match   "layer: inside the workdir: message" 'SBX_CODE_EXTEND_IMAGE: .* the workdir' "$MAIN_ERR"
assert_no_call "layer: inside the workdir: nothing created" network create
rm -rf "$HH/proj/layer"
mkdir -p "$LY/proj"
SBX_CODE_EXTEND_IMAGE="$LY" run_main -w "$LY/proj" true
assert_ne      "layer: around the workdir: refused" 0 "$MAIN_RC"
assert_match   "layer: around the workdir: message" 'SBX_CODE_EXTEND_IMAGE: .* the workdir' "$MAIN_ERR"
rmdir "$LY/proj"
# The old name (SBX_EXTEND_CODE_IMAGE) is refused, not ignored: the session
# would otherwise quietly run without its layer.
SBX_EXTEND_CODE_IMAGE="$LY" run_main true
assert_ne      "layer: old name: refused"          0 "$MAIN_RC"
assert_match   "layer: old name: the new name"     'SBX_EXTEND_CODE_IMAGE.*SBX_CODE_EXTEND_IMAGE' "$MAIN_ERR"
assert_no_call "layer: old name: nothing created"  network create

FAKE_PODMAN_SANDBOX_RC=4 run_main --work rw true
assert_eq     "no overlay: the exit status is kept" 4 "$MAIN_RC"
assert_fails  "no overlay: no helper"              helper_run H

# ------------------------------------------------- audit log saved escaped
# At session end the proxy's log is saved with control characters escaped
# (\u00XX), as the reaper does (tests/test-reaper.sh).
printf '{"requested_host":"a\xc2\x9bb"}\n' > "$T_TMP/raw.log"
rm -rf "$HR/.sandbox/logs"
FAKE_PODMAN_LOGS="$T_TMP/raw.log" run_main true
saved="$(ls "$HR"/.sandbox/logs/code-*.jsonl 2>/dev/null | head -1)"
assert_match  "audit log: saved at session end"     'code-[0-9]+-[0-9]+\.jsonl$' "$saved"
assert_eq     "audit log: C1 escaped"               '{"requested_host":"a\u009bb"}' "$(cat "$saved" 2>/dev/null)"

# ------------------------------------------------------ after the sandbox
# The terminal is restored right after the sandbox, before harrbjorn writes
# anything else; then a line marks where the sandbox's output ends.
run_main true
sandbox_run SR; at_sandbox="$CALL_AT"
has_call term-restore; at_restore="$CALL_AT"
helper_run H; at_helper="$CALL_AT"
if [[ -n "$at_restore" ]] && (( at_sandbox < at_restore && at_restore < at_helper )); then
  ok "after: terminal restored between the sandbox and the patch helper"
else
  bad "after: terminal restored between the sandbox and the patch helper" \
      "sandbox=$at_sandbox restore=${at_restore:-none} helper=$at_helper"
fi
assert_match  "after: the end of the sandbox is marked" '>> sandbox exited \(status 0\)' "$MAIN_ERR"
assert_match  "after: ... before the report"       'sandbox exited[^\n]*'$'\n''>> session ' "$MAIN_ERR"
FAKE_PODMAN_SANDBOX_RC=3 run_main --work rw true
assert_match  "after: with the sandbox's status"   '>> sandbox exited \(status 3\)' "$MAIN_ERR"

t_summary
