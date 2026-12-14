#!/usr/bin/env python3
"""Install-time contract of the AmneziaWG engine: LaunchDaemon, installer, uninstaller, netwatch."""
import os
import plistlib
import re
import sys
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))

AWG_BIN = "/usr/local/libexec/vpnguard-awg"
AWG_CONF_PATH = "/usr/local/etc/vpnguard/awg.json"
AWG_STATUS_DIR = "/var/db/vpnguard/awg"
LOG_AWG_PATH = "/var/log/vpnguard-awg.log"
AWG_LABEL = "com.vpnguard.awg"


def _read(rel):
    with open(os.path.join(PROJECT_ROOT, rel), encoding="utf-8") as f:
        return f.read()


def _plist(rel):
    with open(os.path.join(PROJECT_ROOT, rel), "rb") as f:
        return plistlib.load(f)


class TestAwgLaunchDaemon(unittest.TestCase):
    def test_plist_matches_engine_table_and_runs_unprivileged(self):
        awg = _plist("src/awg/com.vpnguard.awg.plist")
        self.assertEqual(awg["Label"], AWG_LABEL)
        self.assertEqual(awg["ProgramArguments"], [AWG_BIN, "run", "-c", AWG_CONF_PATH])
        self.assertEqual(awg["UserName"], "_vpnguard_proxy")
        self.assertEqual(awg["GroupName"], "vpnguard-proxy")
        self.assertEqual(awg["StandardOutPath"], LOG_AWG_PATH)
        self.assertEqual(awg["StandardErrorPath"], LOG_AWG_PATH)

    def test_plist_has_the_same_shape_as_xray(self):
        awg = _plist("src/awg/com.vpnguard.awg.plist")
        xray = _plist("src/xray/com.vpnguard.xray.plist")
        self.assertEqual(set(awg), set(xray))
        for key in ("UserName", "GroupName", "RunAtLoad", "KeepAlive", "ExitTimeOut"):
            self.assertEqual(awg[key], xray[key], key)


class TestInstaller(unittest.TestCase):
    def setUp(self):
        self.install = _read("install.sh")

    def test_never_builds_go_as_root(self):
        self.assertNotRegex(self.install, r"\bgo (build|run|install)\b")
        self.assertNotIn("vpnguard_build_awg", self.install)

    def test_binary_installed_atomically_from_payload(self):
        self.assertIn('"${SCRIPT_DIR}/libexec/vpnguard-awg"', self.install)
        self.assertIn('AWG_TMP="$(mktemp "/usr/local/libexec/.vpnguard-awg.XXXXXX")"', self.install)
        self.assertIn('chown root:wheel "${AWG_TMP}"', self.install)
        self.assertIn('chmod 755 "${AWG_TMP}"', self.install)
        self.assertIn('mv -f "${AWG_TMP}" "${INSTALLED_AWG}"', self.install)
        self.assertIn('/usr/local/etc/vpnguard/awg.sha256', self.install)
        self.assertEqual(AWG_BIN, "/usr/local/libexec/vpnguard-awg")

    def test_plist_log_and_status_dir_permissions(self):
        self.assertIn('cp "${SCRIPT_DIR}/src/awg/com.vpnguard.awg.plist" /Library/LaunchDaemons/com.vpnguard.awg.plist', self.install)
        self.assertIn("chmod 644 /Library/LaunchDaemons/com.vpnguard.awg.plist", self.install)
        self.assertIn("chown _vpnguard_proxy:vpnguard-proxy /var/log/vpnguard-xray.log /var/log/vpnguard-awg.log", self.install)
        self.assertIn(f"mkdir -p {AWG_STATUS_DIR}", self.install)
        self.assertIn(f"chown _vpnguard_proxy:vpnguard-proxy {AWG_STATUS_DIR}", self.install)
        self.assertIn(f"chmod 755 {AWG_STATUS_DIR}", self.install)

    def test_go_sources_are_not_copied_into_the_cli_share(self):
        self.assertNotIn('cp -R "${SCRIPT_DIR}/src" /usr/local/share/vpnguard/src', self.install)
        self.assertIn("rm -rf /usr/local/share/vpnguard/src", self.install)

    def test_step9_starts_only_the_active_engine(self):
        step9 = self.install.split("# 9. Respect template state", 1)[1]
        self.assertIn("/usr/local/bin/vpnguard internal active-engine", step9)
        self.assertIn("/usr/local/bin/vpnguard internal sync-awg", step9)
        # Template xray.json only blocks arming while Xray is the engine.
        self.assertRegex(step9, r'if \[\[ "\$\{ACTIVE_ENGINE\}" == "xray" && -f "/usr/local/etc/vpnguard/xray.json" \]\]')
        arm = step9.split("Bootstrapping daemons", 1)[1].split("\nfi\n", 1)[0]
        self.assertIn('launchctl disable "system/${OTHER_ENGINE_LABEL}"', arm)
        self.assertIn('launchctl bootout "system/${OTHER_ENGINE_LABEL}"', arm)
        self.assertIn('launchctl kickstart -k "system/${ENGINE_LABEL}"', arm)
        self.assertNotIn("system/com.vpnguard.xray", arm)
        self.assertLess(arm.index('disable "system/${OTHER_ENGINE_LABEL}"'), arm.index('bootstrap system "/Library/LaunchDaemons/${ENGINE_LABEL}.plist"'))
        # Disarmed branches keep both engines disabled.
        for branch in ("Template xray.json detected", "Respecting desired_state=off"):
            body = step9.split(branch, 1)[1].split("\nelif", 1)[0]
            self.assertIn("com.vpnguard.xray com.vpnguard.awg", body, branch)

    def test_captive_backend_only_update_leaves_daemons_alone(self):
        step9 = self.install.split("# 9. Respect template state", 1)[1]
        captive = step9.split('if [[ "${BACKEND_ONLY}" -eq 1 && "${CAPTIVE_PAUSE_ACTIVE}" -eq 1 ]]; then', 1)[1].split("\nelif", 1)[0]
        self.assertNotIn("launchctl", captive)


class TestUninstallerAndNetwatch(unittest.TestCase):
    def test_uninstall_removes_awg_artifacts(self):
        text = _read("uninstall.sh")
        for needle in ("launchctl bootout system/com.vpnguard.awg", "rm -f /Library/LaunchDaemons/com.vpnguard.awg.plist",
                       "rm -f /usr/local/libexec/vpnguard-awg", "/var/log/vpnguard-awg.log",
                       "rm -rf /usr/local/etc/vpnguard", "rm -rf /var/db/vpnguard"):
            self.assertIn(needle, text)

    def test_netwatch_revives_the_active_engine_from_metadata(self):
        daemon = _read("app/VPNGuardApp/Sources/VPNGuardNetWatch/main.swift")
        self.assertIn('"/usr/local/etc/vpnguard/active_server.json"', daemon)
        src = _read("app/VPNGuardApp/Sources/NetWatchCore/NetWatchRecovery.swift")
        self.assertIn('"awg": "com.vpnguard.awg"', src)
        self.assertIn('"xray": "com.vpnguard.xray"', src)
        self.assertNotRegex(src, r'managedDaemons\s*=\s*\["com\.vpnguard\.xray"')
        self.assertIn('object["engine"]', src)


if __name__ == "__main__":
    unittest.main()
