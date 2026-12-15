#!/usr/bin/env python3
"""Contract: every sudo'd vpnguard command issued by VPNGuardService.swift has an exact sudoers rule."""
import os
import re
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SERVICE = os.path.join(PROJECT_ROOT, "app", "VPNGuardApp", "Sources", "VPNGuardApp", "Services", "VPNGuardService.swift")
INSTALL = os.path.join(PROJECT_ROOT, "install.sh")
CLI = "/usr/local/bin/vpnguard"


def _sudoers_commands():
    with open(INSTALL, encoding="utf-8") as f:
        text = f.read()
    m = re.search(r"cat << 'EOF' > \"\$\{SUDOERS_(?:TMP|FILE)\}\"\n(.*?)\nEOF\n", text, re.DOTALL)
    assert m, "sudoers heredoc not found in install.sh"
    block = m.group(1).replace("\\\n", " ")
    cmds = set()
    for line in block.splitlines():
        if CLI not in line or "NOPASSWD:" not in line:
            continue
        for part in line.split("NOPASSWD:", 1)[1].split(","):
            part = part.strip()
            if part.startswith(CLI):
                cmds.add(part)
    return cmds, block


def _swift_commands():
    with open(SERVICE, encoding="utf-8") as f:
        src = f.read()
    lit = re.compile(r'\[((?:"[^"\]]*")(?:\s*,\s*"[^"\]]*")*)\]')
    cmds = set()
    for line in src.splitlines():
        if "execute(arguments:" not in line and not re.search(r"let args\s*=", line):
            continue
        for m in lit.finditer(line):
            args = re.findall(r'"([^"]*)"', m.group(1))
            cmds.add(" ".join([CLI] + args))
    if '["pause", allowed]' in src:
        m = re.search(r'"(\d+)"\s*:\s*"(\d+)"', src)
        assert m, "pause allowed values not found"
        for v in m.groups():
            cmds.add(f"{CLI} pause {v}")
    return cmds


class TestSudoersContract(unittest.TestCase):
    def test_all_swift_sudo_commands_have_exact_sudoers_rule(self):
        sudoers, _ = _sudoers_commands()
        swift = _swift_commands()
        self.assertGreater(len(swift), 15, "failed to extract Swift commands")
        missing = sorted(swift - sudoers)
        self.assertEqual(missing, [], f"Swift commands missing from sudoers: {missing}")

    def test_on_force_rule_present(self):
        sudoers, _ = _sudoers_commands()
        self.assertIn(f"{CLI} on --force", sudoers)

    def test_server_import_rule_present_with_legacy_alias(self):
        # `server import --stdin` takes every format (vless://, vpn://, AmneziaWG .conf, Xray JSON);
        # `import-vless --stdin` stays for apps built before AmneziaWG support.
        sudoers, _ = _sudoers_commands()
        self.assertIn(f"{CLI} server import --stdin", sudoers)
        self.assertIn(f"{CLI} server import-vless --stdin", sudoers)
        # Only the bounded --stdin form: a path argument would let sudo read arbitrary files.
        self.assertNotIn(f"{CLI} server import", sudoers)

    def test_secret_exporting_commands_never_in_sudoers(self):
        """`server export` and `backup export|restore` hand out (or overwrite) every secret: they must
        always require the administrator password prompt, never a passwordless sudoers rule."""
        cmds, block = _sudoers_commands()
        for forbidden in ("server export", "backup export", "backup restore", "backup"):
            self.assertFalse(
                any(c.startswith(f"{CLI} {forbidden}") for c in cmds),
                f"'{forbidden}' must not be in sudoers: {sorted(cmds)}",
            )
            self.assertNotIn(f"{CLI} {forbidden}", block)
        with open(SERVICE, encoding="utf-8") as f:
            src = f.read()
        # The app reaches these only through the admin-prompt path, never the sudo executor.
        for args in ('["server", "export", "--stdin"]', '["backup", "export", "--stdin"]', '["backup", "restore", "--stdin"]'):
            for line in src.splitlines():
                if args in line:
                    self.assertNotIn("executor.execute(", line, f"{args} must not go through sudo")

    def test_sudoers_has_zero_wildcards(self):
        _, block = _sudoers_commands()
        self.assertNotIn("*", block.replace("# VPNGuard administrative maintenance rules (strict exact-match, zero wildcards)", ""))

    def test_internal_commands_never_in_sudoers(self):
        sudoers, _ = _sudoers_commands()
        for cmd in sudoers:
            self.assertNotIn(" internal", cmd, f"Internal command must never be in sudoers: {cmd}")

    def test_install_singbox_min_version_gate(self):
        import subprocess
        with open(INSTALL, encoding="utf-8") as f:
            text = f.read()
        m = re.search(r'(SB_VER="\$\(printf.*?\n)', text)
        self.assertIsNotNone(m, "SB_VER extraction not found in install.sh")
        gate = (
            'SB_MAJOR="${SB_VER%%.*}"; SB_REST="${SB_VER#*.}"; SB_MINOR="${SB_REST%%.*}"\n'
            'if (( 10#${SB_MAJOR} < 1 || (10#${SB_MAJOR} == 1 && 10#${SB_MINOR} < 12) )); then echo old; else echo ok; fi'
        )
        cases = {"sing-box version 1.14.4": "ok", "sing-box version 1.12.0": "ok",
                 "sing-box version 1.11.9": "old", "sing-box version 1.10.7": "old",
                 "sing-box version 2.0.1": "ok"}
        for raw, expected in cases.items():
            script = f'SB_VER_RAW={raw!r}\n{m.group(1)}{gate}\n'
            res = subprocess.run(["/bin/bash", "-c", script], capture_output=True, text=True, timeout=5)
            self.assertEqual(res.stdout.strip(), expected, f"{raw}: {res.stdout} {res.stderr}")

    def test_sudoers_written_atomically_via_mktemp_and_visudo(self):
        with open(INSTALL, encoding="utf-8") as f:
            text = f.read()
        self.assertIn('SUDOERS_TMP="$(mktemp "/etc/sudoers.d/.vpnguard.tmp.XXXXXX")"', text)
        self.assertIn('chmod 440 "${SUDOERS_TMP}"', text)
        self.assertIn('if visudo -cf "${SUDOERS_TMP}"', text)
        self.assertIn('mv -f "${SUDOERS_TMP}" "${SUDOERS_FILE}"', text)


if __name__ == "__main__":
    unittest.main()
