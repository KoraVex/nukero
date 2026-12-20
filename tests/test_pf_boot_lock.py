"""Contract for the PF bootstrap lock in src/pf/nukero-pf-boot.sh.

launchd (RunAtLoad), install.sh, `nukero on/off` and the captive pause can start the script at the
same moment; concurrent `pfctl -a nukero -f` loads fail (seen as a failed install) and concurrent
`pfctl -E` leaks a PF reference token. The script re-executes itself under `lockf`; these tests pin
the parts of that design a later edit could silently undo.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "src" / "pf" / "nukero-pf-boot.sh"
SWIFT_CALLERS = [
    ROOT / "app" / "NukeroApp" / "Sources" / "LifecycleCore" / "LifecycleController.swift",
]


def _code_lines(text):
    """Script lines without comments, with their 1-based numbers."""
    out = []
    for no, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            out.append((no, stripped))
    return out


class TestPfBootLock(unittest.TestCase):
    def setUp(self):
        self.text = SCRIPT.read_text(encoding="utf-8")
        self.lines = _code_lines(self.text)

    def _line_of(self, predicate, what):
        for no, line in self.lines:
            if predicate(line):
                return no
        self.fail(f"{what} not found in {SCRIPT.name}")

    def _dispatch_block(self):
        start = self._line_of(lambda l: l == 'if [[ "${PF_LOCKED}" -eq 0 ]]; then', "lock dispatch")
        all_lines = self.text.splitlines()
        for no in range(start, len(all_lines)):
            if all_lines[no] == "fi":  # the dispatch block's own closing `fi` is the first one at column 0
                return start, no + 1
        self.fail("lock dispatch block is not closed")

    def test_reexec_under_lockf_keeps_the_lock_file_and_bounds_the_wait(self):
        call = self._line_of(lambda l: l.startswith("/usr/bin/lockf "), "lockf re-exec")
        line = dict(self.lines)[call]
        self.assertIn(" -k", line, "without -k lockf unlinks the file and a waiter can lock a stale inode")
        self.assertIn('-t "${PF_LOCK_WAIT_SEC}"', line)
        self.assertIn('"$0" "$@" --pf-locked', line)

    def test_every_pfctl_call_runs_under_the_lock(self):
        _, end = self._dispatch_block()
        for no, line in self.lines:
            if re.search(r"\bpfctl\b", line):
                self.assertGreater(no, end, f"pfctl at line {no} runs before the lock: {line}")

    def test_no_state_locked_cli_call_while_holding_the_pf_lock(self):
        # `nukero on` holds the CLI state lock while it runs this script; the script must not take the
        # state lock (any `nukero` subcommand) while holding the PF lock, or the lock order inverts.
        _, end = self._dispatch_block()
        for no, line in self.lines:
            if no > end:
                self.assertNotIn("/usr/local/bin/nukero", line, f"line {no} calls the CLI under the PF lock")

    def test_swift_lifecycle_pf_boot_calls_bound_timeout_and_avoid_reentrant_dns_sync(self):
        match = re.search(r"^PF_LOCK_WAIT_SEC=(\d+)$", self.text, re.M)
        self.assertIsNotNone(match)
        wait = int(match.group(1))
        swift_timeouts = []
        saw_on_no_dns_sync = False
        for path in SWIFT_CALLERS:
            src = path.read_text(encoding="utf-8")
            for m in re.finditer(r"runner\.run\(\s*paths\.pfBootScriptPath\s*,\s*\[([^\]]+)\]\s*,\s*timeout:\s*([0-9.]+)\s*\)", src):
                args_str = m.group(1)
                timeout_val = float(m.group(2))
                swift_timeouts.append(timeout_val)
                if '"on"' in args_str:
                    self.assertIn('"--no-dns-sync"', args_str, f"{path.name}: `on` must pass --no-dns-sync to avoid lock inversion")
                    saw_on_no_dns_sync = True
        self.assertGreaterEqual(len(swift_timeouts), 3, "expected Swift LifecycleCore on, off, and captive callers")
        self.assertTrue(saw_on_no_dns_sync, "expected Swift LifecycleCore on caller with --no-dns-sync")
        for timeout in swift_timeouts:
            self.assertLess(wait, timeout, "a Swift caller would time out while nukero-pf-boot.sh waits for the lock")


if __name__ == "__main__":
    unittest.main()

class TestOwnedPFBlock(unittest.TestCase):
    def test_exact_legacy_block_roundtrip_and_rollback(self):
        import subprocess
        import tempfile
        text = SCRIPT.read_text()
        self.assertIn("nukero_edit_pf()", text)
        body = text.split("nukero_edit_pf()", 1)[1].split("# End PF editor", 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp, "pf.conf")
            foreign = '# keep Nukero comment\nanchor "nukero-other"\nanchor "com.apple/*"\n'
            legacy = '# Nukero anti-leak anchor\nanchor "nukero"\nload anchor "nukero" from "/etc/pf.anchors/nukero"\n'
            conf.write_text(legacy + foreign)
            conf.chmod(0o640)
            def edit(action, failure=""):
                return subprocess.run(["/bin/bash", "-c", """set -euo pipefail
pfctl() {
    [[ "$1" != "$failure" ]] || return 1
    if [[ "$1" == -sr ]]; then grep '^anchor ' "$conf" || true; fi
}
conf=$1
failure=$3
nukero_edit_pf()""" + body +
                    'nukero_edit_pf "$conf" "$2"', "fixture", str(conf), action, failure],
                    capture_output=True, text=True, timeout=5)
            for failure in ("-n", "-f", "-sr"):
                self.assertNotEqual(edit("unlink", failure).returncode, 0)
                self.assertEqual(conf.read_text(), legacy + foreign)
            for action in ("unlink", "link", "link", "unlink", "unlink"):
                result = edit(action)
                self.assertEqual(result.returncode, 0, result.stderr)
                if action == "link":
                    self.assertEqual(conf.read_text().count('anchor "nukero"\n'), 1)
                else:
                    self.assertEqual(conf.read_text(), foreign)
                self.assertEqual(conf.stat().st_mode & 0o777, 0o640)
