#!/usr/bin/env python3
"""scripts/fetch-build-tools.sh pins the Go toolchain that builds nukero-awg; it is a build tool only."""
import os
import re
import shutil
import subprocess
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SCRIPT = os.path.join(PROJECT_ROOT, "scripts", "fetch-build-tools.sh")
BACKEND_COMMON = os.path.join(PROJECT_ROOT, "scripts", "backend-common.sh")
GO_MOD = os.path.join(PROJECT_ROOT, "src", "awg", "go.mod")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


class TestFetchBuildTools(unittest.TestCase):
    def run_script(self, *args, archive_dir=None):
        env = dict(os.environ)
        if archive_dir:
            env["NUKERO_BUILD_TOOLS_ARCHIVE_DIR"] = archive_dir
        return subprocess.run(["/bin/bash", SCRIPT, *args], capture_output=True, text=True, env=env, timeout=60)

    def pinned_version(self):
        m = re.search(r'^GO_VERSION="([0-9.]+)"$', read(SCRIPT), re.MULTILINE)
        self.assertIsNotNone(m)
        return m.group(1)

    def test_pin_is_full_sha256_over_https_from_go_dev(self):
        text = read(SCRIPT)
        pins = re.findall(r'GO_SHA256="([0-9a-f]*)"', text)
        self.assertEqual(len(pins), 1)
        self.assertRegex(pins[0], r"^[0-9a-f]{64}$")
        self.assertIn('GO_URL="https://go.dev/dl/${GO_ASSET}"', text)
        self.assertIn("--proto '=https'", text)
        # The extracted toolchain must report exactly the pinned version.
        self.assertIn('"go${GO_VERSION}"', text)

    def test_go_mod_toolchain_matches_the_pin(self):
        mod = read(GO_MOD)
        self.assertIn(f"toolchain go{self.pinned_version()}", mod)
        self.assertRegex(mod, r"(?m)^module nukero\.local/awg$")
        # Only the official upstream (plus golang.org/x and gvisor.dev/gvisor it already pulls in) as
        # direct dependencies: no own third-party libraries.
        self.assertRegex(mod, r"github\.com/amnezia-vpn/amneziawg-go/v3 v3\.1\.20261116\b")
        first_block = re.search(r"require \(\n(.*?)\n\)", mod, re.DOTALL)
        direct = [line.split()[0] for line in first_block.group(1).splitlines() if "// indirect" not in line]
        for module in direct:
            self.assertTrue(
                module in ("github.com/amnezia-vpn/amneziawg-go/v3", "gvisor.dev/gvisor")
                or module.startswith("golang.org/x/"),
                f"unexpected direct dependency {module}",
            )

    def test_tampered_archive_is_rejected_and_nothing_is_written(self):
        with tempfile.TemporaryDirectory() as archives, tempfile.TemporaryDirectory() as out:
            with open(os.path.join(archives, f"go{self.pinned_version()}.darwin-arm64.tar.gz"), "wb") as f:
                f.write(b"not the pinned upstream archive")
            dest = os.path.join(out, "build-tools")
            res = self.run_script(dest, "arm64", archive_dir=archives)
            self.assertEqual(res.returncode, 1, res.stderr)
            self.assertIn("SHA-256 mismatch", res.stderr)
            self.assertFalse(os.path.exists(os.path.join(dest, "go")))

    def test_unsupported_architecture_is_refused(self):
        with tempfile.TemporaryDirectory() as out:
            res = self.run_script(os.path.join(out, "build-tools"), "x86_64")
            self.assertEqual(res.returncode, 2)
            self.assertIn("Apple Silicon only", res.stderr)


class TestToolchainStaysOutOfTheBundle(unittest.TestCase):
    def test_cache_is_separate_from_third_party(self):
        body = read(BACKEND_COMMON)
        self.assertIn("Library/Caches/Nukero/build-tools/", body)
        # third_party/ is rsynced into the bundle wholesale: the toolchain must never land there.
        self.assertNotIn("third_party/go", body)
        self.assertIn("NUKERO_BUILD_TOOLS_DIR", body)

    def test_build_is_pinned_and_hermetic(self):
        body = read(BACKEND_COMMON)
        for needle in (
            "GOTOOLCHAIN=local",
            'GOFLAGS="-mod=readonly -trimpath"',
            "CGO_ENABLED=0",
            'GOSUMDB="sum.golang.org"',
            "GOENV=off",
            "GOWORK=off",
            '-ldflags="-s -w -buildid="',
            "env -i",
        ):
            self.assertIn(needle, body)
        self.assertNotIn("GOSUMDB=off", body)
        self.assertNotIn("GONOSUMCHECK", body)
        self.assertIn('nukero_build_awg "${repo_root}" "${dest_dir}/libexec/nukero-awg"', body)

    def test_awg_binary_is_excluded_from_hash_and_copies(self):
        body = read(BACKEND_COMMON)
        self.assertIn("! -name 'nukero-awg'", body)
        self.assertIn("--exclude='/src/awg/nukero-awg'", body)
        self.assertIn("--exclude='nukero-awg'", body)

    def test_ci_and_release_use_the_same_script_not_setup_go(self):
        for wf in ("ci.yml", "release.yml"):
            text = read(os.path.join(PROJECT_ROOT, ".github", "workflows", wf))
            self.assertIn("scripts/fetch-build-tools.sh", text, wf)
            self.assertNotIn("setup-go", text, wf)
            self.assertIn("go test -race", text, wf)
            self.assertIn("go vet ./...", text, wf)
        release = read(os.path.join(PROJECT_ROOT, ".github", "workflows", "release.yml"))
        self.assertIn("libexec/nukero-awg", release)
        self.assertIn("NUKERO_BUILD_TOOLS_DIR", release)

    def test_dependabot_watches_the_go_module(self):
        text = read(os.path.join(PROJECT_ROOT, ".github", "dependabot.yml"))
        self.assertRegex(text, r"package-ecosystem: gomod\s+directory: /src/awg")


