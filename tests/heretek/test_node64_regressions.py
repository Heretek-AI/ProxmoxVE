#!/usr/bin/env python3
"""Regression tests for Node64 CodeRabbit findings on PR #666.

Covers:
- the JSON ``os`` value must be the editor's exact ``Debian`` name;
- the capability note must describe the default unprivileged container
  (which keeps CAP_NET_BIND_SERVICE/CAP_NET_RAW/CAP_NET_ADMIN);
- ``sha256sum`` is not an apt package (coreutils provides the binary);
- the capability bit mapping (10=NET_BIND_SERVICE, 12=NET_ADMIN,
  13=NET_RAW) exercised against the real installer lines.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "node64-install.sh"
SITE_JSON = REPO_ROOT / "frontend" / "public" / "json" / "node64.json"
SITE_CONFIG = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"


class Node64JsonTests(unittest.TestCase):
    def test_os_name_matches_editor_exactly(self):
        data = json.loads(SITE_JSON.read_text())
        os_name = data["install_methods"][0]["resources"]["os"]
        self.assertEqual(os_name, "Debian")
        if SITE_CONFIG.is_file():
            self.assertIn('"Debian"', SITE_CONFIG.read_text())

    def test_capability_note_describes_default_container(self):
        data = json.loads(SITE_JSON.read_text())
        notes = [n["text"] for n in data["notes"] if "CAP_NET_RAW" in n["text"]]
        self.assertTrue(notes, "expected a capability note")
        text = notes[0]
        self.assertNotIn("runs without CAP_NET_RAW", text)
        self.assertNotIn("are not available here", text)
        self.assertIn("bounding set allows them", text)


class Node64InstallTests(unittest.TestCase):
    def test_sha256sum_is_not_an_apt_package(self):
        text = INSTALL_SCRIPT.read_text()
        start = text.index("apt-get install -y")
        block = text[start : text.index("\n\n", start)]
        tokens = block.replace("\\", " ").split()
        self.assertNotIn("sha256sum", tokens)

    def _caps_for(self, capbnd: int) -> list[str]:
        lines = [
            line.strip()
            for line in INSTALL_SCRIPT.read_text().splitlines()
            if "APS+=" in line or line.strip() == "APS=()"
        ]
        self.assertEqual(len(lines), 4, f"expected APS init + 3 checks, got {lines}")
        script = (
            f"CAPBND={capbnd:x}\n"
            + "\n".join(lines)
            + "\nprintf '%s\\n' \"${APS[@]}\"\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=30
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return [ln for ln in proc.stdout.splitlines() if ln]

    def test_capability_bits_12_and_13(self):
        # Linux: 10=CAP_NET_BIND_SERVICE, 12=CAP_NET_ADMIN, 13=CAP_NET_RAW.
        self.assertEqual(self._caps_for(1 << 12), ["CAP_NET_ADMIN"])
        self.assertEqual(self._caps_for(1 << 13), ["CAP_NET_RAW"])
        self.assertEqual(self._caps_for(1 << 10), ["CAP_NET_BIND_SERVICE"])
        self.assertEqual(
            set(self._caps_for((1 << 10) | (1 << 12) | (1 << 13))),
            {"CAP_NET_BIND_SERVICE", "CAP_NET_ADMIN", "CAP_NET_RAW"},
        )
        self.assertEqual(self._caps_for(0), [])


if __name__ == "__main__":
    unittest.main()
