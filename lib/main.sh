# lib/main.sh — sbx_main, one session, and its phases. Sourced by
# lib/sandbox.sh.

# sbx_main ARGS... — one session, from the command line to the patch report.
# The phases share sbx_main's locals; each phase's comment says which it
# reads and which it sets. Nothing before the EXIT trap creates a resource
# (only --resume takes the session's lock, released when the process exits):
# up to and including sbx_preflight, the phases only check and resolve.
sbx_main() {
  # sbx_parse_args
  local WORKDIR_ABS="" WORK=overlay RO_DIRS=() NET_ARGS=() CA_FILES=() REBUILD=0 CMD=()
  local RESUME=0 RESUME_ID="" LIST_SESSIONS=0
  local EXT_PROXY="" EXT_HOST="" EXT_PORT="" EXT_TARGET="" EXT_FROM_HOST=""
  # sbx_load_config
  local MEMORY="" CPUS="" PIDS="" HOST_NOFILE="" LOCALE="" RUNTIME="" UPSTREAM_PORT="" KEEP_SESSIONS="" CA_PEM="" LAYER=""
  # sbx_resolve_session, sbx_resolve_model, sbx_resolve_egress
  local SESSION_BASE="" SESSION_ID="" MODEL_ENV=() MODEL_URL="" MODEL_PORT=""
  local SCOPE_JSON="" SCOPE_FROM=""
  local NET_ENTRIES=() HOST_PORTS=() NET_SETS=() OPEN_EGRESS=0 PROXY_TRUSTED="" CAPS="" RELAY_SPECS=() MODE_TAG=""
  # from sbx_preflight on
  local S="" IMAGE="" RUNTIME_ARGS=() RELAY_IP="" AGENT_HOME="" OVL_DIR="" OUT_DIR="" GIT_COVERED=() SANDBOX_ARGS=() rc=0

  sbx_parse_args "$@"
  sbx_load_config
  sbx_resolve_session        # --sessions lists them and exits here
  sbx_resolve_model
  sbx_resolve_egress
  sbx_resolve_scope
  sbx_preflight

  # The session id, namespaced per usecase + second + PID: concurrent
  # sessions cannot collide, and sbx_reap_orphans only touches what it made.
  S="${SBX_USECASE}-$(date +%s)-$$"
  NET_NAME="sbx-$S-int"
  SESSION_LOG="$STATE_DIR/logs/$S.jsonl"
  trap sbx_cleanup EXIT
  sbx_reap_orphans

  sbx_build_images
  sbx_start_egress
  sbx_write_scope
  sbx_prepare_home
  sbx_sandbox_args
  sbx_run_sandbox || rc=$?
  sbx_term_restore
  sbx_finish "$rc"
}

# sbx_usage CODE — with CODE 0 the help text on stdout, else a pointer to
# it on stderr; then exit CODE. SBX_COMMAND and SBX_EXAMPLES come from the
# CLI. The details are in README.md.
sbx_usage() {
  if (( ${1:-0} )); then
    echo "Try 'harrbjorn $SBX_COMMAND -h'." >&2
    exit "$1"
  fi
  cat <<EOF
usage: harrbjorn $SBX_COMMAND [options] [--] [command [args...]]

Runs command (default: bash) in an isolated sandbox, with the workdir as
/work. The session reaches the model and nothing else, unless --net opens
it. Details: README.md.

options:
  -w DIR          the workdir (default: the current directory)
  --net LIST      what the session may reach; comma-separated, repeatable:
                  host, *.domain, IP, IP:port; host:PORT (a service on the
                  host); @name (a set, e.g. @dev) or @path (a set file
                  outside the workdir); @all (everything, logged)
  --work MODE     what the sandbox gets of the workdir: overlay (default;
                  the changes come out as a patch), ro, none (both write
                  to /out), rw, rw+git (.git writable too)
  --ro DIR        another directory, read-only at /ro/<its name> (repeatable)
  -p HOST:PORT    send the traffic through an external proxy (Burp)
  --ca-cert FILE  trust an extra CA (repeatable; also SBX_CA_CERTS)
  --resume[=ID]   reuse the HOME of the last (or a given) session
  --sessions      list the workdir's sessions
  --rebuild       rebuild the images
  -h, --help      this help

examples:
$SBX_EXAMPLES
EOF
  exit 0
}

