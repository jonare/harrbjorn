#!/usr/bin/env python3
"""lib/policy.py — the proxy's per-session policy and private addresses.

lib/egress.sh and lib/net.sh run this on the host, always with python3 -I:
isolated, so nothing is imported from the cwd (normally the workdir, where
the agent writes) or through PYTHON* and the user site.

  policy.py write OUTDIR ALLOWLIST OPEN TRUSTED PORT
      Write Smokescreen's config to OUTDIR (mounted read-only at /config in
      the proxy container): proxy.yaml (port, ACL path, idle timeout,
      port-scoped allow_addresses exceptions) and acl.yaml (default action +
      allowed_domains). ALLOWLIST is a file with one entry per line
      ('#' comments), OPEN is 1 for --net @all, TRUSTED is a comma-separated
      list of host.containers.internal:PORT and PORT the port the proxy
      listens on. Skipped entries are warned about on stderr.
  policy.py private
      Print the addresses read from stdin, one per line, that are private
      (PRIVATE_NETS).

Semantics:
 - allow_missing_role: true — no mTLS in the sandbox, so role "" matches no
   service and the ACL's default rule applies to every client.
 - Open mode (@all): default action open, and allow_ranges 0.0.0.0/0 + ::/0
   lift Smokescreen's IP filter (private/loopback/link-local/CGNAT/metadata/
   IPv6-embedded): every address on every port, the host included. Only the
   proxy's own addresses stay denied.
 - Enforce mode: default action enforce, the allowlist as allowed_domains.
 - The trusted host (the model server's port + --net host:PORT) is a
   port-scoped exception. host.containers.internal is pasta's link-local
   address for the host, 169.254.1.2 (HOST_ADDR): the IP filter denies it by
   default, and allow_addresses opens just the listed ports — never all
   ports. In enforce mode the name also goes into allowed_domains so the ACL
   accepts it. Nothing else reaches the host: the address as an allowlist
   entry is skipped.

Allowlist entries (--net, README «Network»): host, *.wildcard, IP, IP:port,
[IPv6]:port. Smokescreen's ACL has no port dimension, so:
 - hostname:port grants the host on all ports (subject to the IP filter);
 - IP:port stays port-scoped only for addresses the IP filter denies
   (ip_filtered), through allow_addresses;
 - wildcards *.x match only subdomains of x, not x itself.
"""
import ipaddress
import re
import sys

# pasta's address for the host: host.containers.internal.
HOST_ADDR = ipaddress.ip_address("169.254.1.2")
HOST_NAME = "host.containers.internal"

