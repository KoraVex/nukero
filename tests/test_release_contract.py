#!/usr/bin/env python3
"""VERSION, NukeroVersion.current, the CHANGELOG release section and the archive name must agree,
otherwise release.yml fails late or ships an inconsistent build."""
import os
import re
import unittest
import subprocess
import tempfile
from pathlib import Path

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
ARCHIVE = "Nukero-macos-arm64.zip"


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


class TestReleaseContract(unittest.TestCase):
    def test_issue_does_not_request_raw_status(self):
        template = read(".github", "ISSUE_TEMPLATE", "bug_report.yml")
        self.assertNotRegex(template, r"status\s+--json")
        self.assertIn("preview", template.lower())

    def test_shell_syntax_checks_second_file(self):
        script = os.path.join(ROOT, "scripts/check-shell-syntax.sh")
        with tempfile.TemporaryDirectory() as tmp:
            first, second = Path(tmp, "first.sh"), Path(tmp, "second file.sh")
            first.write_text("true\n")
            second.write_text("if true; then\n")
            result = subprocess.run(["/bin/bash", script, first, second], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(second.name, result.stderr)
            second.write_text("true\n")
            subprocess.check_call(["/bin/bash", script, first, second])
        for workflow in ("ci.yml", "release.yml"):
            self.assertIn("scripts/check-shell-syntax.sh", read(".github", "workflows", workflow))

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

    def test_publication_requires_accepted_draft(self):
        workflow = read(".github", "workflows", "release.yml")
        build, publish = workflow.split("  publish-accepted:")
        self.assertIn('--draft', build)
        self.assertNotIn("draft=false", build)
        self.assertNotIn("RELEASE_SIGNING_PRIVATE_KEY", publish)
        self.assertNotIn("swift build", publish)
        self.assertIn("github.event_name == 'workflow_dispatch'", publish)
        for line in publish.splitlines():
            if line.strip().startswith("[["):
                self.assertIn("|| exit 1", line, "Bash 3.2 ignores errexit on a failed [[ ]]")

        for check in ('"$actual" == "$ACCEPTED"', '--verify-only', 'cmp draft.check current.check'):
            self.assertLess(publish.index(check), publish.index("draft=false"))

    def test_release_repo_slug_is_consistent(self):
        self.assertIn('NUKERO_REPO="KoraVex/nukero"', read("scripts", "install-app.sh"))
        for rel in ("README.md", "SECURITY.md", "docs/site/index.html"):
            self.assertNotRegex(read(*rel.split("/")), r"github\.com/[A-Za-z0-9_-]+/vpnguard", rel)


if __name__ == "__main__":
    unittest.main()
