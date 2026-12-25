#!/usr/bin/env python3
"""File and app replacement helpers shared by install.sh, update.sh and build_app.sh."""
import os
import re
import stat
import subprocess
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))


def bash(body, *args):
    script = f'source "{PROJECT_ROOT}/scripts/backend-common.sh"; source "{PROJECT_ROOT}/scripts/frontend-common.sh"\n{body}'
    return subprocess.run(["/bin/bash", "-c", "set -euo pipefail\n" + script, "test", *args],
                          capture_output=True, text=True, timeout=30)


def write(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(path, mode)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


class TestInstallFile(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.src, self.dst = os.path.join(self.dir, "src"), os.path.join(self.dir, "out", "tool")
        write(self.src, "new")
        write(self.dst, "old")
        self.owner = f"{os.getuid()}:{os.getgid()}"

    def test_replaces_by_rename_and_keeps_setuid(self):
        with open(self.dst, encoding="utf-8") as running:
            res = bash('nukero_install_file "$1" 4750 "$2" "$3"', self.owner, self.src, self.dst)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(running.read(), "old", "an open file must keep its inode")
        self.assertEqual(read(self.dst), "new")
        self.assertEqual(stat.S_IMODE(os.stat(self.dst).st_mode), 0o4750)
        self.assertEqual(os.listdir(os.path.dirname(self.dst)), ["tool"])

    def test_failure_keeps_the_old_file_and_no_leftovers(self):
        res = bash('nukero_install_file "$1" 755 "$2" "$3"', self.owner, self.src + ".missing", self.dst)
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(read(self.dst), "old")
        self.assertEqual(os.listdir(os.path.dirname(self.dst)), ["tool"])

    def test_installer_never_writes_root_run_files_in_place(self):
        text = read(os.path.join(PROJECT_ROOT, "install.sh"))
        self.assertNotRegex(text, r"(?m)^\s*cp .*\s/usr/local/(bin|libexec)/\S+$")
        self.assertNotRegex(text, r"-o /usr/local/")
        self.assertIn("nukero_install_file root:admin 4750 ", text)

    def test_user_writable_homebrew_never_shadows_system_tools(self):
        paths = re.findall(r'export PATH="([^"]+)"', read(os.path.join(PROJECT_ROOT, "install.sh")))
        self.assertEqual(paths, ["/usr/bin:/bin:/usr/sbin:/sbin", "$PATH:/usr/local/bin:/opt/homebrew/bin"])


class TestSwapAppBundle(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.apps = os.path.join(tmp.name, "Applications")
        self.target = os.path.join(self.apps, "Nukero.app")
        self.built = os.path.join(tmp.name, "build", "Nukero.app")
        self.binary = os.path.join("Contents", "MacOS", "NukeroApp")
        write(os.path.join(self.target, self.binary), "old", 0o755)
        write(os.path.join(self.built, self.binary), "new", 0o755)

    def assert_only_app(self, content):
        self.assertEqual(os.listdir(self.apps), ["Nukero.app"])
        self.assertEqual(read(os.path.join(self.target, self.binary)), content)

    def test_swaps_and_cleans_up(self):
        res = bash('nukero_swap_app_bundle "$1" "$2"; nukero_recover_app_swap', self.built, self.target)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assert_only_app("new")

    def test_incomplete_build_keeps_the_installed_app(self):
        os.remove(os.path.join(self.built, self.binary))
        res = bash('nukero_swap_app_bundle "$1" "$2"', self.built, self.target)
        self.assertNotEqual(res.returncode, 0)
        self.assert_only_app("old")

    def test_failed_or_interrupted_rename_restores_the_previous_app(self):
        # `mv` of the new bundle fails (or the script dies there); everything else is real.
        for action in ("return 1", "exit 1"):
            with self.subTest(action):
                res = bash('trap nukero_recover_app_swap EXIT\n'
                           'mv() { case "$1" in *.new.*) %s ;; esac; command mv "$@"; }\n'
                           'nukero_swap_app_bundle "$1" "$2"' % action, self.built, self.target)
                self.assertNotEqual(res.returncode, 0)
                self.assert_only_app("old")


class TestReadVersion(unittest.TestCase):
    def test_reads_version_and_refuses_a_missing_or_empty_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertNotEqual(bash('nukero_read_version "$1"', tmp).returncode, 0)
            write(os.path.join(tmp, "VERSION"), "\n")
            self.assertNotEqual(bash('nukero_read_version "$1"', tmp).returncode, 0)
            write(os.path.join(tmp, "VERSION"), "1.2.3\n")
            self.assertEqual(bash('nukero_read_version "$1"', tmp).stdout, "1.2.3\n")


if __name__ == "__main__":
    unittest.main()
