#!/usr/bin/env bash
# lib/sandbox.sh — harrbjorn's shared core: `source lib/sandbox.sh;
# sbx_main "$@"` runs one session (lib/main.sh).
#
# The CLI (harrbjorn) sets the usecase's contract before sourcing:
#   SBX_USECASE   code|pentest (log lines, container and session names)
#   SBX_IMAGE     the image that is built when missing, and run (or, with
#                 SBX_<COMMAND>_EXTEND_IMAGE, a layer on top of it)
#   SBX_CONTEXT   its build context (a directory with a Dockerfile)
#   SBX_COMMAND   its subcommand (code|security), for the help text and
#                 the names of SBX_<COMMAND>_EXTEND_IMAGE and
#                 SBX_<COMMAND>_MODEL_*
#   SBX_EXAMPLES  its examples, for the help text (sbx_usage)
#   SBX_NEW_GIT   warn|rename: what happens after the session to a .git the
#                 agent created in the host's files (sbx_new_git)
# Network and workdir are capabilities from the command line (--net,
# --work), not from the usecase.
#
# A session: rootless Podman, --userns=keep-id, a per-session network
# (podman network --internal) whose only way out is a per-session proxy
# (lib/egress.sh). No sudo: the host's network is never touched (the
# isolation is in the network, not in iptables). The OCI runtime
# (SBX_RUNTIME) is krun by default — a microVM via KVM — and never quietly
# something weaker (sbx_check_runtime).

set -euo pipefail

# A function reads only its arguments, the contract (above), the constants,
# the environment (HOME, PATH) and the session resources the EXIT trap
# releases. Everything else is passed in. A function returns one value or
# list on stdout; one that fills several arrays gets their names as
# arguments (local -n), so the call shows what it fills. sbx_main's phases
# are the exception: they share its locals (lib/main.sh).

# Constants (and the SBX_*_RE patterns and SBX_MODEL_VARS, each next to the
# code that uses it).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # the repo: lib/'s parent
STATE_DIR="$SCRIPT_DIR/.sandbox"
PODMAN="${PODMAN:-podman}"
# The port harrbjorn's own proxy listens on (container side). With -p it is
# the external proxy's port that counts instead, and this one is not used.
PROXY_PORT=3128

# The contract — the CLI sets these; the fallbacks are the code usecase.
SBX_USECASE="${SBX_USECASE:-code}"
SBX_IMAGE="${SBX_IMAGE:-harrbjorn/code:latest}"
SBX_CONTEXT="${SBX_CONTEXT:-code}"
SBX_COMMAND="${SBX_COMMAND:-code}"
SBX_EXAMPLES="${SBX_EXAMPLES:-}"
SBX_NEW_GIT="${SBX_NEW_GIT:-warn}"

# Session resources: globals, because the EXIT trap (sbx_cleanup) runs after
# sbx_main has returned. Who sets each, and what the trap does with it:
NET_NAME=""      # sbx_main — removes the network
SESSION_LOG=""   # sbx_main — where the proxy's audit log is saved
PROXY_NAME=""    # sbx_start_egress — stops it, saves its log to SESSION_LOG, removes it
RELAY_NAME=""    # sbx_start_egress, with -p — stops and removes it
POLICY_DIR=""    # sbx_proxy_config — removes the directory
RESOLV_CONF=""   # sbx_start_proxy — removes the file
SCOPE_FILE=""    # sbx_scope_write (security, always) — removes the file
BUILD_CA=""      # sbx_build_images, with extra CAs — removes the file (cleared after the builds)
OVL_PENDING=""   # sbx_prepare_home, --work overlay; cleared by sbx_overlay_finish — says where the agent's changes are
GIT_PENDING=""   # sbx_prepare_home, --work rw/ro/none; cleared by sbx_finish — says that its new .git entries were not checked

# The modules; each test file covers one (tests/).
source "$SCRIPT_DIR/lib/net.sh"       # --net, set files, the model endpoint, URL helpers
source "$SCRIPT_DIR/lib/scope.sh"     # the agent's read-only scope file (scope.json)
source "$SCRIPT_DIR/lib/session.sh"   # agent HOME, index, lock, prune, capabilities
source "$SCRIPT_DIR/lib/egress.sh"    # proxy, relay, probes, canary
source "$SCRIPT_DIR/lib/workdir.sh"   # guard, mounts, overlay patch, /out
source "$SCRIPT_DIR/lib/runtime.sh"   # runtime, limits, images, extra CAs
source "$SCRIPT_DIR/lib/main.sh"      # sbx_main and its phases

# ------------------------------------------------------------ shared helpers
# _sbx_has X ITEM... — true if X is one of the ITEMs.
_sbx_has() { local x="$1" y; shift; for y in "$@"; do [[ "$y" == "$x" ]] && return 0; done; return 1; }

# _sbx_read0 ARR — read NUL-separated items from stdin into the array ARR.
_sbx_read0() { local -n _r0="$1"; local _x; _r0=(); while IFS= read -r -d '' _x; do _r0+=("$_x"); done; }

