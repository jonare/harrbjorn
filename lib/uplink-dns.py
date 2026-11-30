#!/usr/bin/env python3
"""lib/uplink-dns.py — the host's upstream DNS servers.

Reads `resolvectl status --json=short` on stdin and prints the servers, one
per line, in system order: the current server first, then every link's.
Loopback stubs (127.0.0.0/8, ::1) are dropped. Exits 1 when stdin is not
that JSON. lib/sandbox.sh runs it with python3 -I (see lib/policy.py).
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
    for link in data:
        if isinstance(link, dict):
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
