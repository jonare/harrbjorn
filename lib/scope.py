#!/usr/bin/env python3
"""lib/scope.py — the agent's read-only scope file (/etc/harrbjorn/scope.json).

lib/scope.sh runs this on the host, always with python3 -I (see lib/policy.py).

  scope.py generate NH NP ARG...
      Print the scope JSON on stdout. The first NH ARGs are excluded host
      globs, the next NP excluded path globs (both already validated by
      lib/net.sh from the --net set files), the rest the resolved --net
      targets (hosts, *.domain, IP, IP:port, [IPv6]:port,
      host.containers.internal:PORT).

Format (version 1; README «Scope for the agent»):
  hosts           the targets, lowercased, deduplicated, in the given order.
                  Everything in --net is approved for testing
  excluded_hosts  host globs (case-insensitive fnmatch, '*' matches any
                  characters, dots included). Reachable, but to be observed
                  only, not tested
  excluded_paths  path globs that must not be requested

Nothing in the output comes from the agent.
"""
import json
import sys


def uniq(items):
    out = []
    for i in items:
        if i not in out:
            out.append(i)
    return out


def generate(nh, np_, args):
    hosts = uniq(h.strip().lower() for h in args[nh + np_:] if h.strip())
    return {"version": 1, "hosts": hosts,
            "excluded_hosts": uniq(args[:nh]),
            "excluded_paths": uniq(args[nh:nh + np_])}


def main(argv):
    if len(argv) >= 3 and argv[0] == "generate" and argv[1].isdigit() and argv[2].isdigit():
        nh, np_ = int(argv[1]), int(argv[2])
        if len(argv) - 3 >= nh + np_:
            print(json.dumps(generate(nh, np_, argv[3:]), indent=2))
            return 0
    print("usage: scope.py generate NH NP ARG...", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
