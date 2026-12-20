#!/usr/bin/env python3
"""uninstall.sh is bundled into the app and run by Settings → Данные → «Удалить Nukero…» with --from-app."""
import os
import re
import subprocess
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
UNINSTALL = os.path.join(PROJECT_ROOT, "uninstall.sh")
BACKEND_COMMON = os.path.join(PROJECT_ROOT, "scripts", "backend-common.sh")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


class TestUninstallScript(unittest.TestCase):
    def run_uninstall(self, *args):
        return subprocess.run(["/bin/bash", UNINSTALL, *args], capture_output=True, text=True, timeout=30)

    def test_unknown_argument_is_rejected_before_anything_runs(self):
        result = self.run_uninstall("--keep-everything")
        self.assertEqual(result.returncode, 2)
        self.assertIn("Usage", result.stderr)
        self.assertNotIn("Uninstalling", result.stdout)

    @unittest.skipIf(os.geteuid() == 0, "as root this would really uninstall Nukero")
    def test_from_app_is_accepted_and_still_requires_root(self):
        result = self.run_uninstall("--from-app")
        self.assertEqual(result.returncode, 1)
        self.assertIn("must be run as root", result.stdout)

    def test_from_app_never_kills_the_app_that_runs_it(self):
        text = read(UNINSTALL)
        pkill = re.search(r'if \[\[ "\$\{FROM_APP\}" -eq 0 \]\]; then\n\s+pkill -x "NukeroApp"', text)
        self.assertIsNotNone(pkill, "pkill of NukeroApp must be skipped with --from-app")
        self.assertEqual(text.count('pkill -x "NukeroApp"'), 1)
        bootout = re.search(r'if \[\[ "\$\{FROM_APP\}" -eq 0 && [^\n]*\]\]; then\n\s+launchctl bootout "gui/', text)
        self.assertIsNotNone(bootout, "booting out the login agent would kill the app; skip it with --from-app")
        self.assertIn('rm -f "${TARGET_HOME}/Library/LaunchAgents/com.nukero.app.plist"', text)

    def test_backend_staging_bundles_uninstaller_outside_backend_hash(self):
        text = read(BACKEND_COMMON)
        self.assertIn('cp "${repo_root}/uninstall.sh" "${dest_dir}/uninstall.sh"', text)
        hash_fn = re.search(r"nukero_compute_backend_hash\(\) \{.*?\n\}", text, re.DOTALL)
        self.assertIsNotNone(hash_fn)
        self.assertNotIn("uninstall.sh", hash_fn.group(0),
                         "nothing installs uninstall.sh, so editing it must not offer a root reinstall")


if __name__ == "__main__":
    unittest.main()

class TestRecoveryGate(unittest.TestCase):
    def test_recovery_precedes_removal(self):
        text = read(UNINSTALL)
        self.assertNotIn("nukero off >/dev/null 2>&1 || true", text)
        self.assertIn("dns_backup.json", text)
        self.assertLess(text.index('nukero-pf-boot.sh" unlink'), text.index("rm -f /Library/LaunchDaemons/"))
        self.assertNotIn("tolower($0)", text)

    def test_off_failure_or_missing_cli_with_dns_backup_stops_cleanup(self):
        import tempfile
        from pathlib import Path
        gate = read(UNINSTALL).split("# 0. Recovery", 1)[1].split("# 1. Unload", 1)[0]
        gate = gate[gate.index("recovery_failed()"):]
        with tempfile.TemporaryDirectory() as tmp:
            gate = gate.replace("/usr/local/bin/nukero", "./cli").replace("/usr/local/etc/nukero/", "./").replace("/var/run/nukero/", "./")
            cli = Path(tmp, "cli")
            cli.write_text("#!/bin/bash\nexit 1\n")
            cli.chmod(0o755)
            for reason in ("off / DNS", "DNS backup still pending"):
                result = subprocess.run(["/bin/bash", "-c", gate], cwd=tmp, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(reason, result.stderr)
                cli.unlink(missing_ok=True)
                Path(tmp, "dns_backup.json").touch()