class TestBuildToolsPinReachesUsers(unittest.TestCase):
    """Bumping only the Go pin (or the awg sources) must change backend.sha256 so users get the rebuilt engine."""

    def backend_hash(self, root):
        cmd = 'source "$1/scripts/backend-common.sh" && nukero_compute_backend_hash "$2"'
        res = subprocess.run(["/bin/bash", "-c", cmd, "_", PROJECT_ROOT, root],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(res.returncode, 0, res.stderr)
        return res.stdout.strip()

    def test_pin_bump_and_source_edit_change_backend_hash(self):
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
            # A built binary next to the sources is not part of the hash.
            with open(os.path.join(tmp, "src", "awg", "nukero-awg"), "wb") as f:
                f.write(b"\xcf\xfa\xed\xfe binary")
            self.assertEqual(before, self.backend_hash(tmp))
            # Editing Go unit tests must NOT change backend.sha256.
            with open(os.path.join(tmp, "src", "awg", "internal", "daemon", "plain_wireguard_test.go"), "a") as f:
                f.write("\n// go test comment\n")
            self.assertEqual(before, self.backend_hash(tmp))
            # Editing GUI-only Swift sources must NOT change backend.sha256.
            with open(os.path.join(swift_dst, "Sources", "NukeroApp", "App", "NukeroApp.swift"), "a") as f:
                f.write("\n// ui comment\n")
            self.assertEqual(before, self.backend_hash(tmp))
            # Editing a Swift backend target MUST change backend.sha256.
            with open(os.path.join(swift_dst, "Sources", "StateCore", "PauseStateStore.swift"), "a") as f:
                f.write("\n// backend comment\n")
            swift_edited = self.backend_hash(tmp)
            self.assertNotEqual(before, swift_edited)
            with open(os.path.join(tmp, "scripts", "fetch-build-tools.sh"), "a") as f:
                f.write("\n# pin bump\n")
            bumped = self.backend_hash(tmp)
            self.assertNotEqual(swift_edited, bumped)
            with open(os.path.join(tmp, "src", "awg", "internal", "config", "config.go"), "a") as f:
                f.write("\n// edit\n")
            self.assertNotEqual(bumped, self.backend_hash(tmp))

    def test_bundle_carries_the_pin_script_so_its_hash_matches(self):
        body = read(BACKEND_COMMON)
        self.assertIn('cp "${repo_root}/scripts/fetch-build-tools.sh" "${dest_dir}/scripts/fetch-build-tools.sh"', body)




class TestAwgLicenseNotices(unittest.TestCase):
    """The shipped nukero-awg links MIT/Apache/BSD code: its notices travel in the bundle."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="vg-awg-notices-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.tools = os.path.join(self.tmp, "tools")
        os.makedirs(os.path.join(self.tools, "go", "bin"))
        with open(os.path.join(self.tools, "go", "LICENSE"), "w", encoding="utf-8") as f:
            f.write("GO-RUNTIME-LICENSE\n")
        with open(os.path.join(self.tools, "go", "VERSION"), "w", encoding="utf-8") as f:
            f.write("go1.0.0-test\ntime 2026\n")
        self.mods = os.path.join(self.tmp, "mods")
        self.module_list = os.path.join(self.tmp, "modules.txt")
        # A stand-in `go` that answers `go list` from a file; anything else fails.
        fake_go = os.path.join(self.tools, "go", "bin", "go")
        with open(fake_go, "w", encoding="utf-8") as f:
            f.write('#!/bin/bash\n[ "$1" = list ] || exit 9\ncat "%s"\n' % self.module_list)
        os.chmod(fake_go, 0o755)

    def module(self, name, files):
        d = os.path.join(self.mods, name.replace("/", "_"))
        os.makedirs(d)
        for fname, text in files.items():
            with open(os.path.join(d, fname), "w", encoding="utf-8") as f:
                f.write(text)
        return f"{name}@v1.0.0 {d}"

    def write_notices(self, lines):
        with open(self.module_list, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        out = os.path.join(self.tmp, "out", "LICENSES", "nukero-awg.THIRD_PARTY.txt")
        cmd = (
            f'source "{BACKEND_COMMON}" && '
            f'nukero_write_awg_notices "{PROJECT_ROOT}" "{self.tools}" arm64 "{out}"'
        )
        res = subprocess.run(["/bin/bash", "-c", cmd], capture_output=True, text=True, timeout=60)
        return res, out

    def test_notices_list_runtime_and_every_module_in_order(self):
        lines = [
            self.module("z.example/zeta", {"LICENSE": "ZETA-MIT\n"}),
            self.module("a.example/alpha", {"LICENSE.md": "ALPHA-BSD\n", "NOTICE": "ALPHA-NOTICE\n", "README": "skip\n"}),
            self.module("m.example/mid", {"COPYING": "MID-GPL\n"}),
        ]
        res, out = self.write_notices(lines)
        self.assertEqual(res.returncode, 0, res.stderr)
        text = read(out)
        self.assertIn("go1.0.0-test", text)
        self.assertIn("GO-RUNTIME-LICENSE", text)
        for needle in ("ALPHA-BSD", "ALPHA-NOTICE", "-- NOTICE --", "MID-GPL", "ZETA-MIT"):
            self.assertIn(needle, text)
        self.assertNotIn("skip", text)
        self.assertLess(text.index("a.example/alpha@v1.0.0"), text.index("m.example/mid@v1.0.0"))
        self.assertLess(text.index("m.example/mid@v1.0.0"), text.index("z.example/zeta@v1.0.0"))
        self.assertEqual(oct(os.stat(out).st_mode & 0o777), "0o644")

    def test_module_without_license_fails_and_leaves_no_file(self):
        lines = [
            self.module("ok.example/ok", {"LICENSE": "OK\n"}),
            self.module("bad.example/nolicense", {"README.md": "no license here\n"}),
        ]
        res, out = self.write_notices(lines)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("bad.example/nolicense", res.stderr)
        self.assertFalse(os.path.exists(out))
        self.assertEqual(os.listdir(os.path.dirname(out)), [])

    def test_staging_ships_the_notices_in_third_party_licenses(self):
        body = read(BACKEND_COMMON)
        self.assertIn('"${dest_dir}/third_party/LICENSES/nukero-awg.THIRD_PARTY.txt"', body)
        release = read(os.path.join(PROJECT_ROOT, ".github", "workflows", "release.yml"))
        self.assertEqual(release.count("scripts/check-backend-payload.sh"), 2)
        validator = read(os.path.join(PROJECT_ROOT, "scripts", "check-backend-payload.sh"))
        self.assertIn("nukero-awg.THIRD_PARTY.txt", validator)


def _cached_build_tools():
    """The pinned Go toolchain if it is already on disk (CI sets NUKERO_BUILD_TOOLS_DIR); never downloads."""
    explicit = os.environ.get("NUKERO_BUILD_TOOLS_DIR")
    if explicit:
        return explicit if os.access(os.path.join(explicit, "go", "bin", "go"), os.X_OK) else None
    import hashlib
    import platform
    with open(SCRIPT, "rb") as f:
        pin = hashlib.sha256(f.read()).hexdigest()[:16]
    cache = os.path.expanduser(f"~/Library/Caches/Nukero/build-tools/{platform.machine()}-{pin}")
    return cache if os.access(os.path.join(cache, "go", "bin", "go"), os.X_OK) else None


class TestBuildAwgPaths(unittest.TestCase):
    """The release assembles the bundle with relative paths (dist/Nukero.app/...): 3.3.0's first
    build put nukero-awg under src/awg/dist instead, and the bundle check failed."""

    def test_relative_output_lands_in_the_callers_directory(self):
        tools = _cached_build_tools()
        if not tools:
            self.skipTest("pinned Go toolchain not cached (run scripts/fetch-build-tools.sh)")
        stray = os.path.join(PROJECT_ROOT, "src", "awg", "rel")
        self.assertFalse(os.path.exists(stray))
        with tempfile.TemporaryDirectory() as tmp:
            script = (
                'set -e; source "$1"; cd "$3"; '
                'nukero_build_awg "$2" rel/libexec/nukero-awg rel/LICENSES/notices.txt'
            )
            env = dict(os.environ, NUKERO_BUILD_TOOLS_DIR=tools, NUKERO_ARCH="arm64")
            result = subprocess.run(["/bin/bash", "-c", script, "build", BACKEND_COMMON, PROJECT_ROOT, tmp],
                                    capture_output=True, text=True, env=env, timeout=600)
            try:
                self.assertEqual(result.returncode, 0, result.stderr[-2000:])
                self.assertTrue(os.access(os.path.join(tmp, "rel", "libexec", "nukero-awg"), os.X_OK))
                self.assertGreater(os.path.getsize(os.path.join(tmp, "rel", "LICENSES", "notices.txt")), 0)
                self.assertFalse(os.path.exists(stray), "binary built under src/awg instead of the caller's dir")
            finally:
                shutil.rmtree(stray, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
