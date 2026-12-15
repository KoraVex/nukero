#!/usr/bin/env python3
"""Install-time contract of the AmneziaWG engine: LaunchDaemon, installer, uninstaller, netwatch."""
import os
import plistlib
import re
import sys
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))

AWG_BIN = "/usr/local/libexec/nukero-awg"
AWG_CONF_PATH = "/usr/local/etc/nukero/awg.json"
AWG_STATUS_DIR = "/var/db/nukero/awg"
LOG_AWG_PATH = "/var/log/nukero-awg.log"
AWG_LABEL = "com.nukero.awg"


def _read(rel):
    with open(os.path.join(PROJECT_ROOT, rel), encoding="utf-8") as f:
        return f.read()


def _plist(rel):
    with open(os.path.join(PROJECT_ROOT, rel), "rb") as f:
        return plistlib.load(f)


class TestAwgLaunchDaemon(unittest.TestCase):
    def test_plist_matches_engine_table_and_runs_unprivileged(self):
        awg = _plist("src/awg/com.nukero.awg.plist")
        self.assertEqual(awg["Label"], AWG_LABEL)
        self.assertEqual(awg["ProgramArguments"], [AWG_BIN, "run", "-c", AWG_CONF_PATH])
        self.assertEqual(awg["UserName"], "_nukero_proxy")
        self.assertEqual(awg["GroupName"], "nukero-proxy")
        self.assertEqual(awg["StandardOutPath"], LOG_AWG_PATH)
        self.assertEqual(awg["StandardErrorPath"], LOG_AWG_PATH)

    def test_plist_has_the_same_shape_as_xray(self):
        awg = _plist("src/awg/com.nukero.awg.plist")
        xray = _plist("src/xray/com.nukero.xray.plist")
        self.assertEqual(set(awg), set(xray))
        for key in ("UserName", "GroupName", "RunAtLoad", "KeepAlive", "ExitTimeOut"):
            self.assertEqual(awg[key], xray[key], key)


class TestInstaller(unittest.TestCase):
    def setUp(self):
        self.install = _read("install.sh")

    def test_never_builds_go_as_root(self):
        self.assertNotRegex(self.install, r"\bgo (build|run|install)\b")
        self.assertNotIn("nukero_build_awg", self.install)

    def test_binary_installed_atomically_from_payload(self):
        self.assertIn('"${SCRIPT_DIR}/libexec/nukero-awg"', self.install)
        self.assertIn('AWG_TMP="$(mktemp "/usr/local/libexec/.nukero-awg.XXXXXX")"', self.install)
        self.assertIn('chown root:wheel "${AWG_TMP}"', self.install)
        self.assertIn('chmod 755 "${AWG_TMP}"', self.install)
        self.assertIn('mv -f "${AWG_TMP}" "${INSTALLED_AWG}"', self.install)
        self.assertIn('/usr/local/etc/nukero/awg.sha256', self.install)
        self.assertEqual(AWG_BIN, "/usr/local/libexec/nukero-awg")

    def test_plist_log_and_status_dir_permissions(self):
        self.assertIn('cp "${SCRIPT_DIR}/src/awg/com.nukero.awg.plist" /Library/LaunchDaemons/com.nukero.awg.plist', self.install)
        self.assertIn("chmod 644 /Library/LaunchDaemons/com.nukero.awg.plist", self.install)
        self.assertIn("chown _nukero_proxy:nukero-proxy /var/log/nukero-xray.log /var/log/nukero-awg.log", self.install)
        self.assertIn(f"mkdir -p {AWG_STATUS_DIR}", self.install)
        self.assertIn(f"chown _nukero_proxy:nukero-proxy {AWG_STATUS_DIR}", self.install)
        self.assertIn(f"chmod 755 {AWG_STATUS_DIR}", self.install)

    def test_go_sources_are_not_copied_into_the_cli_share(self):
        self.assertNotIn('cp -R "${SCRIPT_DIR}/src" /usr/local/share/nukero/src', self.install)
        self.assertIn("rm -rf /usr/local/share/nukero/src", self.install)

    def test_step9_starts_only_the_active_engine(self):
        step9 = self.install.split("# 9. Respect template state", 1)[1]
        self.assertIn("/usr/local/bin/nukero internal active-engine", step9)
        self.assertIn("/usr/local/bin/nukero internal sync-awg", step9)
        # Template xray.json only blocks arming while Xray is the engine.
        self.assertRegex(step9, r'if \[\[ "\$\{ACTIVE_ENGINE\}" == "xray" && -f "/usr/local/etc/nukero/xray.json" \]\]')
        arm = step9.split("Bootstrapping daemons", 1)[1].split("\nfi\n", 1)[0]
        self.assertIn('launchctl disable "system/${OTHER_ENGINE_LABEL}"', arm)
        self.assertIn('launchctl bootout "system/${OTHER_ENGINE_LABEL}"', arm)
        self.assertIn('launchctl kickstart -k "system/${ENGINE_LABEL}"', arm)
        self.assertNotIn("system/com.nukero.xray", arm)
        self.assertLess(arm.index('disable "system/${OTHER_ENGINE_LABEL}"'), arm.index('bootstrap system "/Library/LaunchDaemons/${ENGINE_LABEL}.plist"'))
        # Disarmed branches keep both engines disabled.
        for branch in ("Template xray.json detected", "Respecting desired_state=off"):
            body = step9.split(branch, 1)[1].split("\nelif", 1)[0]
            self.assertIn("com.nukero.xray com.nukero.awg", body, branch)

    def test_captive_backend_only_update_leaves_daemons_alone(self):
        step9 = self.install.split("# 9. Respect template state", 1)[1]
        captive = step9.split('if [[ "${BACKEND_ONLY}" -eq 1 && "${CAPTIVE_PAUSE_ACTIVE}" -eq 1 ]]; then', 1)[1].split("\nelif", 1)[0]
        self.assertNotIn("launchctl", captive)


class TestUninstallerAndNetwatch(unittest.TestCase):
    def test_uninstall_removes_awg_artifacts(self):
        text = _read("uninstall.sh")
        for needle in ("launchctl bootout system/com.nukero.awg", "rm -f /Library/LaunchDaemons/com.nukero.awg.plist",
                       "rm -f /usr/local/libexec/nukero-awg", "/var/log/nukero-awg.log",
                       "rm -rf /usr/local/etc/nukero", "rm -rf /var/db/nukero"):
            self.assertIn(needle, text)

    def test_netwatch_revives_the_active_engine_from_metadata(self):
        daemon = _read("app/NukeroApp/Sources/NukeroNetWatch/main.swift")
        self.assertIn('"/usr/local/etc/nukero/active_server.json"', daemon)
        src = _read("app/NukeroApp/Sources/NetWatchCore/NetWatchRecovery.swift")
        self.assertIn('"awg": "com.nukero.awg"', src)
        self.assertIn('"xray": "com.nukero.xray"', src)
        self.assertNotRegex(src, r'managedDaemons\s*=\s*\["com\.nukero\.xray"')
        self.assertIn('object["engine"]', src)


if __name__ == "__main__":
    unittest.main()
