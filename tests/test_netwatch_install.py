#!/usr/bin/env python3
"""Install-time contract of `nukero-netwatch`, which also owns system DNS and PF egress (`sysnet`)."""

import os
import re
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))


def read(path):
    with open(os.path.join(PROJECT_ROOT, path), encoding="utf-8") as f:
        return f.read()


class TestNetwatchInstall(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = read("install.sh")
        cls.uninstall = read("uninstall.sh")

    def test_installed_before_any_cli_code_runs(self):
        installed = self.install.index("mv -f \"${NETWATCH_TMP}\" /usr/local/libexec/nukero-netwatch")
        first_cli = min(m.start() for m in re.finditer(r"/usr/local/bin/nukero ", self.install))
        self.assertLess(installed, first_cli, "nukero-netwatch must be installed before any CLI invocation")
        self.assertLess(self.install.index("nukero_assert_root_owned_chain /usr/local/libexec"), installed)
        self.assertLess(self.install.index("nukero_assert_root_owned_chain /usr/local/bin"), installed)

    def test_replaced_atomically_and_never_copied_over_the_running_daemon(self):
        self.assertIn('NETWATCH_TMP="$(mktemp "/usr/local/libexec/.nukero-netwatch.XXXXXX")"', self.install)
        self.assertNotIn("cp -f \"${NETWATCH_SRC}\" /usr/local/libexec/nukero-netwatch", self.install)
        self.assertEqual(self.install.count("/usr/local/libexec/nukero-netwatch\n"), 1)

    def test_payload_without_sysnet_stops_the_install(self):
        self.assertIn('"${NETWATCH_TMP}" sysnet probe usage', self.install)
        self.assertIn("kill -9 \"${NETWATCH_PROBE_PID}\"", self.install, "an old binary would start the daemon: bound the probe")
        block = self.install[self.install.index("# 0b."):self.install.index("# 0c.")]
        self.assertIn("require_swift_binary nukero-netwatch", block)
        self.assertEqual(block.count("exit 3"), 1)
        finder = self.install.split("require_swift_binary() {", 1)[1].split("\n}\n", 1)[0]
        self.assertTrue(finder.rstrip().endswith("exit 3"), "a missing binary must stop the install")

    def test_cli_installed_atomically_with_smoke_check(self):
        self.assertIn('CLI_TMP="$(mktemp "/usr/local/bin/.nukero.XXXXXX")"', self.install)
        self.assertIn('mv -f "${CLI_TMP}" /usr/local/bin/nukero', self.install)
        self.assertIn('"${CLI_TMP}" --version', self.install)
        self.assertIn('nukero_assert_root_owned_chain /usr/local/bin', self.install)
        self.assertIn('--scratch-path "${TMP_SWIFT_BUILD}"', self.install)
        self.assertNotIn("nukero-python/bin/python3", self.install)
        self.assertIn("rm -rf /usr/local/libexec/nukero-python", self.install)
        self.assertIn("/usr/local/etc/nukero/netwatch.sha256", self.install)
        self.assertNotIn("> /usr/local/etc/nukero/netwatch.sha256", self.install)

    def test_probe_and_trampoline_installed_atomically_without_setuid(self):
        self.assertIn('PROBE_TMP="$(mktemp "/usr/local/libexec/.nukero-probe.XXXXXX")"', self.install)
        self.assertIn('mv -f "${PROBE_TMP}" /usr/local/libexec/nukero-probe', self.install)
        self.assertIn('GID890_TMP="$(mktemp "/usr/local/libexec/.nukero-gid890-exec.XXXXXX")"', self.install)
        self.assertIn('mv -f "${GID890_TMP}" /usr/local/libexec/nukero-gid890-exec', self.install)
        block = self.install[self.install.index("# 0d."):self.install.index("[1/9] Target user identified")]
        self.assertNotIn("4750", block)
        self.assertNotIn("4755", block)
        self.assertIn('seal_binary "${GID890_TMP}"', block)
        self.assertIn('chmod 755 "$1"', self.install.split("seal_binary() {", 1)[1].split("\n}\n", 1)[0])
        self.assertIn("rm -f /usr/local/libexec/nukero-probe", self.uninstall)
        self.assertIn("rm -f /usr/local/libexec/nukero-gid890-exec", self.uninstall)

    def test_uninstall_restores_dns_before_removing_the_tool(self):
        self.assertLess(
            self.uninstall.index("/usr/local/bin/nukero off"),
            self.uninstall.index("rm -f /usr/local/libexec/nukero-netwatch"),
        )


if __name__ == "__main__":
    unittest.main()