# _sbx_under A B — true if path A is B or lies below it.
_sbx_under() { [[ "$2" == / || "$1" == "$2" || "$1" == "$2"/* ]]; }

# ------------------------------------------------------------ cleanup
# sbx_cleanup — the EXIT trap: release the session resources above.
sbx_cleanup() {
  # stop -t 1 instead of rm -f: krun does not report a SIGTERM stop within
  # the default 10s stop timeout, so rm -f would make every session teardown
  # pay ~10s before its own SIGKILL fallback. With -t 1 the SIGKILL fallback
  # is reached in ~1s — and the session is being torn down either way.
  # (For crun the SIGTERM stops the proxy promptly; same fast path.)
  local c
  for c in "$PROXY_NAME" "$RELAY_NAME"; do
    [[ -n "$c" ]] && { $PODMAN stop -t 1 "$c" >/dev/null 2>&1 || true; }
  done

  # Audit log: the proxy's JSON lines (per-request allow/deny decisions,
  # with the reason) are kept at .sandbox/logs/<session>.jsonl for later
  # debugging — captured while the proxy container still exists.
  if [[ -n "$PROXY_NAME" && -n "$SESSION_LOG" ]]; then
    mkdir -p "$(dirname "$SESSION_LOG")" 2>/dev/null || true
    sbx_save_proxy_log "$PROXY_NAME" "$SESSION_LOG"
  fi

  for c in "$PROXY_NAME" "$RELAY_NAME"; do
    [[ -n "$c" ]] && { $PODMAN rm "$c" >/dev/null 2>&1 || true; }
  done
  $PODMAN network rm "$NET_NAME" >/dev/null 2>&1 || true
  rm -f "$RESOLV_CONF" "$SCOPE_FILE"
  [[ -n "$BUILD_CA" ]] && rm -f "$BUILD_CA"
  if [[ -n "$OVL_PENDING" ]]; then
    echo "warn: overlay: the session ended before the patch was built; the agent's changes are in $OVL_PENDING/up (remove with: podman unshare rm -rf $OVL_PENDING)" >&2
  fi
  if [[ -n "$GIT_PENDING" ]]; then
    echo "warn: git: the session ended before the .git entries the agent may have created in $GIT_PENDING were checked; git run there on the host executes their config and hooks" >&2
  fi
  rm -rf "$POLICY_DIR"
}

# sbx_save_proxy_log CONTAINER FILE — the proxy's audit log (podman logs)
# saved as FILE. The host names in it are agent-chosen, so control
# characters (C0 except tab and newline, DEL, C1) are written as \u00XX:
# valid inside a JSON string, and nothing that reads the file gets them raw.
sbx_save_proxy_log() {
  $PODMAN logs "$1" 2>&1 | python3 -I -c '
import re, sys
sys.stdout.buffer.write(re.sub(rb"[\x00-\x08\x0b-\x1f\x7f]|\xc2[\x80-\x9f]",
                               lambda m: b"\\u%04x" % m.group()[-1],
                               sys.stdin.buffer.read()))
' >"$2" || true
}

# Session resource names: sbx-<usecase>-<ts>-<pid> (sandbox), ...-proxy,
# ...-relay (-p) and ...-int (network). The reaper touches nothing else:
# other containers or networks that merely contain "sbx-" are not ours.
SBX_SESSION_CTR_RE='^sbx-[a-z]+-[0-9]+-[0-9]+(-proxy|-relay)?$'
SBX_SESSION_NET_RE='^sbx-[a-z]+-[0-9]+-[0-9]+-int$'

# sbx_reap_orphans — reclaim resources from aborted runs: dead session
# containers and unused session networks. Running containers belong to live
# sessions and are not touched (so a proxy/relay left running by a run killed
# with SIGKILL stays until removed by hand; see README «Removal»).
# A dead proxy's audit log is saved first (the EXIT trap that normally saves
# it never ran), unless that session's log already exists.
sbx_reap_orphans() {
  local c running n log
  for c in $($PODMAN ps -a --filter 'name=^sbx-' --format '{{.Names}}' 2>/dev/null); do
    [[ "$c" =~ $SBX_SESSION_CTR_RE ]] || continue
    running="$($PODMAN inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo false)"
    [[ "$running" == "true" ]] && continue
    if [[ "$c" == *-proxy ]]; then
      log="${c#sbx-}"; log="$STATE_DIR/logs/${log%-proxy}.jsonl"
      if [[ ! -e "$log" ]]; then
        mkdir -p "$STATE_DIR/logs" 2>/dev/null || true
        sbx_save_proxy_log "$c" "$log"
      fi
    fi
    echo ">> cleanup: removing orphan container $c"
    $PODMAN rm -f "$c" >/dev/null 2>&1 || true
  done
  for n in $($PODMAN network ls --format '{{.Name}}' 2>/dev/null); do
    [[ "$n" =~ $SBX_SESSION_NET_RE ]] || continue
    $PODMAN network rm "$n" >/dev/null 2>&1 || true
  done
  # Stale per-session proxy resolv.conf files (crashed/aborted sessions).
  # Age-gated: a session under an hour may still be between writing the
  # file and mounting it; a live older session keeps its mount alive
  # through the underlying inode either way.
  find "$STATE_DIR" -maxdepth 1 -name 'resolv-*.conf' -mmin +60 -delete \
    >/dev/null 2>&1 || true
  find "$STATE_DIR" -maxdepth 1 -name 'scope-*.json' -mmin +60 -delete \
    >/dev/null 2>&1 || true
  # Stale per-session proxy policy dirs, allowlist included (crashed sessions).
  find "$STATE_DIR" -maxdepth 1 -type d -name 'proxy-*' -mmin +60 \
    -exec rm -rf -- {} + >/dev/null 2>&1 || true
}