# sbx_parse_args ARGS... — the command line. Sets WORKDIR_ABS, WORK,
# RO_DIRS, NET_ARGS, CA_FILES, REBUILD, RESUME, RESUME_ID, LIST_SESSIONS,
# CMD and, with -p, EXT_PROXY, EXT_HOST and EXT_PORT (as given),
# EXT_FROM_HOST (as the host reaches it) and EXT_TARGET (as the relay
# reaches it). A bad option exits through sbx_usage.
sbx_parse_args() {
  local workdir="" ro_args=() d p
  local -A ro_names=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -w) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          workdir="$2"; shift 2 ;;
      --net) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          NET_ARGS+=("$2"); shift 2 ;;
      -p) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          EXT_PROXY="$2"; shift 2 ;;
      --work) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          WORK="$2"; shift 2 ;;
      --ro) [[ $# -ge 2 ]] || { echo "error: $1 requires an argument" >&2; sbx_usage 1; }
          ro_args+=("$2"); shift 2 ;;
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
  # No command → an interactive bash in the workdir: a bare `harrbjorn code`
  # drops you into a shell (sbx_sandbox_args attaches a terminal when there
  # is one).
  if [[ $# -gt 0 ]]; then CMD=("$@"); else CMD=(bash); fi
  # The workdir defaults to the current directory. It is defined in every
  # --work mode, also none: it keys the session (agent HOME). Its physical
  # path (symlinks resolved): the guard, the session key and the mount must
  # all see the directory that is actually mounted.
  workdir="${workdir:-$PWD}"
  [[ -d "$workdir" ]] || { echo "error: workdir $workdir does not exist" >&2; exit 1; }
  WORKDIR_ABS="$(cd "$workdir" && pwd -P)"
  # --ro: each directory at /ro/<its name> (sbx_ro_mount_args), by its
  # physical path, refused like the workdir (sbx_ro_dir). The same directory
  # twice is one mount; two with the same name are refused.
  for d in ${ro_args[@]+"${ro_args[@]}"}; do
    p="$(sbx_ro_dir "$d" "$HOME" "$SCRIPT_DIR")" || exit 1
    if [[ -n "${ro_names["${p##*/}"]+x}" ]]; then
      [[ "${ro_names["${p##*/}"]}" == "$p" ]] && continue
      echo "error: --ro: $p and ${ro_names["${p##*/}"]} would both be /ro/${p##*/}" >&2
      exit 1
    fi
    ro_names["${p##*/}"]="$p"
    RO_DIRS+=("$p")
  done
  # -p host:port (see sbx_start_egress). The host checks use the address as
  # given (host.containers.internal only exists inside container nets); the
  # relay reaches host loopback through host.containers.internal.
  if [[ -n "$EXT_PROXY" ]]; then
    EXT_HOST="${EXT_PROXY%:*}"; EXT_PORT="${EXT_PROXY##*:}"
    EXT_HOST="${EXT_HOST#[}"; EXT_HOST="${EXT_HOST%]}"
    if [[ -z "$EXT_HOST" || "$EXT_PROXY" != *":"* || ! "$EXT_PORT" =~ ^[0-9]+$ ]] \
       || ! (( EXT_PORT >= 1 && EXT_PORT <= 65535 )); then
      echo "error: -p: bad proxy '$EXT_PROXY' (need host:port, port 1-65535)" >&2
      sbx_usage 1
    fi
    EXT_FROM_HOST="$EXT_HOST:$EXT_PORT"
    [[ "$EXT_HOST" == *:* ]] && EXT_FROM_HOST="[$EXT_HOST]:$EXT_PORT"
    EXT_TARGET="$EXT_HOST"
    case "$EXT_HOST" in
      localhost|127.0.0.1|::1) EXT_TARGET="host.containers.internal" ;;
      *:*) EXT_TARGET="[$EXT_HOST]" ;;
    esac
  fi
}

# sbx_load_config — .env and the settings. Reads EXT_PROXY, CA_FILES and
# WORKDIR_ABS. Sets MEMORY, CPUS, PIDS, HOST_NOFILE, LOCALE, RUNTIME,
# UPSTREAM_PORT, KEEP_SESSIONS, CA_PEM (every extra CA, as PEM) and LAYER.
sbx_load_config() {
  # Settings come from the environment (also the CLI's presets, such as
  # SBX_PIDS for security) and .env; .env wins, and the defaults here fill in
  # what neither sets.
  if [[ -f "$SCRIPT_DIR/.env" ]]; then
    set -a; source "$SCRIPT_DIR/.env"; set +a
  fi
  MEMORY="${SBX_MEMORY:-4g}"
  CPUS="${SBX_CPUS:-2}"
  PIDS="${SBX_PIDS:-1024}"
  HOST_NOFILE="$(ulimit -Hn)"   # the containers' nofile limits derive from it (sbx_nofile_args)
  # The terminal locale, injected as -e LANG so the host keyboard's
  # multi-byte UTF-8 (å/ø/æ) works in interactive mode (the image defaults to
  # the same). It must be a locale the image generated: nb_NO.UTF-8 (default)
  # or en_US.UTF-8. It is not derived from the host on purpose (a C host
  # would quietly break it again).
  LOCALE="${SBX_LOCALE:-nb_NO.UTF-8}"
  RUNTIME="${SBX_RUNTIME:-krun}"        # checked in sbx_preflight
  # Open egress is --net @all, a choice per session — never env: an exported
  # SBX_OPEN_NETWORK from one session must not quietly open another.
  if [[ -n "${SBX_OPEN_NETWORK+x}" ]]; then
    echo "warn: SBX_OPEN_NETWORK is ignored; egress follows --net (open egress: --net @all)." >&2
  fi
  # -p: the port harrbjorn's proxy is published on as the external proxy's
  # upstream. Fixed (the external proxy's upstream setting is static), so one
  # -p session at a time per port.
  UPSTREAM_PORT="${SBX_UPSTREAM_PORT:-3129}"
  if [[ -n "$EXT_PROXY" ]]; then
    if [[ ! "$UPSTREAM_PORT" =~ ^[0-9]{1,5}$ ]] || ! (( UPSTREAM_PORT >= 1 && UPSTREAM_PORT <= 65535 )); then
      echo "error: SBX_UPSTREAM_PORT must be a port 1-65535 (got '$UPSTREAM_PORT')." >&2
      exit 1
    fi
  fi
  KEEP_SESSIONS="${SBX_KEEP_SESSIONS:-10}"
  if [[ ! "$KEEP_SESSIONS" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: SBX_KEEP_SESSIONS must be a positive integer (got '$KEEP_SESSIONS')." >&2
    exit 1
  fi
  # What extends the usecase's image, SBX_<COMMAND>_EXTEND_IMAGE
  # (SBX_CODE_EXTEND_IMAGE, SBX_SECURITY_EXTEND_IMAGE): a directory with a
  # Dockerfile, built as a layer on top of the usecase's image
  # (sbx_build_images). It is a build input the host builds with network, so
  # it is kept apart from the workdir, where the agent writes.
  local layer_var="SBX_${SBX_COMMAND^^}_EXTEND_IMAGE" old_var="SBX_EXTEND_${SBX_COMMAND^^}_IMAGE"
  # The old name is refused, not ignored: the session would quietly run
  # without its layer.
  if [[ -n "${!old_var:-}" ]]; then
    echo "error: $old_var is renamed $layer_var (env/.env)." >&2
    exit 1
  fi
  if [[ -n "${!layer_var:-}" ]]; then
    if [[ ! -f "${!layer_var}/Dockerfile" ]]; then
      echo "error: $layer_var: no Dockerfile in ${!layer_var}" >&2
      exit 1
    fi
    LAYER="$(realpath -- "${!layer_var}")"
    if _sbx_under "$LAYER" "$WORKDIR_ABS"; then
      echo "error: $layer_var: $LAYER lies inside the workdir ($WORKDIR_ABS), where the agent writes; keep it outside." >&2
      exit 1
    elif _sbx_under "$WORKDIR_ABS" "$LAYER"; then
      echo "error: $layer_var: $LAYER contains the workdir ($WORKDIR_ABS), where the agent writes; keep it outside." >&2
      exit 1
    fi
  fi
  # Extra CAs: SBX_CA_CERTS (colon-separated) + --ca-cert, e.g. the root of a
  # TLS-inspecting middlebox. For the image builds (sbx_build_image) and the
  # sandbox (sbx-init.sh builds a combined bundle); not for the proxy, which
  # only tunnels TLS.
  local files=()
  if [[ -n "${SBX_CA_CERTS:-}" ]]; then IFS=: read -r -a files <<< "$SBX_CA_CERTS"; fi
  files+=(${CA_FILES[@]+"${CA_FILES[@]}"})
  if (( ${#files[@]} )); then
    CA_PEM="$(sbx_ca_pem "${files[@]}")" || exit 1
    echo ">> extra CA: $(grep -c -- '-----BEGIN CERTIFICATE-----' <<< "$CA_PEM") certificate(s) from ${files[*]}"
  fi
}

# sbx_resolve_session — which session. Reads WORKDIR_ABS, LIST_SESSIONS,
# RESUME and RESUME_ID. Sets SESSION_BASE (the workdir's key directory,
# sbx_agent_home) and, with --resume, SESSION_ID (a new session gets its id
# in sbx_prepare_home). --sessions lists the sessions and exits.
sbx_resolve_session() {
  local listing=""
  # The workdir is the sandbox's view of the host (writable with --work rw),
  # so it must not contain anything the host runs or trusts. Every mode.
  sbx_check_workdir "$WORKDIR_ABS" "$HOME" "$SCRIPT_DIR" || exit 1
  # One HOME per session (see sbx_session_touch): without --resume the
  # session gets a fresh HOME, so earlier sessions cannot affect it;
  # --resume[=ID] reuses one as it was.
  SESSION_BASE="$(sbx_agent_home "$STATE_DIR" "$SBX_USECASE" "$WORKDIR_ABS")"
  sbx_check_agent_home "$STATE_DIR" "$SESSION_BASE" || exit 1
  if (( LIST_SESSIONS )); then
    [[ -d "$SESSION_BASE" ]] && listing="$(sbx_session_list "$SESSION_BASE")"
    if [[ -n "$listing" ]]; then
      echo "sessions for $SBX_USECASE in $WORKDIR_ABS (most recent first; resume with --resume or --resume=ID):"
      printf '%s\n' "$listing"
    else
      echo "no sessions for $SBX_USECASE in $WORKDIR_ABS"
    fi
    exit 0
  fi
  (( RESUME )) || return 0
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
}

# The model comes from env/.env, never from the repo (it is public):
# SBX_MODEL_BASE_URL (OpenAI-compatible, e.g. vLLM's .../v1), SBX_MODEL,
# SBX_MODEL_API_KEY and optional SBX_MODEL_CONTEXT_WINDOW /
# SBX_MODEL_MAX_TOKENS / SBX_MODEL_REASONING_EFFORT /
# SBX_MODEL_COMPACTION_RESERVE. sbx-init.sh writes pi's models.json and
# settings.json from them.
SBX_MODEL_VARS=(SBX_MODEL SBX_MODEL_API_KEY SBX_MODEL_CONTEXT_WINDOW SBX_MODEL_MAX_TOKENS
                SBX_MODEL_REASONING_EFFORT SBX_MODEL_COMPACTION_RESERVE)

# sbx_resolve_model — the model from SBX_MODEL_* (env/.env, see
# SBX_MODEL_VARS), or the usecase's own SBX_<COMMAND>_MODEL_*
# (SBX_CODE_MODEL_*, SBX_SECURITY_MODEL_*) when its base URL is set: then
# all of it comes from that group and nothing from SBX_MODEL_*, so the
# shared key never goes to another endpoint. The sandbox sees either as
# SBX_MODEL_*; sbx-init.sh writes pi's models.json and settings.json from
# them. Sets MODEL_ENV (NAME=VALUE for the sandbox), MODEL_URL (the base URL
# as the sandbox sees it: loopback is pointed at the host through
# host.containers.internal) and MODEL_PORT (its port when that is on the
# host — a trusted host port, never an allowlist entry; else empty). The
# values never go on podman's command line (visible in ps): see
# sbx_run_sandbox.
sbx_resolve_model() {
  local n v src=SBX_MODEL own="SBX_${SBX_COMMAND^^}_MODEL" url
  url="${own}_BASE_URL"
  if [[ -n "${!url:-}" ]]; then
    src="$own"
  else
    # A group without its base URL would quietly run on the shared model.
    for n in "${SBX_MODEL_VARS[@]}"; do
      v="${n/#SBX_MODEL/$own}"
      if [[ -n "${!v:-}" ]]; then
        echo "error: $v is set, but not $url: $SBX_COMMAND's own model (${own}_*) needs its base URL." >&2
        exit 1
      fi
    done
  fi
  url="${src}_BASE_URL"
  if [[ -z "${!url:-}" ]]; then
    # No model is required: a sandbox for bash, or pi logged in to a
    # provider of its own (open it with --net), works without one.
    echo "warn: no SBX_MODEL_BASE_URL or ${own}_BASE_URL (env/.env); pi gets no model settings." >&2
    return 0
  fi
  MODEL_URL="$(sbx_model_url "${!url}")"
  MODEL_ENV+=("SBX_MODEL_BASE_URL=$MODEL_URL")
  for n in "${SBX_MODEL_VARS[@]}"; do
    v="${n/#SBX_MODEL/$src}"
    if [[ -n "${!v:-}" ]]; then MODEL_ENV+=("$n=${!v}"); fi
  done
  MODEL_PORT="$(sbx_trusted_model_port "$MODEL_URL")"
  echo ">> model: ${!src:-?} at $MODEL_URL"
}

# sbx_resolve_egress — what the session may reach. Reads WORKDIR_ABS,
# NET_ARGS, MODEL_URL, MODEL_PORT, WORK, RO_DIRS, RESUME, SESSION_BASE,
# SESSION_ID, EXT_PROXY, EXT_PORT, EXT_TARGET and UPSTREAM_PORT. Sets
# NET_ENTRIES (the allowlist), HOST_PORTS, NET_SETS, OPEN_EGRESS,
# PROXY_TRUSTED (the trusted host ports, comma-separated
# host.containers.internal:PORT), CAPS (sbx_caps_lines), RELAY_SPECS (-p)
# and MODE_TAG (for the log lines).
sbx_resolve_egress() {
  local model_net="" entries=() e p specs old_caps widened
  sbx_resolve_net "$WORKDIR_ABS" NET_ENTRIES HOST_PORTS OPEN_EGRESS NET_SETS \
    ${NET_ARGS[@]+"${NET_ARGS[@]}"} || exit 1
  if (( OPEN_EGRESS )); then
    MODE_TAG=", open network"
    echo "warn: open egress (--net @all): every destination is reachable — public, private (LAN, VPN), loopback and link-local, the host on every port included (logged)." >&2
  fi
  if [[ -n "$EXT_PROXY" ]]; then MODE_TAG+=", external proxy"; fi

  # The model endpoint is always open, and never a --net item: a local
  # model server is a trusted host port, a remote base URL opens its host
  # (sbx_model_entries). Moot with @all; no base URL opens nothing.
  if [[ -n "$MODEL_PORT" ]]; then
    model_net="host.containers.internal:$MODEL_PORT"
    PROXY_TRUSTED="$model_net"
  elif (( OPEN_EGRESS )); then
    model_net="(open egress)"
  elif [[ -n "$MODEL_URL" ]]; then
    mapfile -t entries < <(sbx_model_entries "$MODEL_URL")
    for e in ${entries[@]+"${entries[@]}"}; do
      _sbx_has "$e" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"} || NET_ENTRIES+=("$e")
    done
    model_net="${entries[*]-}"
  fi
  echo ">> net: ${NET_ARGS[*]:-(model only)}; model endpoint: ${model_net:-n/a}"
  if (( ${#NET_SETS[@]} )); then echo ">> net sets: ${NET_SETS[*]}"; fi

  # --net host:PORT: services on the host (test instances, e.g. 8080), each a
  # trusted host port. Without @all (which reaches everything) the host is
  # reachable through these and the model port only.
  for p in ${HOST_PORTS[@]+"${HOST_PORTS[@]}"}; do
    case ",$PROXY_TRUSTED," in
      *",host.containers.internal:$p,"*) ;;
      *) PROXY_TRUSTED="${PROXY_TRUSTED:+$PROXY_TRUSTED,}host.containers.internal:$p" ;;
    esac
  done
  if (( ${#HOST_PORTS[@]} )); then echo ">> host ports: ${HOST_PORTS[*]} (via host.containers.internal)"; fi

  # What this session gets, recorded with its HOME (sbx_prepare_home).
  # Resuming a HOME with more than it has had is allowed, with a warning:
  # whatever an earlier session planted in it gets the new capabilities too.
  CAPS="$(sbx_caps_lines "$WORK" "$OPEN_EGRESS" "$PROXY_TRUSTED" \
    "$(printf '%s\n' ${RO_DIRS[@]+"${RO_DIRS[@]}"})" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"})"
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

  if [[ -n "$EXT_PROXY" ]]; then
    specs="$(sbx_relay_specs "$EXT_PORT" "$EXT_TARGET" "$PROXY_TRUSTED")" || exit 1
    mapfile -t RELAY_SPECS <<< "$specs"
    echo ">> external proxy: $EXT_PROXY via relay (${RELAY_SPECS[*]}); its upstream: harrbjorn's proxy on 127.0.0.1:$UPSTREAM_PORT"
  fi
}

# sbx_resolve_scope — the agent's scope file (security only; lib/scope.sh):
# the targets and the exclusions the --net set files carry (exclude-host,
# exclude-path). Reads WORKDIR_ABS, NET_ARGS, NET_SETS, OPEN_EGRESS and
# SBX_NET_EXCL_* (set by sbx_resolve_egress). Sets SCOPE_JSON and
# SCOPE_FROM. Other usecases refuse the directives. Nothing is written yet
# (sbx_write_scope).
sbx_resolve_scope() {
  local targets=() ex_h=(${SBX_NET_EXCL_HOSTS[@]+"${SBX_NET_EXCL_HOSTS[@]}"})
  local ex_p=(${SBX_NET_EXCL_PATHS[@]+"${SBX_NET_EXCL_PATHS[@]}"}) s
  if [[ "$SBX_COMMAND" != security ]]; then
    if (( ${#ex_h[@]} + ${#ex_p[@]} )); then
      echo "error: exclude-host/exclude-path in a --net set file are for 'harrbjorn security' only." >&2; exit 1
    fi
    return 0
  fi
  sbx_scope_targets "$WORKDIR_ABS" targets ${NET_ARGS[@]+"${NET_ARGS[@]}"} || exit 1
  SCOPE_JSON="$(sbx_scope_json "${#ex_h[@]}" "${#ex_p[@]}" ${ex_h[@]+"${ex_h[@]}"} ${ex_p[@]+"${ex_p[@]}"} ${targets[@]+"${targets[@]}"})" || exit 1
  [[ -n "$SCOPE_JSON" ]] || { echo "error: could not generate the scope file." >&2; exit 1; }
  for s in ${NET_SETS[@]+"${NET_SETS[@]}"}; do SCOPE_FROM+="${SCOPE_FROM:+, }${s%% *}"; done
  if (( OPEN_EGRESS )); then
    echo "warn: scope: --net @all names no hosts, so /etc/harrbjorn/scope.json restricts nothing: everything is reachable." >&2
  fi
}

# sbx_write_scope — SCOPE_JSON to the session's SCOPE_FILE (mounted ro, see
# sbx_sandbox_args) and a log line. Reads S, SCOPE_JSON and SCOPE_FROM.
# Fail-closed: security without a written file stops here.
sbx_write_scope() {
  [[ "$SBX_COMMAND" == security ]] || return 0
  sbx_scope_write "$SCOPE_JSON" || { echo "error: could not write the scope file; refusing to start without it." >&2; exit 1; }
  python3 -I -c '
import json, sys
d = json.load(sys.stdin)
print(">> scope: %d hosts, %d excluded host patterns, %d excluded paths (from %s)"
      % (len(d["hosts"]), len(d["excluded_hosts"]), len(d["excluded_paths"]), sys.argv[1]))
' "${SCOPE_FROM:-command line}" <<< "$SCOPE_JSON" || exit 1
}

# sbx_preflight — the host is ready: something answers at the external proxy
# (-p), podman runs rootless and the runtime is usable. Reads EXT_PROXY,
# EXT_HOST, EXT_PORT and RUNTIME. Sets RUNTIME_ARGS.
sbx_preflight() {
  # Fail-closed: no fallback when nothing answers at the external proxy.
  if [[ -n "$EXT_PROXY" ]] && ! sbx_tcp_probe "$EXT_HOST" "$EXT_PORT"; then
    echo "error: -p: no forward proxy answering at $EXT_PROXY (fail-closed: no fallback, session not started)." >&2
    exit 1
  fi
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
  sbx_check_runtime "$RUNTIME" || exit 1
  RUNTIME_ARGS=(--runtime "$RUNTIME")
  echo ">> runtime: $RUNTIME"
}

# sbx_build_images — the session's images, built when missing (all of them
# with --rebuild); the usecase's layer (LAYER) on top of its image every
# session. Reads S, CA_PEM, REBUILD, LAYER and EXT_PROXY. Sets IMAGE, the
# image the sandbox runs: the layer's, else the usecase's. The extra CAs go
# to the builds in BUILD_CA, removed again right after.
sbx_build_images() {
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
  IMAGE="$SBX_IMAGE"
  if [[ -n "$LAYER" ]]; then
    IMAGE="${SBX_IMAGE%:*}-extended:latest"
    sbx_build_layer "$IMAGE" "$SBX_IMAGE" "$LAYER" "$BUILD_CA"
  fi
  # Smokescreen always (with -p as the external proxy's upstream); the relay
  # only with -p.
  sbx_build_image harrbjorn/sbx-proxy:latest proxy "$REBUILD" "$BUILD_CA"
  if [[ -n "$EXT_PROXY" ]]; then
    sbx_build_image harrbjorn/sbx-relay:latest relay "$REBUILD" "$BUILD_CA"
  fi
  if [[ -n "$BUILD_CA" ]]; then rm -f "$BUILD_CA"; BUILD_CA=""; fi
}

# sbx_start_egress — the session's network and its only way out. Reads S,
# RUNTIME, HOST_NOFILE, OPEN_EGRESS, PROXY_TRUSTED, NET_ENTRIES and, with -p,
# EXT_PROXY, EXT_FROM_HOST, RELAY_SPECS and UPSTREAM_PORT. Sets PROXY_NAME,
# RELAY_NAME and RELAY_IP.
#
# The network is always --internal: the sandbox has no route anywhere. Its
# way out is harrbjorn's proxy, or with -p host:port a relay to an external
# forward proxy (e.g. Burp Suite) whose upstream is harrbjorn's proxy:
# sandbox → relay → external proxy → Smokescreen → target, so the allowlist
# holds as without -p. Proxy env vars are only a hint a hostile agent
# ignores, so the "no raw egress" layer must not depend on them: the relay
# forwards to the external proxy, the model server and the host ports,
# nothing else. Fail-closed: when nothing answers at the external proxy the
# session never gets here (sbx_preflight), and when it does not send on to
# Smokescreen (sbx_burp_chained) the session stops before the sandbox starts.
sbx_start_egress() {
  $PODMAN network create --internal "$NET_NAME" >/dev/null
  PROXY_NAME="sbx-$S-proxy"
  if [[ -z "$EXT_PROXY" ]]; then
    sbx_proxy_config "$S" "$OPEN_EGRESS" "$PROXY_TRUSTED" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"} || exit 1
    sbx_start_proxy "$S" "$RUNTIME" "$HOST_NOFILE" "$OPEN_EGRESS"
    return 0
  fi
  RELAY_NAME="sbx-$S-relay"
  sbx_start_relay "$RUNTIME" "${RELAY_SPECS[@]}"
  RELAY_IP="$(sbx_container_ip "$RELAY_NAME" "$NET_NAME")"
  # The trusted host ports go through the relay only, never through
  # Smokescreen.
  sbx_proxy_config "$S" "$OPEN_EGRESS" "" ${NET_ENTRIES[@]+"${NET_ENTRIES[@]}"} || exit 1
  sbx_start_proxy "$S" "$RUNTIME" "$HOST_NOFILE" "$OPEN_EGRESS" "$UPSTREAM_PORT"
  if ! sbx_burp_chained "$PROXY_NAME" "$EXT_FROM_HOST"; then
    echo "error: -p: $EXT_PROXY does not send requests on to harrbjorn's proxy (canary never arrived). Make it the external proxy's upstream — in Burp: Settings > Network > Connections > Upstream proxy servers: destination host *, proxy 127.0.0.1:$UPSTREAM_PORT. Fail-closed: session not started." >&2
    exit 1
  fi
  echo ">> external proxy sends on to harrbjorn's proxy (canary seen)"
}

# sbx_prepare_home — the session's directories on the host. Reads S,
# SESSION_BASE, CAPS, KEEP_SESSIONS, RESUME, WORK and WORKDIR_ABS. Sets
# SESSION_ID (for a new session), AGENT_HOME, and OVL_DIR + OVL_PENDING
# (--work overlay), OUT_DIR (--work ro and none) or GIT_COVERED (--work
# rw), and GIT_PENDING (rw, ro, none).
#
# Claude Code and pi keep their state in HOME (settings, transcripts,
# caches). It lives on the host so a session can be resumed; the rest of the
# container filesystem stays read-only. keep-id maps container uid 1000 to
# this user's host uid, so no chown is needed. A new session's HOME is
# created empty, a resumed one is reused as is; sessions sit side by side
# below the workdir's key and each mounts only its own (sbx_agent_home).
#
# The interactive state of Claude Code (onboarding, the /work trust dialog,
# the approved API key, the permission mode) is seeded by the image's init
# step (code/sbx-init.sh) INSIDE the container — never by a host process.
# Between runs the agent owns its HOME and can plant symlinks in it (e.g.
# $HOME/.claude -> /work/...); a host-side seeder would follow them and write
# wherever they point. The host-side touches here (mkdir/chmod, the session
# index and lock files, removing pruned sessions) are safe: they happen in
# the key directory, which is never mounted (only <key>/<session> is; the
# workdir guard refuses workdirs at, above or inside the repo), rm does not
# follow links inside a HOME, and sbx_check_agent_home refuses symlinks along
# the path.
sbx_prepare_home() {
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
  sbx_session_prune "$SESSION_BASE" "$KEEP_SESSIONS"
  if (( RESUME )); then echo ">> session: $SESSION_ID (resumed)"; else echo ">> session: $SESSION_ID (new)"; fi

  # --work: the overlay's per-session directory (sbx_overlay_finish) or the
  # session's /out (sbx_out_finish); see sbx_mount_args.
  case "$WORK" in
    overlay)
      OVL_DIR="$STATE_DIR/overlay/$S"
      mkdir -p "$OVL_DIR/up" "$OVL_DIR/wk" "$OVL_DIR/out"
      chmod 0700 "$OVL_DIR"
      OVL_PENDING="$OVL_DIR"
      ;;
    ro|none)
      OUT_DIR="$STATE_DIR/out/$S"
      mkdir -p "$OUT_DIR"
      chmod 0700 "$OUT_DIR"
      GIT_PENDING="$OUT_DIR"
      ;;
    rw)
      _sbx_read0 GIT_COVERED < <(sbx_git_covered "$WORKDIR_ABS")
      GIT_PENDING="$WORKDIR_ABS"
      ;;
    rw+git)
      if [[ -d "$WORKDIR_ABS/.git" && ! -L "$WORKDIR_ABS/.git" ]]; then
        echo "warn: --work rw+git: the agent can write .git (hooks, config); git run on the host in $WORKDIR_ABS will execute what it plants." >&2
      fi
      ;;
  esac
}

# sbx_sandbox_args — the sandbox's `podman run` arguments, without side
# effects. Reads S, SCOPE_FILE, RUNTIME_ARGS, PROXY_NAME, RELAY_NAME, RELAY_IP,
# EXT_PROXY, EXT_PORT, WORK, WORKDIR_ABS, OVL_DIR, OUT_DIR, GIT_COVERED,
# RO_DIRS, AGENT_HOME, MODEL_ENV, CA_PEM, LOCALE, PIDS, MEMORY, CPUS,
# RUNTIME, HOST_NOFILE, IMAGE and CMD. Sets SANDBOX_ARGS.
sbx_sandbox_args() {
  local t=-i rec scope_mount=() mounts=() ro_mounts=() proxy_env=() model_env=() limits=()
  # -i always, so stdin reaches the container; -t only with a TTY.
  [[ -t 0 && -t 1 ]] && t=-it
  _sbx_read0 mounts < <(sbx_mount_args "$WORK" "$WORKDIR_ABS" "$OVL_DIR" "$OUT_DIR" ${GIT_COVERED[@]+"${GIT_COVERED[@]}"})
  _sbx_read0 ro_mounts < <(sbx_ro_mount_args ${RO_DIRS[@]+"${RO_DIRS[@]}"})
  sbx_scope_check || exit 1
  _sbx_read0 scope_mount < <(sbx_scope_mount_args)
  _sbx_read0 limits < <(sbx_nofile_args "$RUNTIME" "$HOST_NOFILE")
  if [[ -n "$EXT_PROXY" ]]; then
    _sbx_read0 proxy_env < <(sbx_proxy_env "http://$RELAY_NAME:$EXT_PORT" "$RELAY_IP")
  else
    _sbx_read0 proxy_env < <(sbx_proxy_env "http://$PROXY_NAME:$PROXY_PORT")
  fi
  # Bare -e NAME: podman copies the value from its own environment.
  for rec in ${MODEL_ENV[@]+"${MODEL_ENV[@]}"}; do model_env+=(-e "${rec%%=*}"); done
  # tmpfs mounts need no uid=/gid=: keep-id makes container 1000 == host
  # 1000, and rootless podman rejects uid=/gid= options anyway. PI_*: no
  # install telemetry and no pi.dev version check for pi; model-catalog
  # refreshes stay possible and go through the proxy.
  SANDBOX_ARGS=(
    --rm "$t" --name "sbx-$S"
    "${RUNTIME_ARGS[@]}"
    --userns=keep-id:uid=1000,gid=1000
    --network "$NET_NAME"
    --user 1000:1000
    "${mounts[@]}" ${ro_mounts[@]+"${ro_mounts[@]}"} ${scope_mount[@]+"${scope_mount[@]}"} -v "$AGENT_HOME:/home/agent:z" -w /work
    ${model_env[@]+"${model_env[@]}"}
    ${CA_PEM:+-e SBX_EXTRA_CA_PEM}
    "${proxy_env[@]}"
    -e HOME=/home/agent
    -e LANG="$LOCALE"
    -e DISABLE_TELEMETRY=1 -e DO_NOT_TRACK=1 -e DISABLE_AUTOUPDATER=1
    -e PI_TELEMETRY=0 -e PI_SKIP_VERSION_CHECK=1
    --read-only
    --tmpfs /tmp:size=1g,mode=1777
    --tmpfs /var/tmp:size=256m,mode=1777
    --cap-drop ALL --security-opt no-new-privileges:true
    --pids-limit "$PIDS" --memory "$MEMORY" --cpus "$CPUS"
    "${limits[@]}"
    "$IMAGE" "${CMD[@]}"
  )
}

# sbx_run_sandbox — run the sandbox and return its exit status. Reads
# SANDBOX_ARGS, MODEL_ENV and CA_PEM, and for the log lines RO_DIRS, IMAGE,
# WORKDIR_ABS, WORK, AGENT_HOME, CMD and MODE_TAG. MODEL_ENV and the extra CAs are exported in
# a subshell, into this podman process only (the subshell resets the traps,
# so the session cleanup still runs once, in sbx_main's shell).
sbx_run_sandbox() {
  local d
  for d in ${RO_DIRS[@]+"${RO_DIRS[@]}"}; do echo ">> ro: $d at /ro/${d##*/}"; done
  echo ">> sandbox [$SBX_USECASE]: image=$IMAGE workdir=$WORKDIR_ABS work=$WORK agent_home=$AGENT_HOME cmd=${CMD[*]}${MODE_TAG}"
  (
    if (( ${#MODEL_ENV[@]} )); then export "${MODEL_ENV[@]}"; fi
    if [[ -n "$CA_PEM" ]]; then export SBX_EXTRA_CA_PEM="$CA_PEM"; fi
    $PODMAN run "${SANDBOX_ARGS[@]}"
  )
}

# sbx_term_restore — right after the sandbox, before harrbjorn writes
# again. With -t the sandbox's output went straight to the terminal, and the
# state it left there (hidden or same-colour text, a scroll region, the
# alternate screen, charsets, mouse and keyboard modes) would apply to
# everything after it. Undone with a soft reset (DECSTR), after leaving the
# alternate screen (saving the cursor first, so this is a no-op on the
# normal screen), plus the container context VTE terminals keep for new
# tabs (OSC 777). Input still queued for the terminal (e.g. late replies to
# terminal queries) is dropped, so the shell never reads it as keystrokes.
# Only on a terminal; python3 is already required (lib/policy.py).
sbx_term_restore() {
  if [[ -t 1 ]]; then printf '\e7\e[?1049l\e[!p\e]777;container;pop;;\a'; fi
  if [[ -t 0 ]]; then
    python3 -I -c 'import termios; termios.tcflush(0, termios.TCIFLUSH)' 2>/dev/null || true
  fi
}

# sbx_finish RC — after the sandbox: where its output ends, how to resume
# the session, the overlay's patch (sbx_overlay_finish) or what the agent
# left in /out (sbx_out_finish), and the .git entries it created in the
# workdir (rw) or /out (sbx_new_git). Reads SESSION_ID, WORK, RUNTIME,
# OVL_DIR, WORKDIR_ABS, S, OUT_DIR and GIT_COVERED; clears GIT_PENDING.
# Returns RC, the sandbox's exit status, or 1 when the agent succeeded but
# its patch could not be built.
sbx_finish() {
  local rc="$1"
  echo ">> sandbox exited (status $rc)" >&2
  echo ">> session $SESSION_ID kept: resume with --resume (most recent) or --resume=$SESSION_ID" >&2
  if [[ "$WORK" == overlay ]]; then
    sbx_overlay_finish "$RUNTIME" "$OVL_DIR" "$WORKDIR_ABS" "$STATE_DIR/overlay/$S.patch" \
      || { (( rc )) || rc=1; }
  fi
  if [[ "$WORK" == rw ]]; then
    sbx_new_git "$WORKDIR_ABS" "$S" ${GIT_COVERED[@]+"${GIT_COVERED[@]}"}
  fi
  if [[ -n "$OUT_DIR" ]]; then
    sbx_new_git "$OUT_DIR" "$S"
    sbx_out_finish "$OUT_DIR"
  fi
  GIT_PENDING=""
  return "$rc"
}
