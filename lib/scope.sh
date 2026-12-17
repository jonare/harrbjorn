# lib/scope.sh — the agent's read-only scope file. Sourced by lib/sandbox.sh.
#
# The security usecase always mounts /etc/harrbjorn/scope.json read-only in
# the sandbox: the one authoritative, agent-readable statement of what the
# operator scoped (format: README «Scope for the agent», lib/scope.py).
# The agent writes /work, so a scope kept there would be the agent's to
# change; this file is generated on the host per session, outside the
# workdir, and mounted ro. Its exclusions (exclude-host, exclude-path) come
# from the --net set files (lib/net.sh), which already must lie outside the
# workdir: the same set that opens the hosts carries what to leave alone, so
# one cannot be given without the other. No flag, no env.
# Fail-closed: if the file cannot be made or mounted, no session starts.

# sbx_scope_targets WORKDIR OUT ITEM... — the --net ITEMs that are
# targets, into the array OUT: allowlist entries as resolved (sbx_resolve_net),
# plus host.containers.internal:PORT for each host:PORT. Left out: the
# shipped tooling sets (net/*, e.g. @npm, @github: package registries and
# the like, not something under test), unless a set of your own in
# ~/.config/harrbjorn/net/ has that name. Sets a set file includes are
# resolved as they are, so a scope file that includes @npm lists the
# registries. With @all there are no named targets: OUT is empty.
# Leaves SBX_NET_EXCL_* as for these items only; callers read them first.
sbx_scope_targets() {
  local -n _st_out="$2"
  local wd="$1" item name keep=() _st_e=() _st_p=() _st_o=0 _st_s=() port
  shift 2
  for item in "$@"; do
    while IFS= read -r name; do
      if [[ "$name" =~ ^@([A-Za-z0-9_][A-Za-z0-9._-]*)$ \
            && ! -f "$HOME/.config/harrbjorn/net/${BASH_REMATCH[1]}" \
            && -f "$SCRIPT_DIR/net/${BASH_REMATCH[1]}" ]]; then
        continue
      fi
      keep+=("$name")
    done < <(_sbx_net_split "$item")
  done
  sbx_resolve_net "$wd" _st_e _st_p _st_o _st_s ${keep[@]+"${keep[@]}"} || return 1
  _st_out=(${_st_e[@]+"${_st_e[@]}"})
  for port in ${_st_p[@]+"${_st_p[@]}"}; do _st_out+=("host.containers.internal:$port"); done
  return 0
}

# sbx_scope_json NH NP ITEM... — the scope JSON on stdout: the first NH
# ITEMs are excluded host globs, the next NP excluded path globs, the rest
# the target entries (lib/scope.py).
sbx_scope_json() {
  command -v python3 >/dev/null 2>&1 \
    || { echo "error: python3 not found; cannot generate the scope file." >&2; return 1; }
  python3 -I "$SCRIPT_DIR/lib/scope.py" generate "$@"
}

# sbx_scope_write JSON — write JSON to SCOPE_FILE (set here: .sandbox/
# scope-<S>.json, removed by the EXIT trap), read-only for everyone. A
# fresh file per session, never read back by harrbjorn. Fails when the file
# is not there and non-empty afterwards.
sbx_scope_write() {
  mkdir -p "$STATE_DIR" || return 1
  SCOPE_FILE="$STATE_DIR/scope-$S.json"
  rm -f "$SCOPE_FILE"
  (umask 077; printf '%s\n' "$1" > "$SCOPE_FILE") || return 1
  chmod 0444 "$SCOPE_FILE" || return 1
  [[ -s "$SCOPE_FILE" ]]
}

# sbx_scope_check — fail-closed: security needs its SCOPE_FILE (written by
# sbx_scope_write) before the sandbox's arguments are built.
sbx_scope_check() {
  [[ "$SBX_COMMAND" == security ]] || return 0
  if [[ -z "$SCOPE_FILE" || ! -s "$SCOPE_FILE" ]]; then
    echo "error: scope file missing; refusing to start without /etc/harrbjorn/scope.json." >&2
    return 1
  fi
}

# sbx_scope_mount_args — the -v argument for SCOPE_FILE, NUL-separated;
# nothing without one (code). ro, and :z so an SELinux host lets the sandbox
# read it. The mount itself failing stops `podman run`, so no sandbox runs.
sbx_scope_mount_args() {
  [[ -n "$SCOPE_FILE" ]] || return 0
  printf '%s\0' -v "$SCOPE_FILE:/etc/harrbjorn/scope.json:ro,z"
}
