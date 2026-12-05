"""Offline tests for the per-link CoreDNS forward renderer; no resolved or k3s."""

import contextlib
import importlib.machinery
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock


# The script lives in custom/system/, which is copied into the image.
sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[1] / "custom/system/usr/libexec/atomic-linux/k3s-dns-forward"
loader = importlib.machinery.SourceFileLoader("k3s_dns_forward", str(SCRIPT))
spec = importlib.util.spec_from_loader(loader.name, loader)
forward = importlib.util.module_from_spec(spec)
loader.exec_module(forward)

DNS = """\
Global: 1.1.1.1
Link 2 (eth0): 192.168.1.1
Link 5 (tun0): 10.8.0.1 [fd00::53]:5353 10.8.0.2:53%5#dns.corp.example
Link 6 (wg0): 10.9.0.1 10.8.0.1
Link 7 (lo1): 127.0.0.53 fe80::1%7
"""

DOMAIN = """\
Global: ~.
Link 2 (eth0): home.arpa
Link 5 (tun0): ~corp.example ~. ~svc.cluster.local
Link 6 (wg0): Corp.Example. lab.test
Link 7 (lo1): ~unreachable.test
Link 8 (eth1): ~noservers.test
"""


class Forwards(unittest.TestCase):
    def test_routes(self):
        self.assertEqual(forward.forwards(DNS, DOMAIN), {
            "home.arpa": ["192.168.1.1:53"],
            "corp.example": ["10.8.0.1:53", "[fd00::53]:5353", "10.8.0.2:53", "10.9.0.1:53"],
            "lab.test": ["10.9.0.1:53", "10.8.0.1:53"],
        })

    def test_rejects_corefile_injection(self):
        for word in ["corp.example{", "a}b.test", "x\nforward", "lab.test\n", "-bad.test", "a..b",
                     "under_score.test", "a" * 64 + ".test", "cluster.local", "svc.cluster.local", "local",
                     "arpa", "10.in-addr.arpa", "42.10.in-addr.arpa", "1.43.10.in-addr.arpa", "."]:
            with self.subTest(word=word):
                self.assertIsNone(forward.domain(word))
        for word in ["10.0.0.1:0", "10.0.0.1:65536", "[::1]x", "10.0.0.1:53{",
                     "host.example", "0.0.0.0", "169.254.1.1", "::1"]:
            with self.subTest(word=word):
                self.assertIsNone(forward.server(word))

    def test_manifest(self):
        text = forward.manifest({"corp.example": ["10.8.0.1:53", "[fd00::53]:5353"]})
        self.assertIn("  name: coredns-custom\n  namespace: kube-system\n", text)
        self.assertIn(
            "  atomic-linux-corp.example.server: |\n"
            "    corp.example:53 {\n"
            "        errors\n"
            "        cache 30\n"
            "        forward . 10.8.0.1:53 [fd00::53]:5353\n"
            "    }\n", text)
        # Disabling empties the ConfigMap, since k3s keeps a deleted manifest's objects.
        self.assertTrue(forward.manifest({}).endswith("data: {}\n"))

    def test_keeps_unrelated_zones(self):
        for word in ["home.arpa", "168.192.in-addr.arpa", "local.example", "cluster.localdomain"]:
            with self.subTest(word=word):
                self.assertEqual(forward.domain(word), word)


STATIC = "# Shipped by a derived image.\nfixed.example:53 {\n\terrors\n\n    forward . 192.0.2.10\n}\n"
STATIC_KEY = (
    "  fixed.example.server: |\n"
    "    # Shipped by a derived image.\n"
    "    fixed.example:53 {\n"
    "    \terrors\n"
    "\n"
    "        forward . 192.0.2.10\n"
    "    }\n")


class Static(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.usr, self.etc = root / "usr", root / "etc"
        self.usr.mkdir()
        self.manifest = root / "manifests/coredns-custom.yaml"
        for name, value in [("STATIC_DIRS", (self.usr, self.etc)), ("MANIFEST", self.manifest),
                            ("resolvectl", lambda verb: {"dns": DNS, "domain": DOMAIN}[verb])]:
            patcher = mock.patch.object(forward, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def run_script(self, per_link):
        with mock.patch.dict(os.environ, {forward.ENABLE_VARIABLE: per_link}), \
                contextlib.redirect_stdout(io.StringIO()):
            forward.main()
        return self.manifest.read_text() if self.manifest.exists() else None

    def test_survives_validate_probe_and_cleanup(self):
        (self.usr / "fixed.example.server").write_text(STATIC)
        # An editor's lock file is not an entry.
        (self.usr / ".#fixed.example.server").symlink_to(self.usr / "missing")
        # k3s-validate's probe forces per-link forwarding on, then its cleanup
        # restarts the service with the host's own setting.
        for host in ["0", "1"]:
            with self.subTest(host=host):
                self.manifest.unlink(missing_ok=True)
                probe = self.run_script("1")
                self.assertIn(STATIC_KEY, probe)
                self.assertIn("atomic-linux-corp.example.server", probe)
                cleanup = self.run_script(host)
                self.assertIn(STATIC_KEY, cleanup)
                self.assertEqual("atomic-linux-corp.example.server" in cleanup, host == "1")

    def test_etc_overrides_by_name(self):
        (self.usr / "fixed.example.server").write_text(STATIC)
        (self.usr / "other.example.server").write_text("other.example {\n}\n")
        self.etc.mkdir()
        (self.etc / "fixed.example.server").write_text(STATIC.replace("192.0.2.10", "192.0.2.11"))
        (self.etc / "other.example.server").write_text("")
        text = self.run_script("0")
        self.assertIn("forward . 192.0.2.11\n", text)
        self.assertNotIn("192.0.2.10", text)
        self.assertNotIn("other.example", text)
        # With nothing left, there is nothing to write.
        (self.etc / "fixed.example.server").write_text("")
        self.manifest.unlink()
        self.assertIsNone(self.run_script("0"))

    def test_static_zone_replaces_per_link_zone(self):
        # CoreDNS refuses a zone that two server blocks define.
        (self.usr / "corp.example.server").write_text("corp.example {\n    forward . 192.0.2.10\n}\n")
        text = self.run_script("1")
        self.assertIn("  corp.example.server: |\n", text)
        self.assertNotIn("atomic-linux-corp.example.server", text)
        self.assertIn("atomic-linux-lab.test.server", text)

    def test_rejects_bad_entries(self):
        block = "{} {{\n    errors\n}}\n"
        for name, content in [("Upper.example.server", block.format("Upper.example")),
                              ("atomic-linux-x.example.server", block.format("atomic-linux-x.example")),
                              ("-x.server", block.format("-x")),
                              ("cluster.local.server", block.format("cluster.local")),
                              ("x.example.server", block.format("y.example")),
                              ("x.example.server", "forward . 192.0.2.10\n"),
                              ("x.example.server", "x.example {\n  errors\n"),
                              ("x.example.server", "x.example y.example {\n}\n"),
                              ("x.example.server", block.format("x.example") + block.format("y.example"))]:
            with self.subTest(name=name, content=content):
                for path in self.usr.iterdir():
                    path.unlink()
                (self.usr / name).write_text(content)
                with self.assertRaises(SystemExit) as raised:
                    forward.static_blocks(forward.STATIC_DIRS)
                self.assertIn(name, str(raised.exception.code))


if __name__ == "__main__":
    unittest.main()
