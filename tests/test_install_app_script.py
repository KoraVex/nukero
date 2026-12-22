#!/usr/bin/env python3
"""Contract tests for scripts/install-app.sh."""
import os
import re
import stat
import subprocess
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SCRIPT = os.path.join(PROJECT_ROOT, "scripts", "install-app.sh")
UPDATER_SWIFT = os.path.join(
    PROJECT_ROOT,
    "app",
    "NukeroApp",
    "Sources",
    "NukeroApp",
    "Services",
    "GitHubReleaseUpdater.swift",
)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


class TestInstallAppScript(unittest.TestCase):
    def test_verify_only_rejects_bad_digest_before_signature_or_install(self):
        with tempfile.TemporaryDirectory() as work:
            result = subprocess.run(["bash", SCRIPT, "--verify-only"], cwd=work, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("SHA-256 mismatch", result.stderr)
            self.assertNotIn("Downloading", result.stdout)
            self.assertNotIn("--skip-signature", read(SCRIPT))
            self.assertNotIn("com.apple.quarantine", read(SCRIPT))

    def test_cleanup_after_successful_return_from_main(self):
        # End the install just before the download, letting main return normally.
        prefix = read(SCRIPT).split('    echo "Downloading Nukero', 1)[0]
        self.assertIn('trap ', prefix)
        with tempfile.TemporaryDirectory() as work:
            sentinel = os.path.join(work, "keep")
            os.mkdir(sentinel)
            script = prefix + '\n    return 0\n}\nmain --tag v1.7.0\n'
            result = subprocess.run(
                ["/bin/bash", "-c", script], capture_output=True, text=True,
                env=dict(os.environ, TMPDIR=work, tmpdir=sentinel), timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(os.listdir(work), ["keep"])

    def test_bash_syntax_and_executable(self):
        res = subprocess.run(["bash", "-n", SCRIPT], capture_output=True, text=True, timeout=15)
        self.assertEqual(res.returncode, 0, res.stderr)
        mode = os.stat(SCRIPT).st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "scripts/install-app.sh must be executable")

    def test_no_http_urls_and_main_wrapper(self):
        text = read(SCRIPT)
        self.assertNotIn("http://", text)
        self.assertIn("--proto '=https'", text)
        lines = [line.strip() for line in text.splitlines() if line.strip()]
        self.assertEqual(lines[-1], 'main "$@"', "main \"$@\" must be the last non-empty line")

    def test_ed25519_keys_match_github_release_updater(self):
        swift_src = read(UPDATER_SWIFT)
        primary = re.search(r'embeddedPublicKeyBase64\s*=\s*"([^"]+)"', swift_src)
        self.assertIsNotNone(primary)
        backup_block = re.search(r'backupPublicKeysBase64:\s*\[String\]\s*=\s*\[(.*?)\]', swift_src, re.DOTALL)
        self.assertIsNotNone(backup_block)
        expected_keys = [primary.group(1)] + re.findall(r'"([A-Za-z0-9+/=]{40,})"', backup_block.group(1))

        script_src = read(SCRIPT)
        script_block = re.search(r'NUKERO_TRUSTED_PUBKEYS=\((.*?)\)', script_src, re.DOTALL)
        self.assertIsNotNone(script_block)
        actual_keys = re.findall(r'"([A-Za-z0-9+/=]{40,})"', script_block.group(1))

        self.assertEqual(actual_keys, expected_keys)

    def test_refuses_x86_64_architecture(self):
        with tempfile.TemporaryDirectory() as fake_bin:
            fake_uname = os.path.join(fake_bin, "uname")
            with open(fake_uname, "w", encoding="utf-8") as f:
                f.write('#!/bin/bash\nif [ "$1" = "-s" ]; then echo Darwin; elif [ "$1" = "-m" ]; then echo x86_64; else /usr/bin/uname "$@"; fi\n')
            os.chmod(fake_uname, 0o755)
            env = dict(os.environ, PATH=f"{fake_bin}:/usr/bin:/bin")
            res = subprocess.run(["/bin/bash", SCRIPT, "--tag", "v4.0.0"], capture_output=True, text=True, env=env, timeout=15)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("Apple Silicon (arm64) only", res.stderr)

    def test_fail_closed_without_swift_clt(self):
        with tempfile.TemporaryDirectory() as fake_bin, tempfile.TemporaryDirectory() as tmp:
            # Stub swift to fail (simulating missing Command Line Tools).
            fake_swift = os.path.join(fake_bin, "swift")
            with open(fake_swift, "w", encoding="utf-8") as f:
                f.write("#!/bin/bash\nexit 1\n")
            os.chmod(fake_swift, 0o755)

            zip_path = os.path.join(tmp, "test.zip")
            sig_path = os.path.join(tmp, "test.zip.sig")
            with open(zip_path, "wb") as f:
                f.write(b"dummy")
            with open(sig_path, "w", encoding="utf-8") as f:
                f.write("AAAA")

            # Source the script without executing main (strip trailing main "$@") and invoke verify_ed25519_signature.
            stripped = "\n".join(read(SCRIPT).splitlines()[:-1])
            script_copy = os.path.join(tmp, "lib.sh")
            with open(script_copy, "w", encoding="utf-8") as f:
                f.write(stripped + "\n")

            env = dict(os.environ, PATH=f"{fake_bin}:/usr/bin:/bin")
            res = subprocess.run(
                ["/bin/bash", "-c", f'source "{script_copy}" && verify_ed25519_signature "{zip_path}" "{sig_path}"'],
                capture_output=True,
                text=True,
                env=env,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("xcode-select --install", res.stderr)


if __name__ == "__main__":
    unittest.main()
