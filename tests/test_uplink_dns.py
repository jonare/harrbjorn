"""tests/test_uplink_dns.py — lib/uplink-dns.py: the host's upstream DNS
servers from `resolvectl status --json=short`, in system order, never a
loopback stub.

Run: python3 -m unittest discover -s tests -p 'test_*.py'
"""
import json
import os
import subprocess
import sys
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UPLINK_DNS = os.path.join(REPO, "lib", "uplink-dns.py")


def run(stdin):
    return subprocess.run([sys.executable, "-I", UPLINK_DNS], input=stdin,
                          capture_output=True, text=True)


def server(a):
    return {"addressString": a}


class UplinkDns(unittest.TestCase):
    def test_current_server_first_then_links_in_order(self):
        data = [{"currentServer": server("192.0.2.53"), "servers": [server("192.0.2.54")]},
                {"servers": [server("192.0.2.55"), server("192.0.2.53")]}]
        r = run(json.dumps(data))
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "192.0.2.53\n192.0.2.54\n192.0.2.55\n")

    def test_default_route_link_before_split_dns_link(self):
        # A LAN link (no default route) listed before the VPN link that
        # carries the default route: the LAN server answers NXDOMAIN for
        # internal names and a resolver that stops there never asks the VPN.
        data = [{"scopes": []},
                {"ifname": "wlan0", "defaultRoute": False,
                 "currentServer": server("192.0.2.1"), "servers": [server("192.0.2.1")]},
                {"ifname": "vpn0", "defaultRoute": True,
                 "currentServer": server("198.51.100.11"),
                 "servers": [server("198.51.100.10"), server("198.51.100.11")]}]
        self.assertEqual(run(json.dumps(data)).stdout,
                         "198.51.100.11\n198.51.100.10\n192.0.2.1\n")

    def test_loopback_stubs_dropped(self):
        data = [{"currentServer": server("127.0.0.53"),
                 "servers": [server("::1"), server("2001:db8::53")]}]
        self.assertEqual(run(json.dumps(data)).stdout, "2001:db8::53\n")

    def test_no_servers_is_empty(self):
        r = run(json.dumps([{"servers": []}]))
        self.assertEqual((r.returncode, r.stdout), (0, ""))

    def test_not_json_fails(self):
        self.assertEqual(run("Link 2 (eth0)\n").returncode, 1)
        self.assertEqual(run("").returncode, 1)


if __name__ == "__main__":
    unittest.main()
