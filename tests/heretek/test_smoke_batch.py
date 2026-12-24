#!/usr/bin/env python3
"""Curated factory smoke-batch manifest contract.

heretek/tests/e2e/smoke-batch.json is the tier-1 batch run inside the
OpenHands factory's nested PVE (VM 141). This suite keeps the manifest
honest: every app's ct/install scripts exist, no app is E2E-waived,
probe ports match the catalog (except documented manual seeds), and
declared sizes stay within the harness caps. Stdlib only.
"""

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
MANIFEST = REPO_ROOT / "heretek" / "tests" / "e2e" / "smoke-batch.json"
WAIVERS = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"
JSON_DIR = REPO_ROOT / "frontend" / "public" / "json"


class TestSmokeBatch(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
        cls.apps = cls.manifest["apps"]
        cls.waived = {w["app"] for w in json.loads(WAIVERS.read_text(encoding="utf-8"))["waivers"]}

    def test_shape_and_nonempty(self):
        self.assertEqual(self.manifest["schema_version"], 1)
        self.assertGreaterEqual(len(self.apps), 1)
        names = [a["app"] for a in self.apps]
        self.assertEqual(len(names), len(set(names)), "duplicate apps in batch")

    def test_scripts_exist_and_unwaived(self):
        for a in self.apps:
            with self.subTest(app=a["app"]):
                self.assertTrue((REPO_ROOT / a["script"]).is_file(), a["script"])
                self.assertTrue((REPO_ROOT / a["install_script"]).is_file(), a["install_script"])
                self.assertNotIn(a["app"], self.waived)

    def test_probe_ports_match_catalog_or_documented_manual(self):
        for a in self.apps:
            with self.subTest(app=a["app"]):
                self.assertIsInstance(a["probe_port"], int)
                catalog = JSON_DIR / f"{a['app']}.json"
                if catalog.is_file():
                    port = json.loads(catalog.read_text(encoding="utf-8")).get("interface_port")
                    self.assertEqual(a["probe_port"], port)
                else:
                    # No catalog entry: must document the manual source.
                    self.assertIn("manual", a.get("probe_port_source", ""))

    def test_declared_sizes_within_harness_caps(self):
        for a in self.apps:
            with self.subTest(app=a["app"]):
                self.assertLessEqual(a["declared_var_ram_mb"] or 0, 8192)
                self.assertLessEqual(a["declared_var_disk_gb"] or 0, 32)


if __name__ == "__main__":
    unittest.main()
