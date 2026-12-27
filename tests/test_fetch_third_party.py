#!/usr/bin/env python3
"""scripts/fetch-third-party.sh must refuse anything but the pinned, checksum-verified Xray archive
and the GOSUMDB + h1:-verified custom minimal sing-box build (ADR 0006)."""
import hashlib
import os
import platform
import re
import subprocess
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SCRIPT = os.path.join(PROJECT_ROOT, "scripts", "fetch-third-party.sh")
BACKEND_COMMON = os.path.join(PROJECT_ROOT, "scripts", "backend-common.sh")
BUILD_TOOLS_SCRIPT = os.path.join(PROJECT_ROOT, "scripts", "fetch-build-tools.sh")


class TestFetchThirdParty(unittest.TestCase):
    def run_script(self, *args, archive_dir=None):
        env = dict(os.environ)
        if archive_dir:
            env["NUKERO_THIRD_PARTY_ARCHIVE_DIR"] = archive_dir
        return subprocess.run(["/bin/bash", SCRIPT, *args], capture_output=True, text=True, env=env, timeout=60)

    def test_tampered_archive_is_rejected_and_nothing_is_written(self):
        with tempfile.TemporaryDirectory() as archives, tempfile.TemporaryDirectory() as out:
            with open(os.path.join(archives, "Xray-macos-arm64-v8a.zip"), "wb") as f:
                f.write(b"not the pinned upstream archive")
            dest = os.path.join(out, "third_party")
            res = self.run_script(dest, "arm64", archive_dir=archives)
            self.assertEqual(res.returncode, 1, res.stderr)
            self.assertIn("SHA-256 mismatch for Xray-macos-arm64-v8a.zip", res.stderr)
            self.assertFalse(os.path.exists(dest))

    def test_unsupported_architecture_is_refused(self):
        with tempfile.TemporaryDirectory() as out:
            res = self.run_script(os.path.join(out, "third_party"), "x86_64")
            self.assertEqual(res.returncode, 2)
            self.assertIn("Apple Silicon only", res.stderr)

    def test_pins_are_full_sha256_over_https_and_custom_singbox_is_pinned(self):
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        pins = re.findall(r'^        XRAY_SHA256="([0-9a-f]*)"', text, re.MULTILINE)
        self.assertEqual(len(pins), 1)
        self.assertRegex(pins[0], r"^[0-9a-f]{64}$")
        self.assertRegex(text, r'(?m)^SINGBOX_MODULE_SUM="h1:[A-Za-z0-9+/=]{43,}"$')
        self.assertIn('SINGBOX_BUILD_TAGS="with_gvisor,with_clash_api,badlinkname,tfogo_checklinkname0"', text)
        self.assertIn("--proto '=https'", text)
        self.assertNotIn("python-build-standalone", text)
        self.assertNotIn("CPython", text)

    def test_rulesets_are_pinned_to_commits_and_sha256(self):
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        self.assertRegex(text, r'(?m)^GEOSITE_COMMIT="[0-9a-f]{40}"$')
        self.assertNotIn("GEOIP_COMMIT", text, "geoip-ru.srs is built from RIR statistics, not downloaded")
        entries = re.findall(r'^    "([a-z0-9-]+\.srs)\|(https://[^|]+)\|([0-9a-f]*)"$', text, re.MULTILINE)
        self.assertEqual({e[0] for e in entries}, {"geosite-ru.srs", "geosite-category-ads-all.srs"})
        for name, url, sha in entries:
            self.assertRegex(sha, r"^[0-9a-f]{64}$", name)
            self.assertNotIn("/rule-set/", url, f"{name} must be pinned to a commit, not the moving branch")
            self.assertRegex(url, r"/\$\{GEOSITE_COMMIT\}/")
        self.assertFalse(os.path.exists(os.path.join(PROJECT_ROOT, "scripts", "fetch-rulesets.sh")))
        self.assertIn('"${SCRIPT_DIR}/build-geoip-ru.sh" "${STAGE}/sing-box" "${STAGE}/rulesets/geoip-ru.srs"', text)

    def test_custom_singbox_build_is_byte_reproducible(self):
        explicit = os.environ.get("NUKERO_BUILD_TOOLS_DIR")
        if explicit and os.access(os.path.join(explicit, "go", "bin", "go"), os.X_OK):
            tools = explicit
        else:
            with open(BUILD_TOOLS_SCRIPT, "rb") as f:
                pin = hashlib.sha256(f.read()).hexdigest()[:16]
            candidate = os.path.expanduser(f"~/Library/Caches/Nukero/build-tools/{platform.machine()}-{pin}")
            tools = candidate if os.access(os.path.join(candidate, "go", "bin", "go"), os.X_OK) else None
        if not tools:
            self.skipTest("pinned Go toolchain not cached")
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        ver = re.search(r'^SINGBOX_VERSION="([^"]+)"$', text, re.MULTILINE).group(1)
        mod_sum = re.search(r'^SINGBOX_MODULE_SUM="([^"]+)"$', text, re.MULTILINE).group(1)
        tags = re.search(r'^SINGBOX_BUILD_TAGS="([^"]+)"$', text, re.MULTILINE).group(1)
        # Skip if module isn't already in local gomod cache (avoid slow network download in unit test)
        mod_dir = os.path.join(tools, "gomod", f"github.com/sagernet/sing-box@v{ver}")
        if not os.path.isdir(mod_dir):
            self.skipTest("sing-box module not yet in local gomod cache")
        with tempfile.TemporaryDirectory() as tmp:
            b1 = os.path.join(tmp, "sb1")
            b2 = os.path.join(tmp, "sb2")
            lic = os.path.join(tmp, "sing-box.LICENSE")
            notic = os.path.join(tmp, "sing-box.THIRD_PARTY.txt")
            cmd = (
                'set -e; source "$1"; '
                'nukero_build_singbox "$2" "$3" "$4" "$5" "$6" "$8" "$9"; '
                'nukero_build_singbox "$2" "$3" "$4" "$5" "$7"'
            )
            env = dict(os.environ, NUKERO_BUILD_TOOLS_DIR=tools, NUKERO_ARCH="arm64")
            res = subprocess.run(
                ["/bin/bash", "-c", cmd, "sb", BACKEND_COMMON, PROJECT_ROOT, ver, mod_sum, tags, b1, b2, lic, notic],
                capture_output=True, text=True, env=env, timeout=300
            )
            self.assertEqual(res.returncode, 0, res.stderr[-2000:])
            with open(b1, "rb") as f1, open(b2, "rb") as f2:
                h1 = hashlib.sha256(f1.read()).hexdigest()
                h2 = hashlib.sha256(f2.read()).hexdigest()
            self.assertEqual(h1, h2, "custom sing-box build must be byte-reproducible")
            self.assertGreater(os.path.getsize(lic), 100)
            self.assertGreater(os.path.getsize(notic), 100)


