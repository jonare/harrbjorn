"""tests/test_policy.py — lib/policy.py: Smokescreen's per-session config
(proxy.yaml + acl.yaml) and the classification of private addresses.

Covers:
 - entry types: hostname, *.wildcard, IP, IP:port, [IPv6]:port,
   hostname:port (with a warning — the ACL has no port dimension)
 - open vs enforce mode (action, and whether the trusted host goes in the ACL)
 - the trusted-host exception: host.containers.internal:PORT -> 169.254.1.2:PORT
 - bad entries (allowlist and trusted) are skipped with a warning, no crash
 - every generated YAML parses (PyYAML, standing in for Smokescreen's loader)
 - `private`: only RFC 1918, CGNAT and ULA, never loopback or link-local

Requires: python3 with PyYAML. No podman, no network.
Run: python3 -m unittest discover -s tests -p 'test_*.py'
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest

import yaml

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
POLICY = os.path.join(REPO, "lib", "policy.py")
spec = importlib.util.spec_from_file_location("policy", POLICY)
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


def build(entries, open_mode=False, trusted="", port=3128):
    """(acl, proxy, warnings): both files parsed, the warnings as one string."""
    acl, proxy, warnings = policy.build(entries, open_mode, trusted, port)
    return yaml.safe_load(acl), yaml.safe_load(proxy), "\n".join(warnings)


class EnforceAllEntryTypes(unittest.TestCase):
    """Enforce mode, every entry type, one broken entry, a trusted host port."""

    @classmethod
    def setUpClass(cls):
        cls.acl, cls.proxy, cls.warn = build(
            ["api.github.com", "*.example.com", "9.9.9.9", "8.8.8.8:53",
             "[2001:4860:4860::8888]:53", "2606:4700:4700::1111",
             "github.com:443", "foo..com"],
            trusted="host.containers.internal:8787")
        cls.domains = cls.acl["default"]["allowed_domains"]

    def test_enforce(self):
        self.assertEqual(self.acl["default"]["action"], "enforce")

    def test_acl_entries(self):
        for e in ("api.github.com", "*.example.com", "9.9.9.9", "8.8.8.8",
                  "2001:4860:4860::8888", "github.com",
                  "host.containers.internal", "2606:4700:4700::1111"):
            self.assertIn(e, self.domains)

    def test_broken_entry_dropped(self):
        self.assertNotIn("foo..com", self.domains)

    def test_no_raw_host_port(self):
        self.assertNotIn("github.com:443", self.domains)

    def test_port_scoped_addresses(self):
        for a in ("8.8.8.8:53", "2001:4860:4860::8888:53", "169.254.1.2:8787"):
            self.assertIn(a, self.proxy["allow_addresses"])

    def test_bare_ip_ranges(self):
        self.assertEqual(self.proxy["allow_ranges"],
                         ["9.9.9.9/32", "2606:4700:4700::1111/128"])

    def test_proxy_settings(self):
        p = self.proxy
        self.assertIs(p["allow_missing_role"], True)
        self.assertEqual(p["acl_file"], "/config/acl.yaml")
        self.assertEqual(p["port"], 3128)
        self.assertEqual(p["idle_timeout"], "10m")
        self.assertNotIn("action", p)

    def test_warnings(self):
        self.assertIn("github.com:443", self.warn)
        self.assertIn("foo..com", self.warn)


class OpenMode(unittest.TestCase):
    """--net @all is all: action open, the trusted host not in the ACL (the
    default allows everything), and the IP filter lets every address through —
    private, loopback and link-local (the host) too."""

    @classmethod
    def setUpClass(cls):
        cls.acl, cls.proxy, _ = build(["api.github.com"], open_mode=True,
                                      trusted="host.containers.internal:443")

    def test_open(self):
        self.assertEqual(self.acl["default"]["action"], "open")

    def test_trusted_host_not_in_acl(self):
        self.assertNotIn("host.containers.internal",
                         self.acl["default"].get("allowed_domains", []))

    def test_trusted_host_exception(self):
        self.assertIn("169.254.1.2:443", self.proxy["allow_addresses"])

    def test_every_address(self):
        self.assertIn("0.0.0.0/0", self.proxy["allow_ranges"])
        self.assertIn("::/0", self.proxy["allow_ranges"])


class EnforceHasNoOpenRanges(unittest.TestCase):
    def test_no_open_ranges(self):
        _, proxy, _ = build(["api.github.com"])
        self.assertNotIn("0.0.0.0/0", proxy.get("allow_ranges") or [])


class BadTrusted(unittest.TestCase):
    """Bad trusted entries are all skipped with a warning; nothing is generated."""

    @classmethod
    def setUpClass(cls):
        _, cls.proxy, cls.warn = build(
            ["example.org"],
            trusted="example.com:8080,host.containers.internal:99999,host.containers.internal:abc")

    def test_no_address(self):
        self.assertNotIn("allow_addresses", self.proxy)

    def test_warnings(self):
        for t in ("example.com:8080", "host.containers.internal:99999",
                  "host.containers.internal:abc"):
            self.assertIn(t, self.warn)


class PublicIpPort(unittest.TestCase):
    """IP:port for a public IP — the ACL has no port dimension, and the IP
    filter (which enforces the port for private IPs through allow_addresses)
    lets public IPs through on every port. That is warned about; a private
    IP:port is not."""

    @classmethod
    def setUpClass(cls):
        _, _, cls.warn = build(["203.0.113.5:443", "[2001:db8::1]:443",
                                "192.168.50.10:8080", "10.0.0.1:80", "[fd00::1]:443"])

    def test_public_warns(self):
        self.assertRegex(self.warn, r"203\.0\.113\.5:443.*all ports")
        self.assertRegex(self.warn, r"2001:db8::1.*all ports")

    def test_private_does_not_warn(self):
        for a in ("192.168.50.10", "10.0.0.1", "fd00::1"):
            self.assertNotIn(a, self.warn)


class HostAddress(unittest.TestCase):
    """The host address (169.254.1.2 = host.containers.internal) as an IP
    literal would exempt EVERY host port from the IP filter. The host is
    reached only through the trusted set (--net host:PORT, the model port):
    the entry is skipped with a warning."""

    @classmethod
    def setUpClass(cls):
        cls.acl, cls.proxy, cls.warn = build(["169.254.1.2", "169.254.1.2:22", "example.org"])

    def test_not_exempted(self):
        self.assertNotIn("allow_ranges", self.proxy)
        self.assertNotIn("allow_addresses", self.proxy)

    def test_not_in_acl(self):
        self.assertNotIn("169.254.1.2", self.acl["default"]["allowed_domains"])

    def test_warns_and_points_at_host_port(self):
        self.assertRegex(self.warn, r"169\.254\.1\.2.*--net host:PORT")

    def test_other_entries_kept(self):
        self.assertIn("example.org", self.acl["default"]["allowed_domains"])


class Private(unittest.TestCase):
    def test_only_private(self):
        addrs = ["10.1.2.3", "192.0.2.1", "127.0.0.1", "169.254.169.254", "169.254.1.2",
                 "172.16.0.1", "100.64.0.1", "192.168.1.1", "fd00::5", "::1", "fe80::1",
                 "2001:db8::1", "not-an-ip", ""]
        self.assertEqual(policy.private_addrs(addrs),
                         ["10.1.2.3", "172.16.0.1", "100.64.0.1", "192.168.1.1", "fd00::5"])


class Cli(unittest.TestCase):
    """The command line lib/sandbox.sh uses, in isolated mode."""

    def run_policy(self, *args, stdin=""):
        return subprocess.run([sys.executable, "-I", POLICY, *args], input=stdin,
                              capture_output=True, text=True, check=True)

    def test_write(self):
        with tempfile.TemporaryDirectory() as d:
            allow = os.path.join(d, "allowlist.txt")
            with open(allow, "w") as f:
                f.write("# merged by harrbjorn\nexample.org\n\ngithub.com:443\n")
            r = self.run_policy("write", d, allow, "0", "host.containers.internal:8000", "3128")
            with open(os.path.join(d, "acl.yaml")) as f:
                acl = yaml.safe_load(f)
            with open(os.path.join(d, "proxy.yaml")) as f:
                proxy = yaml.safe_load(f)
        self.assertEqual(acl["default"]["allowed_domains"],
                         ["example.org", "github.com", "host.containers.internal"])
        self.assertEqual(proxy["allow_addresses"], ["169.254.1.2:8000"])
        self.assertIn("warn: proxy policy: 'github.com:443'", r.stderr)

    def test_private(self):
        r = self.run_policy("private", stdin="10.1.2.3\n127.0.0.1\nfd00::5\n")
        self.assertEqual(r.stdout, "10.1.2.3\nfd00::5\n")


if __name__ == "__main__":
    unittest.main()
