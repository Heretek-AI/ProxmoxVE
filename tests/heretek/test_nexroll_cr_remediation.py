#!/usr/bin/env python3
"""Regression tests for CodeRabbit thread on PR #806 (NeXroll).

frontend/public/json/nexroll.json used os "debian" (lowercase).
The JSON editor looks the value up exactly in OperatingSystems
(frontend/src/config/site-config.tsx), whose canonical name is
"Debian"; "debian" matched no option and produced no version
options. Fix: use the canonical "Debian" value.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "nexroll.json"
SITE_CONFIG = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"


class NexrollOsValueTests(unittest.TestCase):
    def test_os_is_canonical_debian_matching_site_config(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        # The canonical spelling must exist in the editor's OS list.
        config = SITE_CONFIG.read_text(encoding="utf-8")
        self.assertIn('name: "Debian"', config)

    def test_install_method_unchanged(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        method = data["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/nexroll.sh")


if __name__ == "__main__":
    unittest.main()