class TestThirdPartyPinsReachUsers(unittest.TestCase):
    """Bumping only a sing-box/Xray pin must change backend.sha256, or installed users are never offered it."""

    def backend_hash(self, root):
        cmd = 'source "$1/scripts/backend-common.sh" && nukero_compute_backend_hash "$2"'
        res = subprocess.run(["/bin/bash", "-c", cmd, "_", PROJECT_ROOT, root],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(res.returncode, 0, res.stderr)
        return res.stdout.strip()

    def test_pin_bump_changes_backend_hash(self):
        import shutil
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("src", "scripts"):
                shutil.copytree(os.path.join(PROJECT_ROOT, name), os.path.join(tmp, name),
                                ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
            shutil.copy2(os.path.join(PROJECT_ROOT, "install.sh"), tmp)
            swift_dst = os.path.join(tmp, "app", "NukeroApp")
            os.makedirs(swift_dst, exist_ok=True)
            shutil.copy2(os.path.join(PROJECT_ROOT, "app", "NukeroApp", "Package.swift"), swift_dst)
            shutil.copytree(
                os.path.join(PROJECT_ROOT, "app", "NukeroApp", "Sources"),
                os.path.join(swift_dst, "Sources"),
            )
            before = self.backend_hash(tmp)
            self.assertEqual(before, self.backend_hash(PROJECT_ROOT))
            for script in ("fetch-third-party.sh", "build-geoip-ru.sh"):
                with self.subTest(script=script):
                    before = self.backend_hash(tmp)
                    with open(os.path.join(tmp, "scripts", script), "a") as f:
                        f.write("\n# pin bump\n")
                    self.assertNotEqual(before, self.backend_hash(tmp))

    def test_bundle_carries_the_pin_script_so_its_hash_matches(self):
        with open(BACKEND_COMMON) as f:
            body = f.read()
        self.assertIn('cp "${repo_root}/scripts/fetch-third-party.sh" "${dest_dir}/scripts/fetch-third-party.sh"', body)

    def test_cache_survives_installer_edits_but_not_pin_or_build_edits(self):
        """An edit of unrelated installer code must not rebuild sing-box and download Xray again."""
        import shutil

        def cache_dir(edit=None):
            with tempfile.TemporaryDirectory() as tmp:
                scripts = os.path.join(tmp, "scripts")
                shutil.copytree(os.path.join(PROJECT_ROOT, "scripts"), scripts)
                if edit:
                    name, old, new = edit
                    path = os.path.join(scripts, name)
                    with open(path) as f:
                        body = f.read()
                    self.assertIn(old, body)
                    with open(path, "w") as f:
                        f.write(body.replace(old, new, 1))
                fake = os.path.join(tmp, "fake")
                os.makedirs(fake)
                script = (
                    'source "$1/scripts/backend-common.sh"; export HOME="$2"; unset NUKERO_THIRD_PARTY_DIR; '
                    'nukero_ensure_third_party_dir "$1" 2>/dev/null'
                )
                # Every copy gets the same early exit, so the pins stay comparable and nothing is downloaded.
                real = os.path.join(scripts, "fetch-third-party.sh")
                with open(real) as f:
                    body = f.read()
                with open(real, "w") as f:
                    f.write("#!/bin/bash\nexit 0\n" + body)
                res = subprocess.run(["/bin/bash", "-c", script, "_", tmp, fake],
                                     capture_output=True, text=True, timeout=30)
                self.assertEqual(res.returncode, 0, res.stderr)
                return os.path.basename(res.stdout.strip())

        base = cache_dir()
        self.assertTrue(base)
        self.assertEqual(base, cache_dir(("backend-common.sh", "Installation failed: dns-sync", "Installation failed: DNS")))
        self.assertNotEqual(base, cache_dir(("backend-common.sh", "nukero_build_singbox: go build failed", "changed build")))
        self.assertNotEqual(base, cache_dir(("fetch-third-party.sh", 'XRAY_VERSION="', '# pin bump\nXRAY_VERSION="')))

    def test_ensure_third_party_rejects_stale_env_dir_and_update_sh_strips_it(self):
        with tempfile.TemporaryDirectory() as empty_dir:
            for name in ("sing-box", "xray", "rulesets/geosite-ru.srs"):
                path = os.path.join(empty_dir, name)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w") as f:
                    f.write("present")
                os.chmod(path, 0o755)
            env = dict(os.environ, NUKERO_THIRD_PARTY_DIR=empty_dir)
            res = subprocess.run(
                ["/bin/bash", "-c", 'source "$1" && nukero_ensure_third_party_dir "$2"', "_", BACKEND_COMMON, PROJECT_ROOT],
                capture_output=True, text=True, env=env, timeout=15
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("lacks sing-box/xray/rulesets", res.stderr)

        with open(os.path.join(PROJECT_ROOT, "update.sh")) as f:
            update_body = f.read()
        self.assertIn("unset NUKERO_BUILD_TOOLS_DIR NUKERO_THIRD_PARTY_DIR", update_body)
        self.assertIn("env -u NUKERO_THIRD_PARTY_DIR -u NUKERO_BUILD_TOOLS_DIR open -a", update_body)


if __name__ == "__main__":
    unittest.main()
