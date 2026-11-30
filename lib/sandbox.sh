#!/usr/bin/env bash
# lib/sandbox.sh — harrbjorn-sandboxens felles kjerne.
#
# Kjent av wrappers (run-code.sh, run-pentest.sh) som setter usecase-kontrakt
# før de kjører `source lib/sandbox.sh; sbx_main "$@"`:
#   SBX_USECASE            code|pentest (logglinjer + container-navn)
#   SBX_IMAGE              bildet som bygges ved behov og kjøres
#   SBX_CONTEXT            build-kontekst (direktori med Dockerfile)
# Nett og workdir er capabilities fra kommandolinja (--net, --work), ikke
# fra usecasen: uten --net er bare modellendepunktet åpent, og åpen utgang
# er --net @all, aldri en env-innstilling (SBX_OPEN_NETWORK ignoreres).
# Wrapperen definerer i tillegg sbx_usage() som skriver sin egen hjelpetekst
# og avslutter med gitt exit-kode.
#
# Runtime: rootless Podman, --userns=keep-id, per-sesjon nett (podman network
# --internal) med per-sesjon proxy som eneste utgang. Med -p er nettet
# fortsatt --internal, og en relay til den eksterne proxyen (+ modellport og
# hostporter) er eneste utgang; den eksterne proxyen har per-sesjon-proxyen
# som upstream, så allowlisten gjelder også da (fail-closed: ingen fallback
# hvis proxyen ikke svarer eller ikke sender videre). Ingen sudo: hosten berøres aldri
# (nattverks-isolasjon kjører i nettverket, ikke i iptables).
#
# OCI-runtime (SBX_RUNTIME): krun (microVM via KVM, default), runsc (gVisor)
# eller crun (eksplisitt valgt — aldri stille fallback). Wrapperen feiler
# hvis valgt runtime (eller /dev/kvm for krun) mangler.

set -euo pipefail

# A function reads only its arguments, the contract (SBX_USECASE, SBX_IMAGE,
# SBX_CONTEXT), the constants below, the environment (HOME, PATH) and the
# session resources the EXIT trap releases. Everything else is passed in.
# A function returns one value or list on stdout; one that fills several
# arrays gets their names as arguments (local -n), so the call shows what
# it fills.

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

# Session resources: globals, because the EXIT trap (sbx_cleanup) runs after
# sbx_main has returned. Who sets each, and what the trap does with it:
NET_NAME=""      # sbx_main — removes the network
PROXY_NAME=""    # sbx_main — stops it, saves its log to SESSION_LOG, removes it
SESSION_LOG=""   # sbx_main — where the proxy's audit log is saved
RELAY_NAME=""    # sbx_main, with -p — stops and removes it
POLICY_DIR=""    # sbx_proxy_config — removes the directory
RESOLV_CONF=""   # sbx_start_proxy — removes the file
BUILD_CA=""      # sbx_main, with extra CAs — removes the file (cleared after the builds)
OVL_PENDING=""   # sbx_main, --work overlay; cleared by sbx_overlay_finish — says where the agent's changes are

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
    $PODMAN logs "$PROXY_NAME" >"$SESSION_LOG" 2>&1 || true
  fi

  for c in "$PROXY_NAME" "$RELAY_NAME"; do
    [[ -n "$c" ]] && { $PODMAN rm "$c" >/dev/null 2>&1 || true; }
  done
  $PODMAN network rm "$NET_NAME" >/dev/null 2>&1 || true
  rm -f "$RESOLV_CONF"
  [[ -n "$BUILD_CA" ]] && rm -f "$BUILD_CA"
  if [[ -n "$OVL_PENDING" ]]; then
    echo "warn: overlay: the session ended before the patch was built; the agent's changes are in $OVL_PENDING/up (remove with: podman unshare rm -rf $OVL_PENDING)" >&2
  fi
  rm -rf "$POLICY_DIR"
}

# Session resource names: sbx-<usecase>-<ts>-<pid> (sandbox),
# ...-proxy (proxy), ...-relay (relay, -p) and ...-int (network). The reaper touches nothing else —
# other containers or networks that merely contain "sbx-" are not ours.
SBX_SESSION_CTR_RE='^sbx-[a-z]+-[0-9]+-[0-9]+(-proxy|-relay)?$'
SBX_SESSION_NET_RE='^sbx-[a-z]+-[0-9]+-[0-9]+-int$'

# Reclaim resources from aborted runs: dead session containers and unused
# session networks. Running containers belong to live sessions — untouched
# (so a proxy/relay left running by a wrapper killed with SIGKILL stays until
# removed by hand; see README «Removal»).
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
        $PODMAN logs "$c" >"$log" 2>&1 || true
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
  find "$STATE_DIR" -maxdepth 1 \
    \( -name 'resolv-*.conf' -o -name 'allowlist-*.txt' \) -mmin +60 -delete \
    >/dev/null 2>&1 || true
  # Stale per-session proxy policy dirs (crashed sessions).
  find "$STATE_DIR" -maxdepth 1 -type d -name 'proxy-*' -mmin +60 \
    -exec rm -rf -- {} + >/dev/null 2>&1 || true
}

image_exists() { $PODMAN image inspect "$1" >/dev/null 2>&1; }

# sbx_build_image IMAGE CONTEXT REBUILD [CA_FILE] — build IMAGE from the
# build context CONTEXT (a directory in the repo) when it is missing, or
# always with REBUILD=1. CA_FILE (extra CAs) reaches the build as the build
# secret sbx_ca (RUN --mount=type=secret in the Dockerfiles' HTTPS steps):
# trusted for the fetches only, never written to a layer.
sbx_build_image() {
  local img="$1" ctx="$2" rebuild="$3" ca="${4:-}" secret=()
  [[ -n "$ca" ]] && secret=(--secret "id=sbx_ca,src=$ca")
  if [[ "$rebuild" -eq 1 ]] || ! image_exists "$img"; then
    echo ">> building $img"
    $PODMAN build ${secret[@]+"${secret[@]}"} -t "$img" "$SCRIPT_DIR/$ctx"
  fi
}

# ------------------------------------------------------------ model (pi)
# The model comes from env/.env, never from the repo (it is public):
# SBX_MODEL_BASE_URL (OpenAI-compatible, e.g. vLLM's .../v1), SBX_MODEL,
# SBX_MODEL_API_KEY and optional SBX_MODEL_CONTEXT_WINDOW /
# SBX_MODEL_MAX_TOKENS. sbx-init.sh writes pi's models.json from them.
SBX_MODEL_VARS=(SBX_MODEL SBX_MODEL_API_KEY SBX_MODEL_CONTEXT_WINDOW SBX_MODEL_MAX_TOKENS)

# sbx_model_url URL — URL as the sandbox sees it: a loopback http URL is
# pointed at the host via host.containers.internal (pasta's host address).
sbx_model_url() {
  case "$1" in
    http://localhost:*) echo "http://host.containers.internal:${1#http://localhost:}" ;;
    http://127.0.0.1:*) echo "http://host.containers.internal:${1#http://127.0.0.1:}" ;;
    *) echo "$1" ;;
  esac
}

