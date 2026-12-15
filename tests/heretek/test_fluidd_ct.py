"""Regression tests for the Fluidd ct/install scripts (CodeRabbit #710).

Covers: the catalog OS identifier must match the JSON editor's
OperatingSystems names, and the installer must restart (not merely
enable --now) nginx after writing the site config.
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "fluidd-install.sh"
CT_SCRIPT = REPO_ROOT / "ct" / "fluidd.sh"
CATALOG_JSON = REPO_ROOT / "frontend" / "public" / "json" / "fluidd.json"
SITE_CONFIG = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"


def _editor_os_names() -> set[str]:
    text = SITE_CONFIG.read_text(encoding="utf-8")
    return set(re.findall(r'\{\s*\n\s*name:\s*"([^"]+)"', text))


class FluiddContractTests(unittest.TestCase):
    def test_catalog_os_matches_json_editor_names(self):
        # install-method.tsx looks versions up by exact OperatingSystems
        # name ("Debian"); a lowercase "debian" yields no version options.
        data = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
        os_value = data["install_methods"][0]["resources"]["os"]
        self.assertEqual(os_value, "Debian")
        self.assertIn(os_value, _editor_os_names())

    def test_installer_restarts_nginx_after_config(self):
        # The nginx package may already have started nginx; enable --now
        # does not reload an active unit, so the new site would never be
        # served. The installer must restart nginx after nginx -t.
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("nginx -t", text)
        self.assertIn("systemctl enable", text)
        self.assertIn("systemctl restart nginx", text)
        self.assertLess(text.index("nginx -t"), text.index("systemctl restart nginx"))

    def test_scripts_parse(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