# Private networks: RFC 1918, CGNAT, ULA. Smokescreen's IP filter denies them
# whatever the ACL says; never loopback or link-local (the proxy itself, the
# host, cloud metadata).
PRIVATE_NETS = [ipaddress.ip_network(n) for n in (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7")]

HOST_RE = re.compile(r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$')


def is_private(ip):
    return any(ip.version == n.version and ip in n for n in PRIVATE_NETS)


def ip_filtered(ip):
    """True for the addresses Smokescreen's IP filter denies unless
    allow_addresses/allow_ranges let them through."""
    return (ip.is_loopback or ip.is_link_local or ip.is_multicast
            or ip.is_unspecified or is_private(ip))


def private_addrs(lines):
    """The private addresses among lines (anything that is not an IP is skipped)."""
    out = []
    for line in lines:
        try:
            ip = ipaddress.ip_address(line.strip())
        except ValueError:
            continue
        if is_private(ip):
            out.append(str(ip))
    return out


def valid_host(h):
    return bool(HOST_RE.match(h))


def ylist(items, indent):
    # Quote every item: an unquoted *.glob is a YAML alias indicator and an
    # unquoted IPv6 literal is ambiguous; validated hosts/IPs never contain
    # quote characters.
    return "\n".join(f"{indent}- '{i}'" for i in items)


def build(entries, open_mode, trusted_csv, port):
    """(acl.yaml, proxy.yaml, warnings) for the allowlist lines in entries."""
    warnings = []
    acl_entries = []
    allow_addresses = []
    allow_ranges = []

    def warn(msg):
        warnings.append(f"warn: proxy policy: {msg}")

    def add_acl(entry):
        if entry not in acl_entries:
            acl_entries.append(entry)

    for raw in entries:
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        host, portno = None, None
        m = re.match(r'^\[(.+)\]:(\d{1,5})$', line)      # [IPv6]:port
        if m:
            host, portno = m.group(1), int(m.group(2))
        elif line.count(':') == 1:
            host, port_s = line.rsplit(':', 1)
            portno = int(port_s) if port_s.isdigit() else None
        else:
            host = line

        ip = None
        try:
            if portno is not None and not (1 <= portno <= 65535):
                raise ValueError
            ip = ipaddress.ip_address(host)
        except ValueError:
            if portno is not None:
                # host:port — no port dimension for domains in Smokescreen:
                # keep the host, warn about the scoping difference.
                if host.startswith('*.'):
                    warn(f"'{line}': wildcards with ports are unsupported — skipped")
                    continue
                if not valid_host(host):
                    warn(f"'{line}': not a hostname, IP, or [IPv6]:port — skipped")
                    continue
                warn(f"'{line}': host:port entries grant the host on all ports "
                     "(Smokescreen ACL has no port dimension)")
            else:
                is_wild = host.startswith('*.') and valid_host(host[2:])
                if not is_wild and not valid_host(host):
                    warn(f"'{line}': not a hostname, wildcard, or IP — skipped")
                    continue

        if ip is not None and ip == HOST_ADDR:
            warn(f"'{line}': {ip} is the host ({HOST_NAME}) — skipped; "
                 "the host is reachable only through its trusted ports (--net host:PORT, model port)")
            continue
        if ip is not None:
            # IP literal: needs an ACL entry plus an IP-filter exception
            # (loopback/link-local/private are denied by default).
            add_acl(str(ip))
            if portno is not None:
                allow_addresses.append(f"{ip}:{portno}")
                if not ip_filtered(ip):
                    warn(f"'{line}': {ip} is a public address — the port is NOT "
                         f"enforced; the entry grants {ip} on all ports "
                         "(Smokescreen ACL has no port dimension)")
            else:
                allow_ranges.append(f"{ip}/{'128' if ip.version == 6 else '32'}")
        elif host is not None:
            add_acl(host)

    # Open mode (@all) is all: every address, private, loopback and
    # link-local (the host) included. allow_ranges is checked before the rest
    # of the IP filter; only the proxy's own addresses stay denied.
    if open_mode:
        allow_ranges += ["0.0.0.0/0", "::/0"]

    # Trusted host: port-scoped exception (model server + host ports).
    for t in (x for x in trusted_csv.split(',') if x.strip()):
        t = t.strip()
        name, _, p = t.rpartition(':')
        if name != HOST_NAME or not p.isdigit() or not (1 <= int(p) <= 65535):
            warn(f"trusted entry '{t}': expected {HOST_NAME}:PORT — skipped")
            continue
        if f"{HOST_ADDR}:{p}" not in allow_addresses:
            allow_addresses.append(f"{HOST_ADDR}:{p}")
        if not open_mode:
            add_acl(name)

    action = "open" if open_mode else "enforce"
    acl = (
        "version: v1\n"
        "services: []\n"
        "default:\n"
        "  name: default\n"
        "  project: harrbjorn\n"
        f"  action: {action}\n"
    )
    if acl_entries:
        acl += "  allowed_domains:\n" + ylist(acl_entries, "    ") + "\n"

    cfg = (
        "ip: 0.0.0.0\n"
        f"port: {port}\n"
        "allow_missing_role: true\n"
        "acl_file: /config/acl.yaml\n"
        # The IdleTimeout default is unset (0); a 10m cap on idle connections
        # mirrors the old proxy.py (CONNECT_IDLE_SECONDS=600) without cutting
        # streaming model responses mid-body (idle = no bytes in either
        # direction).
        "idle_timeout: 10m\n"
    )
    if allow_addresses:
        cfg += "allow_addresses:\n" + ylist(allow_addresses, "  ") + "\n"
    if allow_ranges:
        cfg += "allow_ranges:\n" + ylist(allow_ranges, "  ") + "\n"
    return acl, cfg, warnings


def main(argv):
    if len(argv) == 6 and argv[0] == "write":
        outdir, allowlist, open_arg, trusted, port = argv[1:]
        with open(allowlist) as f:
            acl, cfg, warnings = build(f, open_arg == "1", trusted, port)
        for w in warnings:
            print(w, file=sys.stderr)
        with open(f"{outdir}/acl.yaml", "w") as f:
            f.write(acl)
        with open(f"{outdir}/proxy.yaml", "w") as f:
            f.write(cfg)
        return 0
    if argv == ["private"]:
        for a in private_addrs(sys.stdin):
            print(a)
        return 0
    print("usage: policy.py write OUTDIR ALLOWLIST OPEN TRUSTED PORT | policy.py private", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