# sbx_trusted_model_port URL — print URL's port when URL points at the host
# (host.containers.internal with an explicit port, path allowed); nothing
# otherwise. Only then is the port a trusted host port for the proxy.
sbx_trusted_model_port() {
  local hostport port
  [[ "$1" == *://* ]] || return 0
  hostport="${1#*://}"; hostport="${hostport%%/*}"
  [[ "$hostport" =~ ^host\.containers\.internal:([0-9]{1,5})$ ]] || return 0
  port=$((10#${BASH_REMATCH[1]}))
  if (( port >= 1 && port <= 65535 )); then echo "$port"; fi
  return 0
}

# ------------------------------------------------------------ workdir guard
# _sbx_under A B — true if path A is B or lies below it.
_sbx_under() { [[ "$2" == / || "$1" == "$2" || "$1" == "$2"/* ]]; }

# sbx_check_workdir WORKDIR HOME_DIR REPO_DIR — refuse a workdir that would
# give the sandbox (read or, with --work rw, write) access to something the
# host runs or trusts: /, $HOME or a parent of it, the harrbjorn repo (lib/,
# .env with the model key, .sandbox/ with other sessions' HOMEs and audit
# logs) or anything above or inside it. Compared on physical paths.
sbx_check_workdir() {
  local wd home repo
  wd="$(realpath -m -- "$1")"
  home="$(realpath -m -- "$2")"
  repo="$(realpath -m -- "$3")"
  local why=""
  if [[ "$wd" == / ]]; then
    why="it is the filesystem root"
  elif _sbx_under "$home" "$wd"; then
    why="it is \$HOME or a parent of it ($home)"
  elif _sbx_under "$repo" "$wd"; then
    why="it contains the harrbjorn repo ($repo)"
  elif _sbx_under "$wd" "$repo"; then
    why="it is inside the harrbjorn repo ($repo)"
  fi
  if [[ -n "$why" ]]; then
    echo "error: refusing workdir $1: $why. The workdir is the sandbox's view of the host (and writable with --work rw); pick a project directory instead." >&2
    return 1
  fi
}

# ------------------------------------------------------------ agent HOME
# sbx_agent_home STATE_DIR USECASE WORKDIR_ABS — print the persistent agent
# HOME for usecase + workdir. Flat: always directly under
# agent-home/<usecase>/, keyed <basename>-<sha256(workdir)[:16]>. A workdir
# and its subdirectories therefore never get nested HOMEs: each session has
# rw on its own HOME and must not be able to reach (or plant links in)
# another session's.
sbx_agent_home() {
  local state="$1" usecase="$2" wd="$3" base hash
  base="$(basename -- "$wd")"
  [[ "$wd" == / ]] && base=root
  base="${base//[^A-Za-z0-9._-]/_}"
  hash="$(printf '%s' "$wd" | sha256sum)"
  printf '%s/agent-home/%s/%s-%s\n' "$state" "$usecase" "$base" "${hash:0:16}"
}

# sbx_check_agent_home STATE_DIR AGENT_HOME — refuse when AGENT_HOME, or any
# path component between it and STATE_DIR, is a symlink. Host-side mkdir/
# chmod and podman's bind mount all follow links, so a link here would
# redirect them to wherever it points.
sbx_check_agent_home() {
  local state="$1" p="$2"
  while [[ "$p" == "$state"/* ]]; do
    if [[ -L "$p" ]]; then
      echo "error: agent HOME path component '$p' is a symlink; refusing to use it." >&2
      return 1
    fi
    p="$(dirname -- "$p")"
  done
}

# ------------------------------------------------- sessions (one HOME each)
# <base> = sbx_agent_home (per usecase + workdir). Every session has its own
# HOME <base>/<ID> (ID = run id of the session that created it): a new
# session starts from the image alone, untouched by earlier ones, and
# --resume reuses one explicitly. Host-side metadata next to the HOMEs —
# <base> itself is never mounted, so the agent cannot touch it:
# <base>/.index ("ID EPOCH" lines, most recently used last),
# <base>/.<ID>.lock (flock held by the run that uses the session) and
# <base>/.<ID>.caps (the capabilities the HOME has had, see below).
# The metadata never writes through a link: locks are opened for append
# (no truncation, nothing written), the index is replaced via a fresh
# mktemp file + rename, and only well-formed index lines survive.
SBX_SESSION_ID_RE='^[a-z]+-[0-9]+-[0-9]+$'

# sbx_session_index_rewrite BASE DROP_ID [ADD_ID EPOCH] — rewrite the index
# keeping valid lines except DROP_ID, optionally appending ADD_ID.
sbx_session_index_rewrite() {
  local base="$1" drop="$2" add="${3:-}" now="${4:-}" tmp
  (
    flock 8
    tmp="$(mktemp "$base/.index.XXXXXX")" || exit 1
    {
      awk -v id="$drop" '$1 ~ /^[a-z]+-[0-9]+-[0-9]+$/ && $2 ~ /^[0-9]+$/ && NF == 2 && $1 != id' \
        "$base/.index" 2>/dev/null || true
      [[ -n "$add" ]] && echo "$add $now"
    } > "$tmp"
    mv -f "$tmp" "$base/.index"
  ) 8>>"$base/.index.lock"
}

# sbx_session_touch BASE ID [EPOCH] — record ID as most recently used.
sbx_session_touch() { sbx_session_index_rewrite "$1" "$2" "$2" "${3:-$(date +%s)}"; }

# sbx_session_forget BASE ID — drop ID from the index.
sbx_session_forget() { sbx_session_index_rewrite "$1" "$2"; }

# sbx_session_ids BASE — sessions whose HOME exists, most recently used last.
sbx_session_ids() {
  local base="$1" id rest
  [[ -f "$base/.index" ]] || return 0
  while read -r id rest; do
    if [[ "$id" =~ $SBX_SESSION_ID_RE && -d "$base/$id" && ! -L "$base/$id" ]]; then echo "$id"; fi
  done < "$base/.index"
}

# sbx_session_latest BASE — the most recently used session; fails if none.
sbx_session_latest() {
  local id
  id="$(sbx_session_ids "$1" | tail -1)"
  [[ -n "$id" ]] && echo "$id"
}

# sbx_session_list BASE — "ID<TAB>last used<TAB>size", most recent first.
sbx_session_list() {
  local base="$1" id rest
  [[ -f "$base/.index" ]] || return 0
  tac "$base/.index" | while read -r id rest; do
    [[ "$id" =~ $SBX_SESSION_ID_RE && -d "$base/$id" && ! -L "$base/$id" ]] || continue
    printf '%s\t%s\t%s\n' "$id" "$(date -d "@$rest" '+%Y-%m-%d %H:%M' 2>/dev/null)" \
      "$(du -sh "$base/$id" 2>/dev/null | cut -f1)"
  done
}

# sbx_session_lock BASE ID — take the session's lock for this process (held
# until it exits); fails when another run holds it.
sbx_session_lock() {
  local fd
  exec {fd}>>"$1/.$2.lock" || return 1
  if ! flock -n "$fd"; then
    exec {fd}>&-
    echo "error: session $2 is in use by another harrbjorn run." >&2
    return 1
  fi
}

# sbx_session_prune BASE KEEP — remove the HOMEs of all but the KEEP most
# recently used sessions. A session in use (lock held) is kept. rm does not
# follow links inside a HOME; read-only directories the agent left are made
# writable first, and files owned by a subuid go through podman unshare.
sbx_session_prune() {
  local base="$1" keep="$2" ids=() i id
  # Compact first: drop index entries whose HOME vanished.
  mapfile -t ids < <(awk '{print $1}' "$base/.index" 2>/dev/null)
  for id in ${ids[@]+"${ids[@]}"}; do
    [[ "$id" =~ $SBX_SESSION_ID_RE && -d "$base/$id" && ! -L "$base/$id" ]] || sbx_session_forget "$base" "$id"
  done
  mapfile -t ids < <(sbx_session_ids "$base")
  for (( i = 0; i < ${#ids[@]} - keep; i++ )); do
    id="${ids[i]}"
    {
      flock -n 9 || continue
      echo ">> sessions: removing $id (SBX_KEEP_SESSIONS=$keep)" >&2
      rm -rf -- "${base:?}/$id" 2>/dev/null \
        || { chmod -R u+rwX -- "$base/$id" 2>/dev/null; rm -rf -- "${base:?}/$id" 2>/dev/null; } \
        || ${PODMAN:-podman} unshare rm -rf -- "$base/$id" \
        || echo "warn: sessions: could not remove $base/$id" >&2
      [[ -e "$base/$id" ]] || { sbx_session_forget "$base" "$id"; rm -f "$base/.$id.lock" "$base/.$id.caps"; }
    } 9>>"$base/.$id.lock"
  done
}

# ------------------------------------------- session capabilities (.caps)
# A HOME carries whatever its sessions left in it — also what a target
# planted (prompt injection, hooks, tools). <base>/.<ID>.caps records the
# union of the capabilities the HOME has had, one per line:
#   work MODE     --work mode
#   open          --net @all
#   host PORT     trusted host port (model server, host:PORT)
#   net ENTRY     allowlist entry (--net, model endpoint)
# A --resume that gives the HOME more than that is warned about
# (sbx_caps_widened), not refused. Written like the index: a fresh mktemp
# file renamed into place, never through a link; only well-formed lines
# are read back.
SBX_CAPS_LINE_RE='^(work (none|ro|overlay|rw|rw\+git)|open|host [0-9]{1,5}|net [^[:space:]]+)$'

# sbx_caps_lines WORK OPEN TRUSTED_CSV [ENTRY...] — the session's
# capabilities as sorted .caps lines.
sbx_caps_lines() {
  local work="$1" open="$2" trusted="$3" t e; shift 3
  {
    echo "work $work"
    if (( open )); then echo open; fi
    IFS=',' read -r -a t <<< "$trusted"
    for e in ${t[@]+"${t[@]}"}; do [[ -n "$e" ]] && echo "host ${e##*:}"; done
    for e in "$@"; do echo "net $e"; done
  } | LC_ALL=C sort -u
}

# sbx_session_caps_load BASE ID — print the recorded capabilities; fails
# when the session has none recorded.
sbx_session_caps_load() {
  [[ -f "$1/.$2.caps" && ! -L "$1/.$2.caps" ]] || return 1
  grep -E "$SBX_CAPS_LINE_RE" "$1/.$2.caps" || true
}

# sbx_session_caps_save BASE ID LINES — record LINES in union with what is
# recorded already.
sbx_session_caps_save() {
  local base="$1" id="$2" tmp
  tmp="$(mktemp "$base/.$id.caps.XXXXXX")" || return 1
  { sbx_session_caps_load "$base" "$id" || true; printf '%s\n' "$3"; } \
    | grep -E "$SBX_CAPS_LINE_RE" | LC_ALL=C sort -u > "$tmp"
  mv -f "$tmp" "$base/.$id.caps"
}

# sbx_caps_widened OLD NEW — print what NEW (.caps lines) adds to OLD, one
# per line: a --work mode above every recorded one (none < ro < overlay <
# rw < rw+git), @all, host:PORT and entries not recorded. After @all every
# entry and host port is already covered (@all reaches everything).
_sbx_work_rank() { case "$1" in none) echo 0 ;; ro) echo 1 ;; overlay) echo 2 ;; rw) echo 3 ;; rw+git) echo 4 ;; esac; }
sbx_caps_widened() {
  local old="$1" new="$2" line max=-1 r
  while IFS= read -r line; do
    [[ "$line" == "work "* ]] || continue
    r="$(_sbx_work_rank "${line#work }")"; (( r > max )) && max="$r"
  done <<< "$old"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    grep -qxF -- "$line" <<< "$old" && continue
    case "$line" in
      "work "*) (( $(_sbx_work_rank "${line#work }") > max )) && echo "$line" ;;
      open) echo "@all" ;;
      "host "*|"net "*)
        grep -qxF open <<< "$old" && continue   # @all reaches everything
        if [[ "$line" == "host "* ]]; then echo "host:${line#host }"; else echo "${line#net }"; fi ;;
    esac
  done <<< "$new"
  return 0
}

# sbx_uplink_dns — the host's upstream DNS servers, one per line, in system
# order. The proxy needs these as its only nameservers (not the loopback
# stubs in /etc/resolv.conf, not the internal net's aardvark). Stub/loopback
# addresses are filtered at every layer.
#
# Every host-side python3 runs with -I (isolated): sbx_main runs from the
# user's cwd, normally the workdir, and python3 would otherwise import from
# it before the stdlib — a json.py the agent left there would run on the
# host. -I also ignores PYTHON* and the user site.
sbx_uplink_dns() {
  local json
  if command -v python3 >/dev/null 2>&1; then
    json="$(timeout 5 resolvectl status --json=short 2>/dev/null)" || true
    printf '%s' "$json" | python3 -I "$SCRIPT_DIR/lib/uplink-dns.py" 2>/dev/null && return 0
  fi
  # Fallbacks: human-readable resolvectl, then plain /etc/resolv.conf.
  local out
  out="$(resolvectl status 2>/dev/null \
    | sed -n 's/^[[:space:]]*DNS Servers:[[:space:]]*//p')"
  if [[ -n "$out" ]]; then
    echo "$out" | tr ' ' '\n' | grep -vE '^(127\.|::1$)' && return 0
  fi
  out="$(sed -n 's/^[[:space:]]*nameserver[[:space:]]*//p' /etc/resolv.conf 2>/dev/null)"
  if [[ -n "$out" ]]; then
    echo "$out" | tr ' ' '\n' | grep -vE '^(127\.|::1$)' && return 0
  fi
  return 1
}

# ------------------------------------------------------------ network (--net)
# --net LIST (repeatable, comma-separated) is the session's network
# capability. Without it only the model endpoint is open (added in sbx_main
# from the model config). Items:
#   host, *.domain, IP, IP:port, [IPv6]:port — allowlist entries (format:
#     README «Network»; validated by sbx_write_proxy_policy)
#   host:PORT — a host port, reached via host.containers.internal
#   @name     — a set: ~/.config/harrbjorn/net/<name>, else net/<name> here
#   @path     — a set from a file (the item contains '/')
#   @all      — open egress; combines only with host:PORT
# A set file holds the same items, any number per line ('#' comments),
# except @all and @path, so what is opened beyond named sets shows on the
# command line. No set file may lie inside the workdir: the agent writes
# there and could widen the next session. Widening is command-line only,
# never env/.env.
SBX_NET_NAME_RE='^[A-Za-z0-9_][A-Za-z0-9._-]*$'

_sbx_has() { local x="$1" y; shift; for y in "$@"; do [[ "$y" == "$x" ]] && return 0; done; return 1; }

# sbx_resolve_net WORKDIR ENTRIES PORTS OPEN SETS ITEM... — resolve the
# --net ITEMs into the caller's variables named ENTRIES (array: allowlist
# entries), PORTS (array: host ports), OPEN (1 with @all, else 0) and SETS
# (array: "@set (file)" for each set read). Fails with a message on a bad
# item.
sbx_resolve_net() {
  local -n _rn_entries="$2" _rn_ports="$3" _rn_open="$4" _rn_sets="$5"
  local wd i from where p f real line other=0 seen=()
  local todo=() todo_from=() add=() add_from=()
  wd="$(realpath -m -- "$1")"; shift 5
  _rn_entries=() _rn_ports=() _rn_open=0 _rn_sets=()
  # Work list, next item first: the command line's items, and a set file's
  # items in the set's place. todo_from is the set file each item came from
  # ("" for the command line).
  for i in "$@"; do
    while IFS= read -r p; do todo+=("$p"); todo_from+=(""); done < <(_sbx_net_split "$i")
  done
  while (( ${#todo[@]} )); do
    i="${todo[0]}" from="${todo_from[0]}"
    todo=("${todo[@]:1}") todo_from=("${todo_from[@]:1}")
    where="--net"
    [[ -n "$from" ]] && where="--net: $from"
    f=""
    case "$i" in
      @all)
        if [[ -n "$from" ]]; then echo "error: $where: @all is allowed on the command line only." >&2; return 1; fi
        _rn_open=1 ;;
      @*/*)
        if [[ -n "$from" ]]; then echo "error: $where: a set file can include named sets only ($i)." >&2; return 1; fi
        f="${i#@}" ;;
      @*)
        if [[ ! "${i#@}" =~ $SBX_NET_NAME_RE ]]; then echo "error: $where: bad set name '$i'." >&2; return 1; fi
        f="$HOME/.config/harrbjorn/net/${i#@}"
        [[ -f "$f" ]] || f="$SCRIPT_DIR/net/${i#@}"
        if [[ ! -f "$f" ]]; then
          echo "error: $where: unknown set $i (neither ~/.config/harrbjorn/net/${i#@} nor $SCRIPT_DIR/net/${i#@})." >&2
          return 1
        fi ;;
      host:*)
        p="${i#host:}"
        if [[ ! "$p" =~ ^[0-9]{1,5}$ ]] || ! (( 10#$p >= 1 && 10#$p <= 65535 )); then
          echo "error: $where: bad host port '$i' (need host:PORT, 1-65535)." >&2; return 1
        fi
        p=$((10#$p))
        _sbx_has "$p" ${_rn_ports[@]+"${_rn_ports[@]}"} || _rn_ports+=("$p") ;;
      '*')
        echo "error: $where: '*' is not an entry; open egress is --net @all." >&2; return 1 ;;
      *)
        other=1
        _sbx_has "$i" ${_rn_entries[@]+"${_rn_entries[@]}"} || _rn_entries+=("$i") ;;
    esac
    [[ -n "$f" ]] || continue
    # A set file: each line a list. Refused inside the workdir; a file read
    # already is skipped (a set included twice, include cycles).
    if [[ ! -f "$f" || ! -r "$f" ]]; then
      echo "error: --net $i: not a readable file: $f" >&2; return 1
    fi
    real="$(realpath -- "$f")"
    if _sbx_under "$real" "$wd"; then
      echo "error: --net $i: $f lies inside the workdir ($wd), where the agent writes; keep set files outside it." >&2
      return 1
    fi
    _sbx_has "$real" ${seen[@]+"${seen[@]}"} && continue
    seen+=("$real")
    _rn_sets+=("$i (${f#"$SCRIPT_DIR/"})")
    add=() add_from=()
    while IFS= read -r line || [[ -n "$line" ]]; do
      while IFS= read -r p; do add+=("$p"); add_from+=("$f"); done < <(_sbx_net_split "${line%%#*}")
    done < "$f"
    todo=(${add[@]+"${add[@]}"} ${todo[@]+"${todo[@]}"})
    todo_from=(${add_from[@]+"${add_from[@]}"} ${todo_from[@]+"${todo_from[@]}"})
  done
  if (( _rn_open && other )); then
    echo "error: --net @all opens every public destination; it combines only with host:PORT." >&2
    return 1
  fi
}

# _sbx_net_split LIST — the items of the comma-separated LIST, one per line,
# trimmed; empty items are dropped.
_sbx_net_split() {
  local items=() i
  IFS=',' read -r -a items <<< "$1"
  for i in ${items[@]+"${items[@]}"}; do
    i="${i#"${i%%[![:space:]]*}"}"; i="${i%"${i##*[![:space:]]}"}"
    if [[ -n "$i" ]]; then printf '%s\n' "$i"; fi
  done
}

# sbx_url_host URL — the allowlist entry for a remote model base URL: its
# host, lowercased, userinfo dropped. An IP literal keeps an explicit port
# (port-scoped for private IPs); a name does not (no port dimension).
sbx_url_host() {
  [[ "$1" == *://* ]] || return 0
  local hp="${1#*://}"
  hp="${hp%%[/?#]*}"; hp="${hp##*@}"; hp="${hp,,}"
  if [[ "$hp" =~ ^\[(.*)\]$ ]]; then echo "${BASH_REMATCH[1]}"
  elif [[ "$hp" =~ ^\[.*\]:[0-9]+$ || "$hp" =~ ^[0-9.]+(:[0-9]+)?$ ]]; then echo "$hp"
  else echo "${hp%:*}"; fi
}

# sbx_url_port URL — URL's explicit port, else its scheme's (https 443,
# http 80).
sbx_url_port() {
  local hp="${1#*://}"
  hp="${hp%%[/?#]*}"; hp="${hp##*@}"
  if [[ "$hp" =~ :([0-9]+)$ ]]; then echo "${BASH_REMATCH[1]}"
  elif [[ "$1" == https://* ]]; then echo 443
  else echo 80; fi
}

# _sbx_resolve NAME — the addresses NAME resolves to on the host, one per
# line (nothing if it does not resolve).
_sbx_resolve() { getent ahosts "$1" 2>/dev/null | awk '!seen[$1]++ { print $1 }'; }

# sbx_private_addrs NAME — the private addresses NAME resolves to
# (lib/policy.py, PRIVATE_NETS). Smokescreen's IP filter denies those
# whatever the ACL says, so a model server on an internal name needs them as
# port-scoped exceptions.
sbx_private_addrs() {
  _sbx_resolve "$1" | python3 -I "$SCRIPT_DIR/lib/policy.py" private
}

# ------------------------------------------------------------ proxy policy
# sbx_write_proxy_policy OUTDIR ALLOWLIST OPEN TRUSTED PORT — Smokescreen's
# per-session config (proxy.yaml + acl.yaml) in OUTDIR, from the allowlist
# file ALLOWLIST, the egress mode OPEN (1 for @all), the trusted host ports
# TRUSTED (comma-separated host.containers.internal:PORT) and the proxy's
# PORT. The semantics are in lib/policy.py.
sbx_write_proxy_policy() {
  command -v python3 >/dev/null 2>&1 \
    || { echo "error: python3 not found; cannot generate the proxy policy." >&2; return 1; }
  python3 -I "$SCRIPT_DIR/lib/policy.py" write "$@"
}

# ------------------------------------------------------------ probes
# sbx_tcp_probe HOST PORT — true if something accepts a TCP connection at
# HOST:PORT within 5s, checked from the host (HOST may be an IPv6 literal).
# Arguments are passed as data, never spliced into the bash -c string.
sbx_tcp_probe() {
  local h="$1"
  [[ "$h" == *:* ]] && h="[$h]"
  timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$h" "$2" 2>/dev/null
}

# sbx_http_probe URL — true if something answers HTTP at URL within 2s,
# checked from the host (any status counts; no proxy from the env).
sbx_http_probe() { curl -s -o /dev/null --max-time 2 --noproxy '*' "$1" 2>/dev/null; }

# sbx_burp_chained PROXY EXTERNAL — true if the external forward proxy at
# EXTERNAL (host:port, as the host reaches it) sends requests on to
# harrbjorn's proxy container PROXY: a request for a random canary name is
# sent through EXTERNAL from the host and must show up in PROXY's decision
# log (allowed or denied — only that it got there). The name is never
# resolvable, so an external proxy that connects directly gets nowhere.
sbx_burp_chained() {
  local proxy="$1" ext="$2" canary _
  canary="sbx-canary-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n').invalid"
  curl -s -o /dev/null --max-time 15 --noproxy '' -x "http://$ext" "http://$canary/" 2>/dev/null || true
  for _ in $(seq 1 20); do   # the log may lag behind the decision
    $PODMAN logs "$proxy" 2>&1 | grep -qF "\"requested_host\":\"$canary" && return 0
    sleep 0.5
  done
  return 1
}

# sbx_wait_tcp RUNTIME NET IP PORT... — wait (up to 90s) until every PORT
# answers on IP, probed from a throwaway container on NET: the exact path a sandboxed
# request takes, so "answered" means "will serve". The alternatives are
# ruled out: krun (microVM) has no `podman exec`; krun's log channel is too
# flaky to poll for a startup line; and the host cannot reach a krun
# container on any network (pasta only bridges container->host). The
# helper reuses $SBX_IMAGE (already built) with the entrypoint overridden,
# so sbx-init.sh never runs. It runs under the session's RUNTIME, so under
# krun the raw-socket probe happens inside a guest, not on the host kernel.
sbx_wait_tcp() {
  local runtime="$1" net="$2" ip="$3"; shift 3
  [[ -n "$ip" ]] || return 1
  $PODMAN run --rm --runtime "$runtime" --network "$net" \
    --read-only --tmpfs /tmp \
    --cap-drop ALL --security-opt no-new-privileges \
    --entrypoint bash \
    "$SBX_IMAGE" \
    -c 'ip="$1"; shift
        for p in "$@"; do
          for _ in $(seq 1 180); do (exec 3<>"/dev/tcp/$ip/$p") 2>/dev/null && continue 2; sleep 0.5; done
          echo "never answered on $ip:$p"; exit 1
        done' _ "$ip" "$@"
}

# sbx_nofile_limit HARD — nofile limit for the session containers: 65536,
# capped at the host's hard limit HARD (`ulimit -Hn`). Rootless podman
# cannot raise it, and setrlimit then fails at container start (krun and
# crun alike).
sbx_nofile_limit() {
  if [[ "$1" == unlimited ]] || (( $1 > 65536 )); then echo 65536; else echo "$1"; fi
}

# -------------------------------------------------- extra CAs (--ca-cert)
# sbx_ca_pem FILE... — print every certificate in FILEs as PEM blocks: PEM
# files (one certificate or a bundle, text around them is dropped) or a
# single DER certificate. Fails with a message on an unreadable file or one
# without a certificate. For networks whose TLS-inspecting middlebox
# re-signs HTTPS with its own CA.
sbx_ca_pem() {
  local f out
  for f in "$@"; do
    if [[ ! -f "$f" || ! -r "$f" ]]; then
      echo "error: --ca-cert/SBX_CA_CERTS: not readable: $f" >&2
      return 1
    fi
    out="$(openssl crl2pkcs7 -nocrl -certfile "$f" 2>/dev/null | openssl pkcs7 -print_certs 2>/dev/null \
           | sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p')"
    [[ -n "$out" ]] || out="$(openssl x509 -inform DER -in "$f" -outform PEM 2>/dev/null)"
    if [[ -z "$out" ]]; then
      echo "error: --ca-cert/SBX_CA_CERTS: no certificate in $f (PEM or DER expected)" >&2
      return 1
    fi
    printf '%s\n' "$out"
  done
}

# ------------------------------------------------- overlay (--work overlay)
# Paths whose content the host runs or loads without asking: direnv, make/
# just, npm, python build/test hooks, gradle/maven/cargo build scripts,
# version managers, pre-commit/husky, IDE and CI config, agent config. A
# review aid, not a guarantee.
SBX_OVERLAY_SENSITIVE_RE='(^|/)(\.envrc|\.env|[Mm]akefile|GNUmakefile|[Jj]ustfile|package\.json|\.npmrc|\.yarnrc(\.yml)?|setup\.py|conftest\.py|pyproject\.toml|\.pre-commit-config\.yaml|\.gitattributes|\.gitmodules|gradlew|mvnw|build\.gradle(\.kts)?|settings\.gradle(\.kts)?|pom\.xml|build\.rs|\.?mise\.toml|\.tool-versions|CLAUDE\.md|AGENTS\.md|\.gitlab-ci\.yml)$|(^|/)(\.vscode|\.idea|\.claude|\.pi|\.github|\.husky|\.devcontainer|\.cargo|\.mvn|\.direnv)/'

# sbx_overlay_report PATCH WORKDIR — host-side summary of an overlay
# patch: diffstat, paths to review before applying (sensitive names,
# executables, symlinks) and the apply command. Only parses the patch,
# and from / (PATCH must be absolute): run from the workdir, git would load
# its repo config, which the agent may control (see --work rw), and with a
# TTY on stdout start its pager.
sbx_overlay_report() {
  local patch="$1" wd="$2" rec line p flagged=()
  # Paths are agent-chosen: control characters (terminal escapes that could
  # hide a flagged line) are shown as '?'.
  while IFS= read -r -d '' rec; do
    p="${rec#*$'\t'*$'\t'}"
    [[ "$p" =~ $SBX_OVERLAY_SENSITIVE_RE ]] && flagged+=("${p//[[:cntrl:]]/?}")
  done < <(git -C / apply --numstat -z "$patch")
  while IFS= read -r line; do
    if [[ "$line" =~ ^\ (create\ mode|mode\ change\ [0-7]+\ =\>)\ (100755|120000)\ (.*)$ ]]; then
      p="${BASH_REMATCH[3]//[[:cntrl:]]/?}"
      if [[ "${BASH_REMATCH[2]}" == 100755 ]]; then flagged+=("$p (executable)")
      else flagged+=("$p (symlink)"); fi
    fi
  done < <(git -C / apply --summary "$patch")
  echo ">> overlay: the workdir was not touched; the agent's changes are a patch"
  echo "   (files ignored by .gitignore and nested repositories are not included):"
  git -C / apply --stat "$patch" | sed 's/^/   /'
  if (( ${#flagged[@]} )); then
    echo "   review before applying — the host runs or follows these:"
    printf '     ! %s\n' "${flagged[@]}"
  fi
  printf '   patch:   %q\n' "$patch"
  printf '   apply:   git -C %q apply %q\n' "$wd" "$patch"
}

# sbx_overlay_finish RUNTIME OVL WORKDIR PATCH — after an overlay session:
# build the patch in a networkless helper (the sandbox's RUNTIME and image;
# lib/overlay-diff.sh with the untouched workdir as /lower and
# the overlay as /merged), save it as PATCH and remove the upperdir
# (whiteouts are owned by a subuid, hence podman unshare). On failure the
# upperdir is kept and its path printed.
sbx_overlay_finish() {
  local runtime="$1" ovl="$2" wd="$3" patch="$4"
  OVL_PENDING=""
  echo ">> overlay: building the patch" >&2
  if ! $PODMAN run --rm --runtime "$runtime" --network none \
        --userns=keep-id:uid=1000,gid=1000 --user 1000:1000 \
        -v "$wd:/lower:O" \
        -v "$wd:/merged:O,upperdir=$ovl/up,workdir=$ovl/wk" \
        -v "$ovl/out:/out:z" \
        --read-only --tmpfs /tmp \
        --cap-drop ALL --security-opt no-new-privileges \
        --entrypoint bash "$SBX_IMAGE" \
        -c "$(<"$SCRIPT_DIR/lib/overlay-diff.sh")" _ /lower /merged /out/changes.patch \
     || [[ ! -f "$ovl/out/changes.patch" ]]; then
    echo "error: overlay: could not build the patch; the agent's changes are kept in $ovl/up (remove with: podman unshare rm -rf $ovl)" >&2
    return 1
  fi
  mv "$ovl/out/changes.patch" "$patch"
  $PODMAN unshare rm -rf "$ovl" || echo "warn: overlay: could not remove $ovl (podman unshare rm -rf $ovl)" >&2
  if [[ ! -s "$patch" ]]; then
    rm -f "$patch"
    echo ">> overlay: no changes" >&2
    return 0
  fi
  sbx_overlay_report "$patch" "$wd" >&2
}

# ------------------------------------------------- /out (--work ro / none)
# sbx_out_finish DIR — after a --work ro/none session: remove DIR (the
# session's /out) when the agent wrote nothing there, else say where it is
# and list what is in it. Names are agent-chosen: control characters
# (terminal escapes) are shown as '?'. find does not follow links.
sbx_out_finish() {
  local dir="$1" p n=0
  if rmdir -- "$dir" 2>/dev/null; then
    echo ">> out: nothing written to /out" >&2
    return 0
  fi
  printf '>> out: the agent'"'"'s /out is kept at %q:\n' "$dir" >&2
  while IFS= read -r -d '' p; do
    if (( n++ < 20 )); then printf '     %s\n' "${p//[[:cntrl:]]/?}" >&2; fi
  done < <(find "$dir" -mindepth 1 -printf '%P\0' 2>/dev/null | sort -z)
  if (( n > 20 )); then echo "     … ($((n - 20)) more)" >&2; fi
  return 0
}

# ------------------------------------------------------------ relay (-p)
# sbx_start_relay RUNTIME SPEC... — start the per-session relay RELAY_NAME
# for -p under RUNTIME and wait until it answers: a fixed-target TCP
# forwarder (harrbjorn/sbx-relay, socat) on pasta's default net (reaches the
# host and the external proxy) + the session net NET_NAME (reaches the
# sandbox). Each SPEC is LISTEN:HOST:PORT. The sandbox reaches nothing but
# these ports.
# Listening below 1024 (host:443 etc.) as uid 65534 needs
# ip_unprivileged_port_start=0 in the relay's own netns. Under krun that
# sysctl only reaches the host-side netns — the guest kernel keeps 1024 and
# grants no capabilities from --cap-drop/--user — so the relay runs as root
# in the guest instead. That adds nothing on the host: the VMM process stays
# capless, no-new-privileges and seccomp-filtered, and all guest I/O goes
# through it.
sbx_start_relay() {
  local runtime="$1"; shift
  local user=65534:65534 ip ports=() spec
  [[ "$runtime" == krun ]] && user=0:0
  echo ">> relay $RELAY_NAME: starting (net $NET_NAME; $*)"
  $PODMAN run -d --name "$RELAY_NAME" \
    --runtime "$runtime" \
    --network podman --network "$NET_NAME" \
    --sysctl net.ipv4.ip_unprivileged_port_start=0 \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user "$user" \
    --memory 128m --pids-limit 256 \
    harrbjorn/sbx-relay:latest "$@" >/dev/null
  ip="$(sbx_container_ip "$RELAY_NAME" "$NET_NAME")"
  for spec in "$@"; do ports+=("${spec%%:*}"); done
  if sbx_wait_tcp "$runtime" "$NET_NAME" "$ip" "${ports[@]}"; then
    echo ">> relay is up ($ip)"
  else
    {
      echo "error: relay failed to start (no answered connect to $ip on ${ports[*]} within 90s)."
      echo "--- last relay log lines:"
      $PODMAN logs "$RELAY_NAME" 2>&1 | tail -5 || true
    } >&2
    exit 1
  fi
}

# sbx_container_ip NAME NET — the address of container NAME on network NET.
sbx_container_ip() {
  $PODMAN inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$1"
}

# ------------------------------------------------------------ proxy
# harrbjorn's own egress, PROXY_NAME: sbx_proxy_config writes its config,
# sbx_start_proxy starts it.

# sbx_proxy_config S OPEN TRUSTED ENTRY... — Smokescreen's config for session
# S in POLICY_DIR (set here; mounted at /config in the proxy), from the
# allowlist ENTRYs (--net entries + the model endpoint), the egress mode
# OPEN and the trusted host ports TRUSTED (sbx_write_proxy_policy). The
# allowlist file is per session: concurrent sessions must not share one —
# each proxy would load whatever the other session wrote last.
sbx_proxy_config() {
  local s="$1" open="$2" trusted="$3" allowlist h; shift 3
  mkdir -p "$STATE_DIR"
  allowlist="$STATE_DIR/allowlist-$s.txt"
  {
    echo "# merged at $(date -u +%Y-%m-%dT%H:%M:%SZ) by harrbjorn $SBX_USECASE"
    for h in "$@"; do echo "$h"; done
  } | sort -u > "$allowlist"
  POLICY_DIR="$STATE_DIR/proxy-$s"
  mkdir -p "$POLICY_DIR"
  sbx_write_proxy_policy "$POLICY_DIR" "$allowlist" "$open" "$trusted" "$PROXY_PORT"
}

# sbx_start_proxy S RUNTIME NOFILE OPEN [UPSTREAM_PORT] — start PROXY_NAME for
# session S with the config in POLICY_DIR, under RUNTIME with the nofile
# limit NOFILE, and wait until it answers. OPEN (1 for @all) is only shown.
# Without UPSTREAM_PORT it is the sandbox's egress: on pasta's default
# network (real egress + host.containers.internal) and on the session net
# NET_NAME (reaches the sandbox).
#
# With UPSTREAM_PORT (-p) the proxy is the external proxy's upstream instead:
# sandbox → relay → external proxy (Burp) → this proxy → target. It is
# published on 127.0.0.1:UPSTREAM_PORT only (the external proxy on the host
# reaches it there, the LAN does not) and sits on pasta's default network
# alone — not on the session net, so the sandbox reaches it only through
# the external proxy. The trusted host ports (model, host:PORT) go through
# the relay and are never opened here. Ordered this way round, Smokescreen
# resolves and connects itself, so the ACL and IP filter hold for the
# address it dials; the external proxy's own lookups do not matter.
sbx_start_proxy() {
  local s="$1" runtime="$2" nofile="$3" open="$4" upstream="${5:-}"
  local dns ns tag="" ip ready=0 _
  # resolv.conf (RESOLV_CONF) is bind-mounted, not left to the networks: a
  # multi-homed container's resolv.conf comes from the internal net, whose
  # nameserver (aardvark) answers NXDOMAIN for every external name — and
  # glibc treats the *first* nameserver's answer as final, no fallback. The
  # host's real upstream servers are the proxy's only nameservers. (No
  # search domains: the proxy only looks up fully qualified names;
  # host.containers.internal comes from /etc/hosts, not DNS.)
  dns="$(sbx_uplink_dns)" || true
  if [[ -z "$dns" ]]; then
    echo "error: could not determine the host's upstream DNS; the proxy would be blind to external names." >&2
    exit 1
  fi
  RESOLV_CONF="$STATE_DIR/resolv-$s.conf"
  {
    echo "# per-session proxy nameservers (written by harrbjorn $SBX_USECASE)"
    while IFS= read -r ns; do echo "nameserver $ns"; done <<< "$dns"
  } > "$RESOLV_CONF"
  local nets=(--network podman --network "$NET_NAME") where="net $NET_NAME"
  if [[ -n "$upstream" ]]; then
    nets=(--network podman -p "127.0.0.1:$upstream:$PROXY_PORT")
    where="127.0.0.1:$upstream, upstream of the external proxy"
  fi
  if (( open )); then tag=", open network"; fi
  echo ">> proxy $PROXY_NAME: starting ($where$tag, dns: $(printf '%s' "$dns" | tr '\n' ' '))"
  if ! $PODMAN run -d --name "$PROXY_NAME" \
    --runtime "$runtime" \
    --userns=keep-id:uid=1000,gid=1000 \
    "${nets[@]}" \
    -v "$RESOLV_CONF:/etc/resolv.conf:ro,z" \
    -v "$POLICY_DIR:/config:ro,z" \
    --read-only --tmpfs /tmp \
    --cap-drop ALL --security-opt no-new-privileges \
    --user 65534:65534 \
    --memory 256m --pids-limit 128 --ulimit "nofile=$nofile:$nofile" \
    harrbjorn/sbx-proxy:latest \
    --config-file /config/proxy.yaml >/dev/null; then
    if [[ -n "$upstream" ]]; then
      echo "error: -p: could not publish harrbjorn's proxy on 127.0.0.1:$upstream (in use by another -p session? set SBX_UPSTREAM_PORT)." >&2
    fi
    exit 1
  fi
  # Wait until the proxy is ready (see sbx_wait_tcp). A config/ACL that
  # fails Validate never binds the socket, so the deadline fires and the
  # error path below does the rest. The upstream proxy is not on the
  # session net; the host reaches it on the published port.
  if [[ -n "$upstream" ]]; then
    ip="127.0.0.1:$upstream"
    for _ in $(seq 1 180); do sbx_http_probe "http://$ip/" && { ready=1; break; }; sleep 0.5; done
  else
    ip="$(sbx_container_ip "$PROXY_NAME" "$NET_NAME")"
    sbx_wait_tcp "$runtime" "$NET_NAME" "$ip" "$PROXY_PORT" && ready=1
  fi
  if (( ready )); then
    echo ">> proxy is up"
  else
    {
      echo "error: proxy failed to start (no answer from $ip within 90s)." >&2
      echo "--- last proxy log lines:" >&2
      $PODMAN logs "$PROXY_NAME" 2>&1 | tail -5 >&2 || true
      echo "  (rerun to reproduce; the proxy container is removed on exit)" >&2
    }
    exit 1
  fi
}

# ----------------------------------------------------------------- runtime
# sbx_check_runtime RUNTIME — fail with a message unless the OCI runtime
# RUNTIME (SBX_RUNTIME) is usable: krun (default — microVM via KVM, own
# kernel), runsc (gVisor) or crun (plain container, explicit opt-in only).
# It runs every session container: sandbox, proxy, relay, probes and the
# overlay helper. Never a silent downgrade to crun: with krun the boundary
# is the guest kernel against a capless, seccomp-filtered VMM process, and a
# quiet fallback would drop it without saying so.
sbx_check_runtime() {
  case "$1" in
    krun)
      if ! command -v krun >/dev/null 2>&1; then
        echo "error: SBX_RUNTIME=krun but the krun OCI runtime is not installed (Fedora: dnf install crun-krun)." >&2
        return 1
      fi
      if [[ ! -c /dev/kvm || ! -r /dev/kvm || ! -w /dev/kvm ]]; then
        echo "error: SBX_RUNTIME=krun but /dev/kvm is not accessible (KVM required — check virtualization support, or set SBX_RUNTIME=crun)." >&2
        return 1
      fi
      ;;
    runsc)
      if ! command -v runsc >/dev/null 2>&1; then
        echo "error: SBX_RUNTIME=runsc but the runsc (gVisor) runtime is not installed." >&2
        return 1
      fi
      ;;
    crun)
      if ! command -v crun >/dev/null 2>&1; then
        echo "error: SBX_RUNTIME=crun but crun is not installed." >&2
        return 1
      fi
      ;;
    *)
      echo "error: invalid SBX_RUNTIME '$1' (must be krun, runsc or crun)." >&2
      return 1
      ;;
  esac
}

sbx_main() {
  local WORKDIR="" EXT_PROXY="" NET_ARGS=() NET_ENTRIES=() NET_SETS=() HOST_PORTS=()
  local REBUILD=0 WORK=overlay OVL_DIR="" OUT_DIR="" CA_FILES=() CA_PEM="" RESUME=0 RESUME_ID="" LIST_SESSIONS=0 T CONFIG_ENV=() MODEL_ENV=() PROXY_ENV=() MOUNTS=()
  local S SBX_NAME PROXY_TRUSTED="" RUNTIME_ARGS=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -w) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          WORKDIR="$2"; shift 2 ;;
      --net) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          NET_ARGS+=("$2"); shift 2 ;;
      -p) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          EXT_PROXY="$2"; shift 2 ;;
      --work) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          WORK="$2"; shift 2 ;;
      --rebuild) REBUILD=1; shift ;;
      --resume) RESUME=1; shift ;;
      --resume=*) RESUME=1; RESUME_ID="${1#--resume=}"; shift ;;
      --sessions) LIST_SESSIONS=1; shift ;;
      --ca-cert) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          CA_FILES+=("$2"); shift 2 ;;
      -h|--help) sbx_usage 0 ;;
      --) shift; break ;;
      -*) echo "error: unknown option: $1" >&2; sbx_usage 1 ;;
      *) break ;;  # first non-flag argument starts the command; `--` is optional
    esac
  done
  case "$WORK" in
    overlay|ro|rw|rw+git|none) ;;
    *) echo "error: --work: unknown mode '$WORK' (overlay, ro, rw, rw+git or none)" >&2; sbx_usage 1 ;;
  esac
  # No command → default to an interactive bash in the workdir: a bare
  # `harrbjorn code` / `harrbjorn security` drops you into a shell to poke
  # around (the TTY handling below attaches a terminal — -it — when one is
  # present, so bash is interactive). Passing a command runs it instead.
  if [[ $# -gt 0 ]]; then
    local CMD=("$@")
  else
    local CMD=(bash)
  fi
  # -w is optional: the workspace defaults to the current directory. It is
  # defined in every --work mode, also none: it keys the session (agent
  # HOME) and identifies the project.
  WORKDIR="${WORKDIR:-$PWD}"
  [[ -d "$WORKDIR" ]] || { echo "error: workdir $WORKDIR does not exist" >&2; exit 1; }
  # Physical path (symlinks resolved): the guard, the agent-HOME key and the
  # mount must all see the directory that is actually mounted.
  local WORKDIR_ABS
  WORKDIR_ABS="$(cd "$WORKDIR" && pwd -P)"

  # -------------------------------------------------------- external proxy
  # -p host:port: an external forward proxy (e.g. Burp Suite) sees the
  # sandbox's traffic: sandbox → relay → external proxy → harrbjorn's
  # Smokescreen (its upstream, see sbx_start_proxy) → target. The allowlist
  # is enforced as without -p. The session net stays --internal: proxy env
  # vars are only a hint a hostile agent ignores, so the "no raw egress"
  # layer must not depend on them. A per-session relay (sbx_start_relay) is
  # the sandbox's only way out — to the external proxy, the model server and
  # the host ports, nothing else. Fail-closed: if nothing answers on the port
  # the session aborts before any resource exists, and if the external
  # proxy does not send on to Smokescreen (sbx_burp_chained) it aborts
  # before the sandbox starts — no fallback. The checks run from the host,
  # with the address as given (host.containers.internal only exists inside
  # container nets).
  local ext_host ext_port ext_target ext_from_host
  if [[ -n "$EXT_PROXY" ]]; then
    ext_host="${EXT_PROXY%:*}"; ext_port="${EXT_PROXY##*:}"
    ext_host="${ext_host#[}"; ext_host="${ext_host%]}"
    if [[ -z "$ext_host" || "$EXT_PROXY" != *":"* || ! "$ext_port" =~ ^[0-9]+$ ]] \
       || ! (( ext_port >= 1 && ext_port <= 65535 )); then
      echo "error: -p: bad proxy '$EXT_PROXY' (need host:port, port 1-65535)" >&2
      sbx_usage 1
    fi
    ext_from_host="$ext_host:$ext_port"
    [[ "$ext_host" == *:* ]] && ext_from_host="[$ext_host]:$ext_port"
    if ! sbx_tcp_probe "$ext_host" "$ext_port"; then
      echo "error: -p: no forward proxy answering at $EXT_PROXY (fail-closed: no fallback, session not started)." >&2
      exit 1
    fi
    # The relay reaches host loopback via host.containers.internal.
    ext_target="$ext_host"
    case "$ext_host" in
      localhost|127.0.0.1|::1) ext_target="host.containers.internal" ;;
      *:*) ext_target="[$ext_host]" ;;
    esac
  fi

  # ---------------------------------------------------------------- .env
  # Wrapper-preset (f.eks. SBX_PIDS fra run-pentest.sh) er satt før source;
  # .env vinner alltid over preset, core-fallback vinner over ingenting.
  if [[ -f "$SCRIPT_DIR/.env" ]]; then
    set -a; source "$SCRIPT_DIR/.env"; set +a
  fi
  local SBX_MEMORY="${SBX_MEMORY:-4g}"
  local SBX_CPUS="${SBX_CPUS:-2}"
  local SBX_PIDS="${SBX_PIDS:-1024}"
  local SBX_NOFILE; SBX_NOFILE="$(sbx_nofile_limit "$(ulimit -Hn)")"
  # Terminal locale, injected as -e LANG so the host keyboard's multi-byte
  # UTF-8 (å/ø/æ) works in interactive mode (the image defaults to the same).
  # Must be a locale the image generated: nb_NO.UTF-8 (default) / en_US.UTF-8.
  # .env wins; the value is not re-derived from the host on purpose (a C host
  # would silently re-break it).
  local SBX_LOCALE="${SBX_LOCALE:-nb_NO.UTF-8}"
  # Egress: --net (sbx_resolve_net) is the session's network capability,
  # resolved here before any resource exists. Open egress is --net @all —
  # an explicit choice per session, never env: an exported
  # SBX_OPEN_NETWORK from one session must not silently open another.
  if [[ -n "${SBX_OPEN_NETWORK+x}" ]]; then
    echo "warn: SBX_OPEN_NETWORK is ignored; egress follows --net (open egress: --net @all)." >&2
  fi
  local OPEN_EGRESS=0
  sbx_resolve_net "$WORKDIR_ABS" NET_ENTRIES HOST_PORTS OPEN_EGRESS NET_SETS \
    ${NET_ARGS[@]+"${NET_ARGS[@]}"} || exit 1
  # OCI runtime: krun (microVM, default) / runsc / crun. Checked hard in
  # sbx_check_runtime (below, after the podman checks) — no silent fallback.
  local SBX_RUNTIME="${SBX_RUNTIME:-krun}"
  local MODE_TAG=""
  if (( OPEN_EGRESS )); then
    MODE_TAG=", open network"
    echo "warn: open egress (--net @all): every destination is reachable — public, private (LAN, VPN), loopback and link-local, the host on every port included (logged)." >&2
  fi
  # -p: the port harrbjorn's proxy is published on as the external proxy's
  # upstream. Fixed (the external proxy's upstream setting is static), so
  # one -p session at a time per port.
  local SBX_UPSTREAM_PORT="${SBX_UPSTREAM_PORT:-3129}"
  if [[ -n "$EXT_PROXY" ]]; then
    MODE_TAG+=", external proxy"
    if [[ ! "$SBX_UPSTREAM_PORT" =~ ^[0-9]{1,5}$ ]] || ! (( SBX_UPSTREAM_PORT >= 1 && SBX_UPSTREAM_PORT <= 65535 )); then
      echo "error: SBX_UPSTREAM_PORT must be a port 1-65535 (got '$SBX_UPSTREAM_PORT')." >&2
      exit 1
    fi
  fi

  # ----------------------------------------------------------- extra CAs
  # --ca-cert FILE (repeatable) + SBX_CA_CERTS (colon-separated; env/.env):
  # CAs to trust on top of the image's store, e.g. a TLS-inspecting
  # middlebox's root. Validated here, before any resource exists. Used by
  # the image builds (build secret, never stored in a layer) and by the
  # sandbox (sbx-init.sh builds a combined bundle); not by the proxy, which
  # only tunnels TLS.
  if [[ -n "${SBX_CA_CERTS:-}" ]]; then
    local env_cas=()
    IFS=: read -r -a env_cas <<< "$SBX_CA_CERTS"
    CA_FILES=("${env_cas[@]}" ${CA_FILES[@]+"${CA_FILES[@]}"})
  fi
  if (( ${#CA_FILES[@]} )); then
    CA_PEM="$(sbx_ca_pem "${CA_FILES[@]}")" || exit 1
    echo ">> extra CA: $(grep -c -- '-----BEGIN CERTIFICATE-----' <<< "$CA_PEM") certificate(s) from ${CA_FILES[*]}"
  fi

  # Workdir guard before anything is evaluated or created: the workdir is
  # the sandbox's view of the host (rw with --work rw), so it must not
  # contain anything the host runs or trusts. Applied in every mode.
  sbx_check_workdir "$WORKDIR_ABS" "$HOME" "$SCRIPT_DIR" || exit 1

  # ------------------------------------------------------------- session
  # One HOME per session (see sbx_session_touch): without --resume the
  # session gets a fresh HOME, so earlier sessions cannot affect it;
  # --resume[=ID] reuses one as it was. Resolved and locked here, before any
  # resource exists. --sessions lists them and exits.
  local SESSION_BASE SESSION_ID="" AGENT_HOME
  SESSION_BASE="$(sbx_agent_home "$STATE_DIR" "$SBX_USECASE" "$WORKDIR_ABS")"
  sbx_check_agent_home "$STATE_DIR" "$SESSION_BASE" || exit 1
  local SBX_KEEP_SESSIONS="${SBX_KEEP_SESSIONS:-10}"
  if [[ ! "$SBX_KEEP_SESSIONS" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: SBX_KEEP_SESSIONS must be a positive integer (got '$SBX_KEEP_SESSIONS')." >&2
    exit 1
  fi
  if (( LIST_SESSIONS )); then
    local listing=""
    [[ -d "$SESSION_BASE" ]] && listing="$(sbx_session_list "$SESSION_BASE")"
    if [[ -n "$listing" ]]; then
      echo "sessions for $SBX_USECASE in $WORKDIR_ABS (most recent first; resume with --resume or --resume=ID):"
      printf '%s\n' "$listing"
    else
      echo "no sessions for $SBX_USECASE in $WORKDIR_ABS"
    fi
    exit 0
  fi
  if (( RESUME )); then
    if [[ -n "$RESUME_ID" ]]; then
      if [[ ! "$RESUME_ID" =~ $SBX_SESSION_ID_RE || ! -d "$SESSION_BASE/$RESUME_ID" || -L "$SESSION_BASE/$RESUME_ID" ]]; then
        echo "error: --resume: no session $RESUME_ID for $SBX_USECASE in $WORKDIR_ABS (see --sessions)." >&2
        exit 1
      fi
      SESSION_ID="$RESUME_ID"
    elif ! SESSION_ID="$( [[ -d "$SESSION_BASE" ]] && sbx_session_latest "$SESSION_BASE")"; then
      echo "error: --resume: no session to resume for $SBX_USECASE in $WORKDIR_ABS." >&2
      exit 1
    fi
    sbx_session_lock "$SESSION_BASE" "$SESSION_ID" || exit 1
  fi
  # ------------------------------------------------------ model (pi)
  # SBX_MODEL_* from env/.env (see SBX_MODEL_VARS), injected as env vars;
  # sbx-init.sh writes pi's models.json/settings.json from them. A
  # loopback base URL is pointed at the host through
  # host.containers.internal; that port is a *trusted* proxy upstream
  # (PROXY_TRUSTED) — a runtime exception, never a user allowlist entry.
  # Values never go on podman's command line (visible in ps): MODEL_ENV
  # holds NAME=VALUE and is exported only into the environment of the final
  # `podman run`, which gets bare `-e NAME` (podman copies the value from
  # its own environment).
  local rec n cfg_url="" cfg_port=""
  if [[ -n "${SBX_MODEL_BASE_URL:-}" ]]; then
    cfg_url="$(sbx_model_url "$SBX_MODEL_BASE_URL")"
    MODEL_ENV+=("SBX_MODEL_BASE_URL=$cfg_url")
    for n in "${SBX_MODEL_VARS[@]}"; do
      if [[ -n "${!n:-}" ]]; then MODEL_ENV+=("$n=${!n}"); fi
    done
    cfg_port="$(sbx_trusted_model_port "$cfg_url")"
    if [[ -n "$cfg_port" ]]; then
      PROXY_TRUSTED="host.containers.internal:$cfg_port"
    fi
    echo ">> model: ${SBX_MODEL:-?} at $cfg_url"
  else
    # No model is required: a sandbox for bash, or pi logged in to a
    # provider of its own (open it with --net), works without one.
    echo "warn: no SBX_MODEL_BASE_URL (env/.env); pi gets no model settings." >&2
  fi
  for rec in ${MODEL_ENV[@]+"${MODEL_ENV[@]}"}; do
    CONFIG_ENV+=(-e "${rec%%=*}")
  done

  # ------------------------------------------- model endpoint (implicit)
  # Always open, derived from SBX_MODEL_BASE_URL, never a --net item: a
  # local model server is a trusted host port (above); a remote base URL
  # opens its host. A name on private addresses (an internal model server
  # over https) also gets those addresses, port-scoped to the model port:
  # Smokescreen's IP filter denies them whatever the ACL says. No base URL
  # opens nothing. Moot with @all.
  local model_net="" a e
  if [[ -n "$cfg_port" ]]; then
    model_net="host.containers.internal:$cfg_port"
  elif (( OPEN_EGRESS )); then
    model_net="(open egress)"
  elif [[ -n "$cfg_url" ]]; then
    model_net="$(sbx_url_host "$cfg_url")"
    if [[ -n "$model_net" ]] && ! _sbx_has "$model_net" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"}; then
      NET_ENTRIES+=("$model_net")
    fi
    if [[ -n "$model_net" && ! "$model_net" =~ ^[0-9.]+$ && "$model_net" != *:* ]]; then
      while IFS= read -r a; do
        if [[ "$a" == *:* ]]; then e="[$a]:$(sbx_url_port "$cfg_url")"; else e="$a:$(sbx_url_port "$cfg_url")"; fi
        _sbx_has "$e" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"} || NET_ENTRIES+=("$e")
        model_net+=" $e"
      done < <(sbx_private_addrs "$model_net")
    fi
  fi
  local net_desc
  net_desc="${NET_ARGS[*]-}"
  echo ">> net: ${net_desc:-(model only)}; model endpoint: ${model_net:-n/a}"
  if (( ${#NET_SETS[@]} )); then echo ">> net sets: ${NET_SETS[*]}"; fi

  # ---------------------------------------------------- host ports (explicit)
  # --net host:PORT: host ports the sandbox may reach (test instances on the
  # host, e.g. 8080). Each port becomes a trusted proxy upstream for
  # host.containers.internal — an explicit, per-port runtime exception.
  # The host address is link-local, so the proxy's IP filter refuses it
  # whatever the allowlist says: without @all (which reaches everything)
  # the host is only ever reachable here.
  local p
  for p in ${HOST_PORTS[@]+"${HOST_PORTS[@]}"}; do
    case ",$PROXY_TRUSTED," in
      *",host.containers.internal:$p,"*) ;;
      *) PROXY_TRUSTED="${PROXY_TRUSTED:+$PROXY_TRUSTED,}host.containers.internal:$p" ;;
    esac
  done
  if (( ${#HOST_PORTS[@]} )); then echo ">> host ports: ${HOST_PORTS[*]} (via host.containers.internal)"; fi

  # ------------------------------------------------- capabilities (session)
  # What this session gets, recorded with its HOME (sbx_session_caps_save,
  # below). Resuming a HOME with more than it has had is allowed, with a
  # warning before anything starts: whatever an earlier session planted in
  # it gets the new capabilities too.
  local CAPS old_caps widened
  CAPS="$(sbx_caps_lines "$WORK" "$OPEN_EGRESS" "$PROXY_TRUSTED" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"})"
  if (( RESUME )); then
    if old_caps="$(sbx_session_caps_load "$SESSION_BASE" "$SESSION_ID")"; then
      widened="$(sbx_caps_widened "$old_caps" "$CAPS")"
      if [[ -n "$widened" ]]; then
        echo "warn: --resume: session $SESSION_ID gets capabilities its HOME has not had: $(printf '%s' "$widened" | tr '\n' ',' | sed 's/,/, /g'). What earlier sessions left in it (prompt injection, hooks, tools) gets them too." >&2
      fi
    else
      echo "warn: --resume: session $SESSION_ID has no recorded capabilities (older than the record); it may have had any." >&2
    fi
  fi

  # ------------------------------------------------------- relay specs (-p)
  # The external proxy plus every trusted host port (model server, host:PORT).
  # In the sandbox host.containers.internal resolves to the relay, so each
  # host port is relayed on the same port number. A host port equal to the
  # external proxy's port only works when it IS the proxy.
  local RELAY_SPECS=() _trusted=() t tp
  if [[ -n "$EXT_PROXY" ]]; then
    RELAY_SPECS=("$ext_port:$ext_target:$ext_port")
    IFS=',' read -r -a _trusted <<< "$PROXY_TRUSTED"
    for t in ${_trusted[@]+"${_trusted[@]}"}; do
      tp="${t##*:}"
      if [[ "$tp" == "$ext_port" ]]; then
        if [[ "$ext_target" != host.containers.internal ]]; then
          echo "error: -p: host port $tp (model server or host:PORT) collides with the external proxy's port $ext_port on another host." >&2
          exit 1
        fi
        continue
      fi
      RELAY_SPECS+=("$tp:host.containers.internal:$tp")
    done
    echo ">> external proxy: $EXT_PROXY via relay (${RELAY_SPECS[*]}); its upstream: harrbjorn's proxy on 127.0.0.1:$SBX_UPSTREAM_PORT"
  fi

  # ----------------------------------------------------------- podman check
  if ! command -v "$PODMAN" >/dev/null 2>&1; then
    echo "error: podman not found in PATH." >&2
    exit 1
  fi
  if ! $PODMAN info >/dev/null 2>&1; then
    echo "error: rootless podman unreachable (podman info failed)." >&2
    exit 1
  fi
  if [[ "$EUID" -eq 0 ]]; then
    echo "error: refusing to run rootful. Run as the sandbox user (no sudo)." >&2
    exit 1
  fi

  # ------------------------------------------------------------ runtime check
  # Fails hard, before any session resource is created, when the chosen
  # runtime or /dev/kvm is unavailable — a quiet fallback to crun would drop
  # the VM boundary without saying so.
  sbx_check_runtime "$SBX_RUNTIME" || exit 1
  RUNTIME_ARGS=(--runtime "$SBX_RUNTIME")
  echo ">> runtime: $SBX_RUNTIME"

  # ------------------------------------------------------------- session id
  # $S is namespaced per usecase+second+PID; concurrent sessions can't
  # collide, and sbx_reap_orphans only ever touches what it created.
  S="${SBX_USECASE}-$(date +%s)-$$"
  NET_NAME="sbx-$S-int"
  SBX_NAME="sbx-$S"
  SESSION_LOG="$STATE_DIR/logs/$S.jsonl"
  trap sbx_cleanup EXIT

  sbx_reap_orphans

  # ------------------------------------------------------------ build
  # Extra CAs reach the builds as a build secret (sbx_build_image).
  if [[ -n "$CA_PEM" ]]; then
    mkdir -p "$STATE_DIR"
    BUILD_CA="$STATE_DIR/build-ca-$S.pem"
    (umask 077; printf '%s\n' "$CA_PEM" > "$BUILD_CA")
  fi
  # pentest is built FROM harrbjorn/code, so code must exist first.
  if [[ "$SBX_CONTEXT" == "pentest" ]]; then
    sbx_build_image harrbjorn/code:latest code "$REBUILD" "$BUILD_CA"
  fi
  sbx_build_image "$SBX_IMAGE" "$SBX_CONTEXT" "$REBUILD" "$BUILD_CA"
  # Smokescreen always (with -p as the external proxy's upstream); the relay
  # only with -p.
  sbx_build_image harrbjorn/sbx-proxy:latest proxy "$REBUILD" "$BUILD_CA"
  if [[ -n "$EXT_PROXY" ]]; then
    sbx_build_image harrbjorn/sbx-relay:latest relay "$REBUILD" "$BUILD_CA"
  fi
  if [[ -n "$BUILD_CA" ]]; then rm -f "$BUILD_CA"; BUILD_CA=""; fi

  # ----------------------------------------------------------- network
  # Always --internal: the sandbox has no route anywhere; its only way out is
  # harrbjorn's proxy (allowlist → policy → proxy → readiness) or, with -p,
  # the relay to the external proxy, whose upstream is harrbjorn's proxy.
  $PODMAN network create --internal "$NET_NAME" >/dev/null
  PROXY_NAME="sbx-$S-proxy"
  local RELAY_IP=""
  if [[ -n "$EXT_PROXY" ]]; then
    RELAY_NAME="sbx-$S-relay"
    sbx_start_relay "$SBX_RUNTIME" "${RELAY_SPECS[@]}"
    RELAY_IP="$(sbx_container_ip "$RELAY_NAME" "$NET_NAME")"
    # The host ports go through the relay only, never through Smokescreen.
    sbx_proxy_config "$S" "$OPEN_EGRESS" "" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"} || exit 1
    sbx_start_proxy "$S" "$SBX_RUNTIME" "$SBX_NOFILE" "$OPEN_EGRESS" "$SBX_UPSTREAM_PORT"
    if ! sbx_burp_chained "$PROXY_NAME" "$ext_from_host"; then
      echo "error: -p: $EXT_PROXY does not send requests on to harrbjorn's proxy (canary never arrived). Make it the external proxy's upstream — in Burp: Settings > Network > Connections > Upstream proxy servers: destination host *, proxy 127.0.0.1:$SBX_UPSTREAM_PORT. Fail-closed: session not started." >&2
      exit 1
    fi
    echo ">> external proxy sends on to harrbjorn's proxy (canary seen)"
  else
    sbx_proxy_config "$S" "$OPEN_EGRESS" "$PROXY_TRUSTED" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"} || exit 1
    sbx_start_proxy "$S" "$SBX_RUNTIME" "$SBX_NOFILE" "$OPEN_EGRESS"
  fi

  # ------------------------------------------------- agent HOME (per session)
  # Claude Code and pi keep their state in HOME (settings, transcripts,
  # caches). It lives on the host so a session can be resumed; the rest of
  # the container filesystem stays read-only. keep-id maps container uid
  # 1000 to this user's host uid, so no chown is needed.
  #
  # Keyed by usecase + absolute workdir: instances in different workdirs —
  # or in different usecases with the same workdir — share no filesystem
  # state. The key is flat (.sandbox/agent-home/<usecase>/<basename>-<hash>,
  # see sbx_agent_home): a path mirroring the workdir would nest a
  # subdirectory's HOME inside its parent's — rw for the parent's sessions.
  #
  # Each session has its own HOME below that key (resolved above): a new
  # session's HOME is created empty here, a resumed one is reused as is.
  # Sessions sit side by side; each mounts only its own.
  mkdir -p "$SESSION_BASE"
  sbx_check_agent_home "$STATE_DIR" "$SESSION_BASE" || exit 1
  chmod 0700 "$SESSION_BASE"
  if [[ -z "$SESSION_ID" ]]; then
    SESSION_ID="$S"
    sbx_session_lock "$SESSION_BASE" "$SESSION_ID" || exit 1
  fi
  AGENT_HOME="$SESSION_BASE/$SESSION_ID"
  sbx_check_agent_home "$STATE_DIR" "$AGENT_HOME" || exit 1
  mkdir -p "$AGENT_HOME"
  sbx_check_agent_home "$STATE_DIR" "$AGENT_HOME" || exit 1
  chmod 0700 "$AGENT_HOME"
  sbx_session_touch "$SESSION_BASE" "$SESSION_ID"
  sbx_session_caps_save "$SESSION_BASE" "$SESSION_ID" "$CAPS"
  sbx_session_prune "$SESSION_BASE" "$SBX_KEEP_SESSIONS"
  if (( RESUME )); then echo ">> session: $SESSION_ID (resumed)"; else echo ">> session: $SESSION_ID (new)"; fi

  # Pre-seeding of Claude Code's interactive state (onboarding, /work trust
  # dialog, approved API key, permission mode) is done by the image's init
  # step (code/sbx-init.sh) INSIDE the container — never by a host process.
  # Between runs the agent owns this directory and can plant symlinks in it
  # (e.g. $HOME/.claude -> /work/...); a host-side seeder would follow them
  # and write wherever the link points. Inside the container the same writes
  # can only reach mounts the agent already fully controls.
  # The host-side touches above (mkdir/chmod, the session index and lock
  # files, removing pruned sessions) are safe: they happen in the key
  # directory, which is never mounted (only <key>/<session> is; the workdir
  # guard refuses workdirs at, above or inside the repo), rm does not follow
  # links inside a HOME, and sbx_check_agent_home refuses symlinks along
  # the path.

  # ------------------------------------------------------- proxy env (container)
  # Where the container's traffic goes: the per-session Smokescreen by
  # default, or with -p the relay to the external proxy. With -p,
  # SBX_EXTERNAL_PROXY lets sbx-init.sh detect Burp and install its CA from
  # http://<proxy>/cert (fetched past the proxy env — the listener itself
  # serves it). host.containers.internal resolves to the relay (--add-host)
  # and is in NO_PROXY: an external proxy on the host cannot resolve that
  # name, so host traffic (model server, host ports) goes to the relay
  # directly. The default branch must NOT list it there: on the --internal
  # net the host is only reachable through Smokescreen (PROXY_TRUSTED).
  local EXTRA_RUN=()
  if [[ -n "$EXT_PROXY" ]]; then
    local rp="http://$RELAY_NAME:$ext_port"
    PROXY_ENV=(-e HTTP_PROXY="$rp" -e http_proxy="$rp"
               -e HTTPS_PROXY="$rp" -e https_proxy="$rp"
               -e NO_PROXY='localhost,127.0.0.1,::1,host.containers.internal' -e no_proxy='localhost,127.0.0.1,::1,host.containers.internal'
               -e SBX_EXTERNAL_PROXY="$rp")
    EXTRA_RUN=(--add-host "host.containers.internal:$RELAY_IP")
  else
    PROXY_ENV=(-e HTTP_PROXY="http://$PROXY_NAME:$PROXY_PORT" -e http_proxy="http://$PROXY_NAME:$PROXY_PORT"
               -e HTTPS_PROXY="http://$PROXY_NAME:$PROXY_PORT" -e https_proxy="http://$PROXY_NAME:$PROXY_PORT"
               -e NO_PROXY='localhost,127.0.0.1,::1' -e no_proxy='localhost,127.0.0.1,::1')
  fi

  # ------------------------------------------------------------- mounts
  # --work selects what the sandbox gets of the workdir:
  #  overlay (default) — /work is an overlay over the workdir with a
  #    per-session upperdir: the host's workdir (and .git) is never written
  #    or relabeled during the session; the changes come out as a patch
  #    afterwards (sbx_overlay_finish).
  #  ro / none — the workdir read-only at /work, or not mounted at all (an
  #    empty read-only tmpfs instead: podman refuses `-w /work` with nothing
  #    mounted there); the agent's way out is a writable /out per session
  #    (.sandbox/out/<S>, shown afterwards by sbx_out_finish).
  #  rw — the workdir is rw, but its .git is mounted read-only on top: git
  #    config (core.fsmonitor, core.hooksPath, ...) and hooks written by the
  #    agent would run on the HOST at the next git command there — many
  #    shell prompts run `git status` on cd. Only an existing top-level .git
  #    directory is covered: a .git the agent creates (also in a
  #    subdirectory, or when the workdir is not a repo) and a .git file
  #    (worktree/submodule, which the agent can repoint) stay writable.
  #  rw+git — rw without the .git cover.
  case "$WORK" in
    overlay)
      OVL_DIR="$STATE_DIR/overlay/$S"
      mkdir -p "$OVL_DIR/up" "$OVL_DIR/wk" "$OVL_DIR/out"
      chmod 0700 "$OVL_DIR"
      OVL_PENDING="$OVL_DIR"
      MOUNTS=(-v "$WORKDIR_ABS:/work:O,upperdir=$OVL_DIR/up,workdir=$OVL_DIR/wk")
      ;;
    ro|none)
      OUT_DIR="$STATE_DIR/out/$S"
      mkdir -p "$OUT_DIR"
      chmod 0700 "$OUT_DIR"
      if [[ "$WORK" == ro ]]; then
        MOUNTS=(-v "$WORKDIR_ABS:/work:ro,z" -v "$OUT_DIR:/out:z")
      else
        MOUNTS=(--tmpfs /work:ro,size=1m,mode=0555 -v "$OUT_DIR:/out:z")
      fi
      ;;
    rw|rw+git)
      MOUNTS=(-v "$WORKDIR_ABS:/work:z")
      if [[ -d "$WORKDIR_ABS/.git" && ! -L "$WORKDIR_ABS/.git" ]]; then
        if [[ "$WORK" == rw+git ]]; then
          echo "warn: --work rw+git: the agent can write .git (hooks, config); git run on the host in $WORKDIR_ABS will execute what it plants." >&2
        else
          MOUNTS+=(-v "$WORKDIR_ABS/.git:/work/.git:ro")
        fi
      fi
      ;;
  esac

  # ------------------------------------------------------------- sandbox
  # -i is always required so stdin reaches the container; -t only with a TTY.
  # tmpfs mounts need no uid=/gid=: keep-id makes container 1000 == host
  # 1000, and rootless podman rejects uid=/gid= options anyway.
  T="-i"
  [[ -t 0 && -t 1 ]] && T="-it"

  echo ">> sandbox [$SBX_USECASE]: image=$SBX_IMAGE workdir=$WORKDIR_ABS work=$WORK agent_home=$AGENT_HOME cmd=${CMD[*]}${MODE_TAG}"
  # Subshell: MODEL_ENV is exported for this podman process only (traps are
  # reset in the subshell, so the session cleanup still runs once, here).
  local rc=0
  (
    if (( ${#MODEL_ENV[@]} )); then export "${MODEL_ENV[@]}"; fi
    if [[ -n "$CA_PEM" ]]; then export SBX_EXTRA_CA_PEM="$CA_PEM"; fi
    $PODMAN run --rm $T --name "$SBX_NAME" \
      "${RUNTIME_ARGS[@]}" \
      --userns=keep-id:uid=1000,gid=1000 \
      --network "$NET_NAME" \
      ${EXTRA_RUN[@]+"${EXTRA_RUN[@]}"} \
      --user 1000:1000 \
      "${MOUNTS[@]}" -v "$AGENT_HOME:/home/agent:z" -w /work \
      "${CONFIG_ENV[@]}" \
      ${CA_PEM:+-e SBX_EXTRA_CA_PEM} \
      "${PROXY_ENV[@]}" \
      -e HOME=/home/agent \
      -e LANG="$SBX_LOCALE" \
      -e DISABLE_TELEMETRY=1 -e DO_NOT_TRACK=1 -e DISABLE_AUTOUPDATER=1 \
      -e PI_TELEMETRY=0 -e PI_SKIP_VERSION_CHECK=1 \
      --read-only \
      --tmpfs /tmp:size=1g,mode=1777 \
      --tmpfs /var/tmp:size=256m,mode=1777 \
      --cap-drop ALL --security-opt no-new-privileges:true \
      --pids-limit "$SBX_PIDS" --memory "$SBX_MEMORY" --cpus "$SBX_CPUS" \
      --ulimit "nofile=$SBX_NOFILE:$SBX_NOFILE" \
      "$SBX_IMAGE" "${CMD[@]}"
  ) || rc=$?
  # (PI_*: same intent for pi — no install telemetry, no pi.dev version check;
  #  model-catalog refreshes stay possible and go through the proxy.)

  echo ">> session $SESSION_ID kept: resume with --resume (most recent) or --resume=$SESSION_ID" >&2
  if [[ "$WORK" == overlay ]]; then
    sbx_overlay_finish "$SBX_RUNTIME" "$OVL_DIR" "$WORKDIR_ABS" "$STATE_DIR/overlay/$S.patch" \
      || { (( rc )) || rc=1; }
  fi
  if [[ -n "$OUT_DIR" ]]; then sbx_out_finish "$OUT_DIR"; fi
  return "$rc"
}
