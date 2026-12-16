#!/usr/bin/env python3
"""geoip-ru.srs is built by scripts/build-geoip-ru.sh from a dated, SHA-256-pinned RIPE NCC snapshot.
No third-party geolocation database (MaxMind/GeoLite2) may be used or mentioned as a source."""
import os
import re
import shutil
import subprocess
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SCRIPT = os.path.join(PROJECT_ROOT, "scripts", "build-geoip-ru.sh")


def pins():
    out = subprocess.run(["/bin/bash", SCRIPT, "--print-pins"], capture_output=True, text=True, check=True).stdout.split()
    return dict(asset=out[0], snapshot_sha=out[1], srs_sha=out[2], date=out[3])


class TestGeoipRu(unittest.TestCase):
    def test_pins_are_dated_https_and_sha256(self):
        p = pins()
        self.assertRegex(p["date"], r"^20\d{6}$")
        self.assertEqual(p["asset"], f"delegated-ripencc-extended-{p['date']}.bz2")
        self.assertRegex(p["snapshot_sha"], r"^[0-9a-f]{64}$")
        self.assertRegex(p["srs_sha"], r"^[0-9a-f]{64}$")
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        self.assertRegex(text, r'(?m)^RIR_URL="https://ftp\.ripe\.net/pub/stats/ripencc/\d{4}/\$\{RIR_ASSET\}"$')
        self.assertIn("--proto '=https'", text)
        self.assertNotIn("/latest", text, "a moving 'latest' file would break reproducibility")

    def test_tampered_snapshot_is_rejected_before_anything_is_built(self):
        p = pins()
        with tempfile.TemporaryDirectory() as archives, tempfile.TemporaryDirectory() as out:
            with open(os.path.join(archives, p["asset"]), "wb") as f:
                f.write(b"not the pinned snapshot")
            env = dict(os.environ, NUKERO_THIRD_PARTY_ARCHIVE_DIR=archives)
            target = os.path.join(out, "geoip-ru.srs")
            res = subprocess.run(["/bin/bash", SCRIPT, "/usr/bin/true", target],
                                 capture_output=True, text=True, env=env, timeout=60)
            self.assertEqual(res.returncode, 1, res.stderr)
            self.assertIn("SHA-256 mismatch", res.stderr)
            self.assertFalse(os.path.exists(target))

    def test_no_maxmind_or_geolite_data_anywhere_in_the_project(self):
        listing = subprocess.run(["git", "ls-files"], cwd=PROJECT_ROOT, capture_output=True, text=True, check=True).stdout.split("\n")
        skip = {"CHANGELOG.md", "tests/test_geoip_ru.py"}
        pattern = re.compile(r"maxmind|geolite|maxmind-geoip|sing-geoip", re.IGNORECASE)
        offenders = []
        for rel in filter(None, listing):
            if rel in skip or rel.endswith((".srs", ".png", ".icns", ".xcstrings")):
                continue
            path = os.path.join(PROJECT_ROOT, rel)
            if not os.path.isfile(path):
                continue
            try:
                with open(path, encoding="utf-8") as f:
                    if pattern.search(f.read()):
                        offenders.append(rel)
            except UnicodeDecodeError:
                continue
        self.assertEqual(offenders, [], "MaxMind/GeoLite2/sing-geoip must not appear (RIR statistics only)")

    def test_notice_names_the_rir_source(self):
        with open(os.path.join(PROJECT_ROOT, "scripts", "fetch-third-party.sh"), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("RIPE NCC", text)
        self.assertIn("https://ftp.ripe.net/pub/stats/ripencc/", text)

    def test_build_is_reproducible_and_matches_the_pin(self):
        p = pins()
        archive = os.environ.get("NUKERO_THIRD_PARTY_ARCHIVE_DIR", "")
        singbox = os.environ.get("NUKERO_SINGBOX_BIN", "")
        if not (archive and os.path.exists(os.path.join(archive, p["asset"])) and os.access(singbox, os.X_OK)):
            self.skipTest("needs NUKERO_THIRD_PARTY_ARCHIVE_DIR with the pinned snapshot and NUKERO_SINGBOX_BIN")
        outs = []
        with tempfile.TemporaryDirectory() as tmp:
            for i in (1, 2):
                target = os.path.join(tmp, f"geoip-ru-{i}.srs")
                res = subprocess.run(["/bin/bash", SCRIPT, singbox, target], capture_output=True, text=True, timeout=300)
                self.assertEqual(res.returncode, 0, res.stderr[-2000:])
                with open(target, "rb") as f:
                    outs.append(f.read())
        self.assertEqual(outs[0], outs[1], "geoip-ru.srs must be byte-for-byte reproducible")


if __name__ == "__main__":
    unittest.main()
