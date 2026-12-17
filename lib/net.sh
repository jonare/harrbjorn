# lib/net.sh — the network capability (--net), set files and URL helpers.
# Sourced by lib/sandbox.sh.

# ----------------------------------------------------------------- --net
# --net LIST (repeatable, comma-separated) is the session's network
# capability. Without it only the model endpoint is open
# (sbx_resolve_egress, sbx_model_entries). Items:
#   host, *.domain, IP, IP:port, [IPv6]:port — allowlist entries (format:
#     README «Network»; validated by lib/policy.py)
#   host:PORT — a host port, reached via host.containers.internal
#   @name     — a set: ~/.config/harrbjorn/net/<name>, else net/<name> here
#   @path     — a set from a file (the item contains '/')
#   @all      — open egress; combines only with host:PORT
# A set file holds the same items, any number per line ('#' comments),
# except @all and @path, so what is opened beyond named sets shows on the
# command line. A set file may also hold directives, one per line, for the
# security usecase's scope file (lib/scope.sh); they open nothing and never
# reach the proxy's allowlist:
#   exclude-host GLOB  — a host to observe only, not test (case-insensitive,
#                        '*' matches anything, dots included)
#   exclude-path GLOB  — a path never to request (starts with '/' or '*')
# They are collected from every set file read, included sets too, into
# SBX_NET_EXCL_HOSTS and SBX_NET_EXCL_PATHS (set by sbx_resolve_net). Not
# allowed on the command line. No set file may lie inside the workdir: the agent writes
# there and could widen the next session. Widening is command-line only,
# never env/.env.
SBX_NET_EXCL_HOSTS=() SBX_NET_EXCL_PATHS=()
SBX_NET_NAME_RE='^[A-Za-z0-9_][A-Za-z0-9._-]*$'

# sbx_resolve_net WORKDIR ENTRIES PORTS OPEN SETS ITEM... — resolve the
# --net ITEMs into the caller's variables named ENTRIES (array: allowlist
# entries), PORTS (array: host ports), OPEN (1 with @all, else 0) and SETS
# (array: "@set (file)" for each set read). Fails with a message on a bad
# item.
sbx_resolve_net() {
  local -n _rn_entries="$2" _rn_ports="$3" _rn_open="$4" _rn_sets="$5"
  local wd i from where p f real line other=0 seen=() lineno rc
  local todo=() todo_from=() add=() add_from=()
  wd="$(realpath -m -- "$1")"; shift 5
  _rn_entries=() _rn_ports=() _rn_open=0 _rn_sets=()
  SBX_NET_EXCL_HOSTS=() SBX_NET_EXCL_PATHS=()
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
      exclude-*)
        echo "error: $where: '$i': directives (exclude-host, exclude-path) are allowed in set files only." >&2; return 1 ;;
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
    lineno=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      lineno=$((lineno + 1))
      line="${line%%#*}"
      rc=0; _sbx_net_directive "$f:$lineno" "$line" || rc=$?
      if (( rc == 2 )); then return 1; elif (( rc == 0 )); then continue; fi
      while IFS= read -r p; do add+=("$p"); add_from+=("$f"); done < <(_sbx_net_split "$line")
    done < "$f"
    todo=(${add[@]+"${add[@]}"} ${todo[@]+"${todo[@]}"})
    todo_from=(${add_from[@]+"${add_from[@]}"} ${todo_from[@]+"${todo_from[@]}"})
  done
  if (( _rn_open && other )); then
    echo "error: --net @all opens every public destination; it combines only with host:PORT." >&2
    return 1
  fi
}

# _sbx_net_directive WHERE LINE — handle LINE (a set file line, comment
# removed) when it is a directive: 0 handled (collected into
# SBX_NET_EXCL_HOSTS / SBX_NET_EXCL_PATHS), 1 not a directive, 2 an invalid
# or unknown directive (said on stderr, with WHERE = file:line). A directive
# is a hyphenated lowercase word followed by an argument, or any word
# starting with 'exclude-'.
_sbx_net_directive() {
  local line="$2" name arg
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
  name="${line%%[[:space:]]*}"
  arg="${line#"$name"}"; arg="${arg#"${arg%%[![:space:]]*}"}"
  if [[ ! "$name" =~ ^[a-z]+(-[a-z]+)+$ ]] || { [[ -z "$arg" && "$name" != exclude-* ]]; }; then return 1; fi
  case "$name" in
    exclude-host)
      arg="${arg,,}"
      if [[ -z "$arg" || "$arg" == *[[:space:]/]* ]]; then
        echo "error: --net: $1: exclude-host needs a host glob without spaces or '/' (got '$arg')." >&2; return 2
      fi
      _sbx_has "$arg" ${SBX_NET_EXCL_HOSTS[@]+"${SBX_NET_EXCL_HOSTS[@]}"} || SBX_NET_EXCL_HOSTS+=("$arg") ;;
    exclude-path)
      if [[ ! "$arg" =~ ^[/*] || "$arg" == *[[:space:]]* || "$arg" =~ [[:cntrl:]] ]]; then
        echo "error: --net: $1: exclude-path needs a path glob starting with '/' or '*', without spaces (got '$arg')." >&2; return 2
      fi
      _sbx_has "$arg" ${SBX_NET_EXCL_PATHS[@]+"${SBX_NET_EXCL_PATHS[@]}"} || SBX_NET_EXCL_PATHS+=("$arg") ;;
    *)
      echo "error: --net: $1: unknown directive '$name' (known: exclude-host, exclude-path)." >&2; return 2 ;;
  esac
  return 0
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

# -------------------------------------------------------- model endpoint
# sbx_model_url URL — URL as the sandbox sees it: a loopback http URL is
# pointed at the host, host.containers.internal (see lib/policy.py).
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

# sbx_model_entries URL — the allowlist entries for a remote model base URL,
# one per line: its host (sbx_url_host) and, when that is a name on private
# addresses (an internal model server over https), those addresses on the
# model port only (sbx_private_addrs).
sbx_model_entries() {
  local host port a
  host="$(sbx_url_host "$1")"
  [[ -n "$host" ]] || return 0
  echo "$host"
  [[ "$host" =~ ^[0-9.]+$ || "$host" == *:* ]] && return 0
  port="$(sbx_url_port "$1")"
  while IFS= read -r a; do
    if [[ "$a" == *:* ]]; then echo "[$a]:$port"; else echo "$a:$port"; fi
  done < <(sbx_private_addrs "$host")
}

# sbx_url_host URL — the allowlist entry for a remote model base URL: its
# host, lowercased, userinfo dropped. An IP literal keeps an explicit port
# (port-scoped for private IPs); a name does not (lib/policy.py).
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
