#!/usr/bin/env python3
"""VERSION, NukeroVersion.current, the CHANGELOG release section and the archive name must agree,
otherwise release.yml fails late or ships an inconsistent build."""
import os
import re
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
ARCHIVE = "Nukero-macos-arm64.zip"


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


class TestReleaseContract(unittest.TestCase):
    def version(self):
        v = read("VERSION").strip()
        self.assertRegex(v, r"^\d+\.\d+\.\d+$")
        return v

    def test_swift_version_matches_version_file(self):
        m = re.search(r'public static let current = "([^"]+)"', read("app", "NukeroApp", "Sources", "NukeroSchema", "NukeroPaths.swift"))
        self.assertEqual(m.group(1), self.version())

    def test_changelog_has_a_section_for_the_version_and_it_is_the_newest_release(self):
        text = read("CHANGELOG.md")
        headings = re.findall(r"(?m)^## \[([^\]]+)\]", text)
        self.assertEqual(headings[0], "Unreleased", "an [Unreleased] section leads the changelog")
        self.assertEqual(headings[1], self.version(), "the newest released section must be the VERSION being built")
        # release.yml requires this exact heading form (awk on `## [X.Y.Z]`)
        self.assertRegex(text, rf"(?m)^## \[{re.escape(self.version())}\] — \d{{4}}-\d{{2}}-\d{{2}}$")

    def test_archive_name_is_the_same_everywhere_users_and_the_updater_look(self):
        for rel in (".github/workflows/release.yml", "scripts/install-app.sh", "docs/site/index.html", "SECURITY.md", "README.md"):
            self.assertIn(ARCHIVE, read(*rel.split("/")), rel)
        for rel in (".github/workflows/release.yml", "scripts/install-app.sh", "docs/site/index.html", "README.md"):
            self.assertNotRegex(read(*rel.split("/")), r"(?i)vpnguard-macos", rel)

    def test_release_repo_slug_is_consistent(self):
        self.assertIn('NUKERO_REPO="KoraVex/nukero"', read("scripts", "install-app.sh"))
        for rel in ("README.md", "SECURITY.md", "docs/site/index.html"):
            self.assertNotRegex(read(*rel.split("/")), r"github\.com/[A-Za-z0-9_-]+/vpnguard", rel)


if __name__ == "__main__":
    unittest.main()
