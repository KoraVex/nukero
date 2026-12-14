"""Contract for the PF bootstrap lock in src/pf/vpnguard-pf-boot.sh.

launchd (RunAtLoad), install.sh, `vpnguard on/off` and the captive pause can start the script at the
same moment; concurrent `pfctl -a vpnguard -f` loads fail (seen as a failed install) and concurrent
`pfctl -E` leaks a PF reference token. The script re-executes itself under `lockf`; these tests pin
the parts of that design a later edit could silently undo.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "src" / "pf" / "vpnguard-pf-boot.sh"
SWIFT_CALLERS = [
    ROOT / "app" / "VPNGuardApp" / "Sources" / "LifecycleCore" / "LifecycleController.swift",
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
        # `vpnguard on` holds the CLI state lock while it runs this script; the script must not take the
        # state lock (any `vpnguard` subcommand) while holding the PF lock, or the lock order inverts.
        _, end = self._dispatch_block()
        for no, line in self.lines:
            if no > end:
                self.assertNotIn("/usr/local/bin/vpnguard", line, f"line {no} calls the CLI under the PF lock")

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
            self.assertLess(wait, timeout, "a Swift caller would time out while vpnguard-pf-boot.sh waits for the lock")


if __name__ == "__main__":
    unittest.main()
