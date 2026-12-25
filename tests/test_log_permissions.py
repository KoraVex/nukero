#!/usr/bin/env python3
"""Nukero logs (live and rotated `.1`) are never readable by other local users."""
import os
import stat
import subprocess
import sys
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))


def _mode(path: str) -> int:
    return stat.S_IMODE(os.lstat(path).st_mode)


class TestSecureLogBackups(unittest.TestCase):
    """`nukero_secure_log_backups` (scripts/backend-common.sh), run by install.sh on every install/update."""

    def _run(self, directory: str) -> None:
        script = f'source "{PROJECT_ROOT}/scripts/backend-common.sh" && nukero_secure_log_backups "$1"'
        subprocess.run(["bash", "-c", script, "bash", directory], check=True, timeout=10)

    def test_world_readable_backups_are_removed_and_others_narrowed(self):
        with tempfile.TemporaryDirectory() as d:
            legacy = os.path.join(d, "nukero-singbox.log.1")
            proxy = os.path.join(d, "nukero-xray.log.1")
            private = os.path.join(d, "nukero-cli.log.1")
            live = os.path.join(d, "nukero-singbox.log")
            foreign = os.path.join(d, "system.log.1")
            for path, mode in ((legacy, 0o644), (proxy, 0o660), (private, 0o600), (live, 0o640), (foreign, 0o644)):
                with open(path, "w") as f:
                    f.write("x")
                os.chmod(path, mode)
            target = os.path.join(d, "target")
            with open(target, "w") as f:
                f.write("keep")
            os.chmod(target, 0o644)
            link = os.path.join(d, "nukero-awg.log.1")
            os.symlink(target, link)

            self._run(d)

            self.assertFalse(os.path.exists(legacy), "world-readable backup may hold visited domains")
            self.assertEqual(_mode(proxy), 0o640)
            self.assertEqual(_mode(private), 0o600)
            self.assertEqual(_mode(live), 0o640, "live logs are left to the install step that owns them")
            self.assertEqual(_mode(foreign), 0o644, "only Nukero's own logs are touched")
            self.assertTrue(os.path.islink(link), "symlinks are never followed or acted upon")
            self.assertEqual(_mode(target), 0o644)

    def test_empty_directory_is_fine(self):
        with tempfile.TemporaryDirectory() as d:
            self._run(d)

    def test_install_runs_it_with_the_log_setup(self):
        with open(os.path.join(PROJECT_ROOT, "install.sh"), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("nukero_secure_log_backups /var/log", text)
        self.assertLess(text.index("nukero_secure_log_backups /var/log"), text.index("chmod 640 /var/log/nukero{,-netwatch,-singbox,-xray,-awg}.log"))


class TestNetwatchRotation(unittest.TestCase):
    def test_netwatch_backup_is_not_world_readable(self):
        path = os.path.join(PROJECT_ROOT, "app/NukeroApp/Sources/NetWatchCore/NetWatchLogRotation.swift")
        with open(path, encoding="utf-8") as f:
            src = f.read()
        # The mode ceiling lives in CoreRuntime.LogRotation; netwatch must not rotate on its own.
        self.assertIn("LogRotation.rotateInPlaceIfNeeded(", src)
        self.assertNotIn("0o6", src)
        with open(os.path.join(PROJECT_ROOT, "app/NukeroApp/Sources/NukeroSchema/NukeroPaths.swift"), encoding="utf-8") as f:
            self.assertRegex(f.read(), r"logMaxMode\b[^\n]*= 0o640")


if __name__ == "__main__":
    unittest.main()
