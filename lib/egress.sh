# lib/egress.sh — the session's way out: harrbjorn's proxy (Smokescreen),
# the relay for -p, the probes and the canary. Sourced by lib/sandbox.sh.

# ----------------------------------------------------------------- proxy
# harrbjorn's own egress, PROXY_NAME: sbx_proxy_config writes its config,
# sbx_start_proxy starts it.

# sbx_proxy_config S OPEN TRUSTED ENTRY... — Smokescreen's config for session
# S in POLICY_DIR (set here; mounted at /config in the proxy), from the
# allowlist ENTRYs (--net entries + the model endpoint), the egress mode
# OPEN and the trusted host ports TRUSTED (sbx_write_proxy_policy). The
# merged allowlist is kept there too, so it is per session — concurrent
# sessions must not share one; each proxy would load whatever the other
# session wrote last — and goes with POLICY_DIR when the session ends.
sbx_proxy_config() {
  local s="$1" open="$2" trusted="$3" h; shift 3
  POLICY_DIR="$STATE_DIR/proxy-$s"
  mkdir -p "$POLICY_DIR"
  {
    echo "# merged at $(date -u +%Y-%m-%dT%H:%M:%SZ) by harrbjorn $SBX_USECASE"
    for h in "$@"; do echo "$h"; done
  } | sort -u > "$POLICY_DIR/allowlist.txt"
  sbx_write_proxy_policy "$POLICY_DIR" "$POLICY_DIR/allowlist.txt" "$open" "$trusted" "$PROXY_PORT"
}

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

# sbx_start_proxy S RUNTIME HARD OPEN [UPSTREAM_PORT] — start PROXY_NAME for
# session S with the config in POLICY_DIR, under RUNTIME with the nofile
# limits from the host's hard limit HARD (sbx_nofile_args), and wait until
# it answers. OPEN (1 for @all) is only shown.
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
  local s="$1" runtime="$2" hard="$3" open="$4" upstream="${5:-}"
  local dns ns tag="" ip ready=0 _ limits=()
  _sbx_read0 limits < <(sbx_nofile_args "$runtime" "$hard")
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
    --memory 256m --pids-limit 128 "${limits[@]}" \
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

# sbx_proxy_env URL [RELAY_IP] — the sandbox's proxy settings,
# NUL-separated: where its traffic goes. By default URL is the per-session
# Smokescreen; on the --internal net the host is reachable only through it
# (its trusted host ports), so host.containers.internal must NOT be in
# NO_PROXY. With RELAY_IP (-p) URL is the relay to the external proxy:
# SBX_EXTERNAL_PROXY lets sbx-init.sh detect Burp and install its CA from
# <proxy>/cert (fetched past the proxy env — the listener itself serves it),
# and host.containers.internal resolves to the relay (--add-host) and is in
# NO_PROXY: an external proxy on the host cannot resolve that name, so host
# traffic (model server, host ports) goes to the relay directly.
sbx_proxy_env() {
  local url="$1" relay_ip="${2:-}" no_proxy='localhost,127.0.0.1,::1' a=()
  [[ -n "$relay_ip" ]] && no_proxy+=',host.containers.internal'
  a=(-e HTTP_PROXY="$url" -e http_proxy="$url"
     -e HTTPS_PROXY="$url" -e https_proxy="$url"
     -e NO_PROXY="$no_proxy" -e no_proxy="$no_proxy")
  if [[ -n "$relay_ip" ]]; then
    a+=(-e SBX_EXTERNAL_PROXY="$url" --add-host "host.containers.internal:$relay_ip")
  fi
  printf '%s\0' "${a[@]}"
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

# sbx_relay_specs PORT TARGET TRUSTED — the relay's LISTEN:HOST:PORT specs
# for -p, one per line: the external proxy (TARGET:PORT, as the relay
# reaches it) and every trusted host port in TRUSTED (model server,
# host:PORT). In the sandbox host.containers.internal resolves to the relay,
# so each host port is relayed on the same port number. A host port equal to
# the external proxy's port only works when it IS the proxy; on another host
# it fails.
sbx_relay_specs() {
  local port="$1" target="$2" trusted=() t tp
  echo "$port:$target:$port"
  IFS=',' read -r -a trusted <<< "$3"
  for t in ${trusted[@]+"${trusted[@]}"}; do
    tp="${t##*:}"
    if [[ "$tp" == "$port" ]]; then
      if [[ "$target" != host.containers.internal ]]; then
        echo "error: -p: host port $tp (model server or host:PORT) collides with the external proxy's port $port on another host." >&2
        return 1
      fi
      continue
    fi
    echo "$tp:host.containers.internal:$tp"
  done
}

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

# ---------------------------------------------------------------- probes
# sbx_container_ip NAME NET — the address of container NAME on network NET.
sbx_container_ip() {
  $PODMAN inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$1"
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
