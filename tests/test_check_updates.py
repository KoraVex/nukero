#!/usr/bin/env python3
"""scripts/check-updates.sh (weekly maintenance check, docs/development/maintenance.md) must read the real pins.
If a pin is renamed or moved, the check would silently compare nothing: this fails instead."""
import os
import re
import subprocess
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "check-updates.sh")


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


def var(text, name):
    m = re.search(r'(?m)^%s="([^"]+)"' % re.escape(name), text)
    return m.group(1) if m else None


class TestCheckUpdates(unittest.TestCase):
    def pins(self):
        out = subprocess.run(["bash", SCRIPT, "--print-pins"], check=True, capture_output=True, text=True, timeout=30).stdout
        return dict(line.split("=", 1) for line in out.splitlines())

    def test_reads_every_pin_from_its_owner(self):
        third = read("scripts", "fetch-third-party.sh")
        tools = read("scripts", "fetch-build-tools.sh")
        geoip = read("scripts", "build-geoip-ru.sh")
        gomod = read("src", "awg", "go.mod")
        expected = {
            "sing-box": var(third, "SINGBOX_VERSION"),
            "xray": var(third, "XRAY_VERSION"),
            "amneziawg-go": re.search(r"github\.com/amnezia-vpn/amneziawg-go/v3 (v\S+)", gomod).group(1),
            "go": var(tools, "GO_VERSION"),
            "geosite": var(third, "GEOSITE_COMMIT"),
            "rir": var(geoip, "RIR_SNAPSHOT_DATE"),
        }
        for key, value in expected.items():
            self.assertTrue(value, f"pin {key} not found in its owner file")
        self.assertEqual(self.pins(), expected)

    def test_is_read_only(self):
        text = read("scripts", "check-updates.sh")
        for forbidden in ("sudo", "git commit", "git push", "rm -", "> \"${ROOT}", "sed -i"):
            self.assertNotIn(forbidden, text, f"check-updates.sh must not change anything ({forbidden})")


if __name__ == "__main__":
    unittest.main()
