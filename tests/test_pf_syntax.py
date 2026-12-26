#!/usr/bin/env python3
"""
Test pf configuration syntax validation with pfctl -n -v -f
"""
import subprocess
import os
import sys
import tempfile
import unittest

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))


class TestPFSyntax(unittest.TestCase):
    def test_pf_conf_syntax(self):
        pf_conf_path = os.path.join(PROJECT_ROOT, "src", "pf", "nukero.pf.conf")
        self.assertTrue(os.path.exists(pf_conf_path), f"File not found: {pf_conf_path}")

        res = subprocess.run(
            ["pfctl", "-n", "-v", "-f", pf_conf_path],
            capture_output=True,
            text=True
        )
        self.assertEqual(
            res.returncode, 0,
            f"pfctl syntax check failed:\nStdout: {res.stdout}\nStderr: {res.stderr}"
        )
        self.assertIn("group = 888", res.stdout)
        self.assertIn("group = 889", res.stdout)
        self.assertIn("group = 890", res.stdout)
        self.assertIn('anchor "egress" out all group = 889', res.stdout)
        self.assertIn("block return out quick", res.stdout)
        self.assertIn("pass quick on lo0", res.stdout)
        self.assertIn("pass quick on utun99", res.stdout)
        self.assertIn("port = 53", res.stdout)
        self.assertIn("port = 853", res.stdout)
        self.assertIn("gid888_lan_allow", res.stdout)
        self.assertIn("255.255.255.255", res.stdout)
        self.assertIn("fe80::/10", res.stdout)
        self.assertIn("ipv6-icmp", res.stdout)

    def test_lan_dns_and_dot_are_blocked_before_the_lan_pass(self):
        """Plain DNS (53) and DNS-over-TLS/QUIC (853) to RFC1918 networks are rejected for everyone
        before the LAN<->LAN pass; otherwise `from <lan_networks> to <lan_networks>` would let :853 through."""
        pf_conf_path = os.path.join(PROJECT_ROOT, "src", "pf", "nukero.pf.conf")
        res = subprocess.run(["pfctl", "-n", "-v", "-f", pf_conf_path], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = [l.strip() for l in res.stdout.splitlines() if l.strip().startswith(("pass", "block"))]
        lan_pass = next(i for i, l in enumerate(lines)
                        if l.startswith("pass") and "from <lan_networks> to <lan_networks>" in l)
        for port in ("53", "853"):
            blocks = [i for i, l in enumerate(lines)
                      if l.startswith("block return out quick") and f"port = {port}" in l
                      and "to <lan_networks>" in l and "inet6" not in l and "group" not in l]
            self.assertTrue(blocks, f"no LAN block for port {port}: {lines}")
            self.assertLess(min(blocks), lan_pass, f"port {port} block must precede the LAN pass")
        with open(pf_conf_path, encoding="utf-8") as f:
            source = f.read()
        self.assertIn("to <lan_networks> port { 53, 853 }", source)

    def test_packets_of_unknown_group_cannot_leave_the_sandbox(self):
        """The kernel sometimes cannot attribute a packet to a socket; its group is then "unknown" and the
        `group 888` rejects do not match. Such packets must be dropped before the group-less lo0/utun99
        passes. Compared after pfctl's optimizer, which silently removes rules it finds redundant."""
        pf_conf_path = os.path.join(PROJECT_ROOT, "src", "pf", "nukero.pf.conf")
        res = subprocess.run(["pfctl", "-n", "-v", "-f", pf_conf_path], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = [l.strip() for l in res.stdout.splitlines() if l.strip().startswith(("pass", "block", "anchor"))]

        def idx(text):
            self.assertIn(text, lines)
            return lines.index(text)

        # "drop" (an app hit by the miss retransmits) and SYN only (picked-up connections survive).
        tunnel = [idx("block drop out quick on utun99 proto tcp all group = unknown flags S/SA"),
                  idx("block drop out quick on utun99 proto udp all group = unknown")]
        happ = [idx(f"block drop out quick on lo0 {af} proto tcp from any to {ip} port = {port} "
                    "group = unknown flags S/SA")
                for af, ip in (("inet", "127.0.0.1"), ("inet6", "::1")) for port in (10808, 10809)]
        self.assertLess(max(tunnel), idx("pass quick on utun99 all flags any keep state"))
        self.assertLess(max(happ), idx("pass quick on lo0 all flags any keep state"))
        # No group-less pass may let the tunnel or a Happ port be reached before the guards.
        for line in lines[:max(tunnel + happ)]:
            if line.startswith("pass"):
                self.assertIn("group = ", line)

    @staticmethod
    def expanded(name):
        """Rules after pfctl's optimizer, which silently removes rules it finds redundant."""
        path = os.path.join(PROJECT_ROOT, "src", "pf", name)
        res = subprocess.run(["pfctl", "-n", "-v", "-f", path], capture_output=True, text=True)
        assert res.returncode == 0, res.stderr
        return [l.strip() for l in res.stdout.splitlines() if l.strip().startswith(("pass", "block", "anchor"))]

    def test_lan_pass_drops_unknown_group_first(self):
        """Measured on macOS 27.0.1: under connection load a GID 888 SYN reaches the LAN pass with group "unknown"."""
        lines = self.expanded("nukero.pf.conf")
        lan = "on ! utun99 inet proto {} from <lan_networks> to <lan_networks>"
        for proto, flags in (("tcp", " flags S/SA"), ("udp", "")):
            guard = f"block drop out quick {lan.format(proto)} group = unknown{flags}"
            self.assertIn(guard, lines)
            passes = [i for i, l in enumerate(lines) if l.startswith("pass out quick " + lan.format(proto))]
            self.assertTrue(passes)
            self.assertLess(lines.index(guard), min(passes))

    def test_sandbox_cannot_inherit_the_state_of_another_app(self):
        """A packet that matches a state skips the rules: with `keep state` a GID 888 socket on another app's
        source port passed 15 of 15 times, on utun99 (UDP) and to LAN hosts (UDP and TCP)."""
        lines = self.expanded("nukero.pf.conf")
        udp = lines.index("pass quick on utun99 proto udp all no state")
        self.assertLess(udp, lines.index("pass quick on utun99 all flags any keep state"))
        lan = "on ! utun99 inet proto {} from <lan_networks> to <lan_networks>"
        for rule in (f"pass out quick {lan.format('tcp')}", f"pass out quick {lan.format('udp')}",
                     f"pass in quick {lan.format('udp')}"):
            found = [l for l in lines if l.startswith(rule)]
            self.assertEqual(found, [rule + " no state"])

    def test_captive_profile_closes_unknown_group_icmp_and_states(self):
        lines = self.expanded("nukero-captive.pf.conf")
        general = lines.index("pass out quick all no state")
        self.assertEqual(general, len(lines) - 1)
        for guard in ("block drop out quick proto tcp all group = unknown flags S/SA",
                      "block drop out quick proto udp all group = unknown",
                      "block return out quick inet proto icmp all",
                      "block return out quick inet6 proto ipv6-icmp all icmp6-type echoreq"):
            self.assertIn(guard, lines)
        # Only link-local IPv6 may pass before the guards: PF cannot attribute fe80:: sockets of any app.
        for line in lines[lines.index("block drop out quick all group = 890") + 1:general]:
            if line.startswith("pass") and "on lo0" not in line:
                self.assertRegex(line, r"^pass out quick inet6 from fe80::/10 to (fe80::/10|ff02::/16) no state$")

    def test_coredevice_ula_tunnel_is_private_scoped(self):
        """Xcode <-> iPhone (CoreDevice/remotepairingd) talks over utunN tunnels addressed from
        fd00::/8 (ULA). The pass must stay ULA-to-ULA, off utun99, after sandbox rejects and
        ULA DNS rejects, before the kill-switch; public IPv6 stays blocked."""
        pf_conf_path = os.path.join(PROJECT_ROOT, "src", "pf", "nukero.pf.conf")
        res = subprocess.run(["pfctl", "-n", "-v", "-f", pf_conf_path], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = [l.strip() for l in res.stdout.splitlines() if l.strip().startswith(("pass", "block", "anchor"))]

        ula_pass = [i for i, l in enumerate(lines) if l.startswith("pass") and "fd00::/8" in l]
        # tcp + udp, out + in, plus ICMPv6 (no state).
        self.assertEqual(len(ula_pass), 5, lines)
        for i in ula_pass:
            line = lines[i]
            self.assertIn("on ! utun99", line)
            self.assertIn("from fd00::/8 to fd00::/8", line)
            self.assertNotIn("group", line)
        for line in lines:
            if line.startswith("pass") and "inet6" in line:
                self.assertNotIn("to any", line, line)

        def idx(text):
            self.assertIn(text, lines)
            return lines.index(text)

        g888 = idx("block return out quick all group = 888")
        g889 = idx("block drop out quick all group = 889")
        dns_block = [idx(f"block return out quick inet6 proto {p} from any to fd00::/8 port = {port}")
                     for p in ("tcp", "udp") for port in (53, 853)]
        kill_all = idx("block return out quick all")
        self.assertLess(max(g888, g889, *dns_block), min(ula_pass))
        self.assertLess(max(ula_pass), kill_all)

    def test_apple_continuity_link_local_ipv6_is_scoped(self):
        """AirDrop/Continuity link-local IPv6 pass must stay link-scoped, after sandbox
        rejects, after link-local DNS rejects, and before the global IPv6 kill-switch."""
        pf_conf_path = os.path.join(PROJECT_ROOT, "src", "pf", "nukero.pf.conf")
        res = subprocess.run(["pfctl", "-n", "-v", "-f", pf_conf_path], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = [l.strip() for l in res.stdout.splitlines() if l.strip().startswith(("pass", "block", "anchor"))]

        def first_index(pred):
            for i, line in enumerate(lines):
                if pred(line):
                    return i
            self.fail("expected rule not found")

        ll_pass = [
            i for i, l in enumerate(lines)
            if l.startswith("pass") and any(
                f"inet6 proto {p} from fe80::/10 to fe80::/10" in l for p in ("tcp", "udp")
            )
        ]
        self.assertEqual(len(ll_pass), 4, lines)
        for i in ll_pass:
            line = lines[i]
            self.assertIn("on ! utun99", line)
            self.assertIn("from fe80::/10 to fe80::/10", line)
            self.assertIn("keep state", line)
            self.assertNotIn("group", line)

        g888 = first_index(lambda l: l == "block return out quick all group = 888")
        g889 = first_index(lambda l: l == "block drop out quick all group = 889")
        dns_block = [
            first_index(lambda l, p=p, port=port: l == f"block return out quick inet6 proto {p} from any to fe80::/10 port = {port}")
            for p in ("tcp", "udp") for port in (53, 853)
        ]
        # pfctl folds the redundant "inet6 all" kill-switch into the final catch-all block.
        kill_all = first_index(lambda l: l == "block return out quick all")

        self.assertLess(g888, min(ll_pass))
        self.assertLess(g889, min(ll_pass))
        self.assertLess(max(dns_block), min(ll_pass))
        self.assertLess(max(ll_pass), kill_all)
        self.assertEqual(kill_all, len(lines) - 1)
        # No IPv6 rule may open traffic to public destinations: only link-local, link multicast,
        # or ULA-to-ULA (CoreDevice tunnels) — none of them is reachable from the Internet.
        for line in lines:
            if line.startswith("pass") and "inet6" in line and "on lo0" not in line:
                self.assertTrue(
                    "to fe80::/10" in line or "to ff02::" in line or "from fd00::/8 to fd00::/8" in line,
                    f"IPv6 pass rule escapes private scope: {line}",
                )

    def test_captive_pf_conf_syntax(self):
        captive_path = os.path.join(PROJECT_ROOT, "src", "pf", "nukero-captive.pf.conf")
        self.assertTrue(os.path.exists(captive_path), f"File not found: {captive_path}")

        res = subprocess.run(
            ["pfctl", "-n", "-v", "-f", captive_path],
            capture_output=True,
            text=True
        )
        self.assertEqual(
            res.returncode, 0,
            f"pfctl syntax check failed:\nStdout: {res.stdout}\nStderr: {res.stderr}"
        )
        self.assertIn("group = 888", res.stdout)
        self.assertIn("group = 889", res.stdout)
        self.assertIn("group = 890", res.stdout)
        self.assertIn("pass quick on lo0", res.stdout)
        self.assertIn("pass out quick all", res.stdout)

    def test_hysteria2_port_range_egress_rule_parses(self):
        """ADR 0008: the `nukero/egress` rule for Hysteria 2 port hopping (UDP range + dial port
        outside it) must be valid PF syntax, exactly as `PFEgress.rule` emits it."""
        rule = (
            "pass out quick proto udp from any to { 203.0.113.77 } port 20000:20500 group 889 keep state (if-bound)\n"
            "pass out quick proto udp from any to { 203.0.113.77 } port 443 group 889 keep state (if-bound)\n"
        )
        swift_src = os.path.join(PROJECT_ROOT, "app", "NukeroApp", "Sources", "SysNetCore", "PFEgress.swift")
        with open(swift_src, encoding="utf-8") as f:
            text = f.read()
        self.assertIn("port \\(validated.start):\\(validated.end) group 889 keep state (if-bound)", text,
                      "PFEgress.rule template changed: update this syntax test with it")
        with tempfile.NamedTemporaryFile("w", suffix=".pf", delete=False) as tmp:
            tmp.write(rule)
            path = tmp.name
        try:
            res = subprocess.run(["pfctl", "-n", "-v", "-f", path], capture_output=True, text=True)
        finally:
            os.unlink(path)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("port 20000:20500", res.stdout)
        self.assertIn("group = 889", res.stdout)

if __name__ == "__main__":
    unittest.main()
