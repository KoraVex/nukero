#!/usr/bin/env python3
"""
Test local Xray proxy reachability and SOCKS5 remote resolution
"""
import unittest
import socket
import os
import sys

def _check_port_listening(host: str, port: int, timeout: float = 0.5) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


class TestProxy(unittest.TestCase):
    def setUp(self):
        if not os.path.exists("/usr/local/etc/vpnguard/xray.json") and os.environ.get("VPNGUARD_REQUIRE_LIVE") != "1":
            self.skipTest("Live Xray daemon not installed (/usr/local/etc/vpnguard/xray.json)")
        if not _check_port_listening("127.0.0.1", 18088) and os.environ.get("VPNGUARD_REQUIRE_LIVE") != "1":
            self.skipTest("VPNGuard protection is off (127.0.0.1:18088 not listening); set VPNGUARD_REQUIRE_LIVE=1 to fail instead")

    def test_local_ports_listening(self):
        """Verify that at least dedicated SOCKS port 18088 is active."""
        socks_up = _check_port_listening("127.0.0.1", 18088)
        self.assertTrue(socks_up, "SOCKS port 18088 is not listening on 127.0.0.1")

    def test_socks5_handshake(self):
        """Verify SOCKS5 handshake on port 18088.

        The live daemon can stall for a moment (restart, failover, sleep/wake), so a timeout
        gets one retry on a fresh connection; a wrong reply fails at once.
        """
        attempts = 2
        for attempt in range(1, attempts + 1):
            try:
                with socket.create_connection(("127.0.0.1", 18088), timeout=5.0) as s:
                    s.sendall(b"\x05\x01\x00")
                    resp = s.recv(2)
                break
            except socket.timeout:
                if attempt == attempts:
                    self.fail(f"SOCKS5 handshake timed out {attempts} times on 127.0.0.1:18088")
        self.assertEqual(resp, b"\x05\x00", f"SOCKS5 handshake failed: {resp}")

if __name__ == "__main__":
    unittest.main()
