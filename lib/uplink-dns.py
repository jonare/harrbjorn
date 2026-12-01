#!/usr/bin/env python3
"""lib/uplink-dns.py — the host's upstream DNS servers.

Reads `resolvectl status --json=short` on stdin and prints the servers, one
per line, in system order: the current server first, then the servers of the links
that carry the default route, then those of the other links.
Loopback stubs (127.0.0.0/8, ::1) are dropped. Exits 1 when stdin is not
that JSON. lib/egress.sh runs it with python3 -I (see lib/policy.py).
"""
import json
import sys


def servers(data):
    seen = []

    def emit(a):
        if a and a not in seen and not a.startswith("127.") and a != "::1":
            seen.append(a)

    if data and isinstance(data[0], dict):
        emit(data[0].get("currentServer", {}).get("addressString"))
    # Links that carry the default route come first, the rest (e.g. a LAN
    # router next to a VPN) after: the rest only answer for their own
    # domains, and a resolver that stops at their NXDOMAIN never reaches
    # the server that knows an internal name.
    links = [l for l in data if isinstance(l, dict)]
    for link in sorted(links, key=lambda l: not l.get("defaultRoute")):
        cur = link.get("currentServer", {}).get("addressString") \
            if link.get("defaultRoute") else None
        emit(cur)
        for s in link.get("servers", []):
            emit(s.get("addressString"))
    return seen


def main():
    try:
        data = json.loads(sys.stdin.read())
    except ValueError:
        return 1
    for a in servers(data):
        print(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
