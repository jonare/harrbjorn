# lib/session.sh — sessions: the agent HOME per session, the index, the
# lock, pruning and the capabilities a HOME has had. Sourced by
# lib/sandbox.sh.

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

# ---------------------------------------------- sessions (one HOME each)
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

# -------------------------------------------------- capabilities (.caps)
# A HOME carries whatever its sessions left in it — also what a target
# planted (prompt injection, hooks, tools). <base>/.<ID>.caps records the
# union of the capabilities the HOME has had, one per line:
#   work MODE     --work mode
#   open          --net @all
#   host PORT     trusted host port (model server, host:PORT)
#   net ENTRY     allowlist entry (--net, model endpoint)
#   ro DIR        --ro directory
# A --resume that gives the HOME more than that is warned about
# (sbx_caps_widened), not refused. Written like the index: a fresh mktemp
# file renamed into place, never through a link; only well-formed lines
# are read back.
SBX_CAPS_LINE_RE='^(work (none|ro|overlay|rw|rw\+git)|open|host [0-9]{1,5}|net [^[:space:]]+|ro /.*)$'

# sbx_caps_lines WORK OPEN TRUSTED_CSV RO [ENTRY...] — the session's
# capabilities as sorted .caps lines. RO: the --ro directories, one per
# line (sbx_ro_dir refuses a newline in one).
sbx_caps_lines() {
  local work="$1" open="$2" trusted="$3" ro="$4" t e; shift 4
  {
    echo "work $work"
    if (( open )); then echo open; fi
    IFS=',' read -r -a t <<< "$trusted"
    for e in ${t[@]+"${t[@]}"}; do [[ -n "$e" ]] && echo "host ${e##*:}"; done
    while IFS= read -r e; do [[ -n "$e" ]] && echo "ro $e"; done <<< "$ro"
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
# rw < rw+git), @all, host:PORT, entries and --ro directories (ro DIR) not
# recorded. After @all every entry and host port is already covered (@all
# reaches everything).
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
      "ro "*) echo "$line" ;;
      "host "*|"net "*)
        grep -qxF open <<< "$old" && continue   # @all reaches everything
        if [[ "$line" == "host "* ]]; then echo "host:${line#host }"; else echo "${line#net }"; fi ;;
    esac
  done <<< "$new"
  return 0
}
