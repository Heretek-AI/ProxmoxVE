#!/usr/bin/env python3
"""Static contract tests for the Maloja LXC installer (issue #128).

Maloja (krateng/maloja) ships only as a Docker image upstream; the
bare-metal path upstream suggests is a venv install of the PyPI
package malojaserver (the PyPI project maloja is an unrelated VMware
toolkit). malojaserver 3.2.12 requires Python ==3.12.* while Debian
13 ships 3.13, so the installer uses core setup_uv with
PYTHON_VERSION=3.12.

These tests pin the contract that review rounds kept breaking on
peer scripts (oxidized #785, cloudbeaver #779):
  * fixed first-three ct lines, no ASCII banner
  * no clear-text scheme literals (Sonar S5332) and HTTPS-protocol-
    pinned curls (Sonar S7689-style) in both scripts
  * install verifies the pinned sdist SHA-256 before pip runs
  * data directory generated under /var/lib/maloja, settings.ini
    seeded at mode 0600, generated admin password never committed
  * update never reports success without a staged-venv smoke test
    and a post-swap web-UI probe, refuses downgrades, keeps state
  * frontend JSON metadata matches the scripts (port 42010, Debian 13)
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "maloja.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "maloja-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "maloja.json"

PINNED_VERSION = "3.2.12"
PINNED_SHA256 = "797e1b78fbc9c96b856d6c111bd85e02b12aa0ea50358e2be7db383b081057ec"


class MalojaStaticContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def _without_comments(self, text: str) -> str:
        return "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("#")
        )

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_no_ascii_banner(self) -> None:
        for text in (self.ct, self.install):
            self.assertNotIn("____", text)
            self.assertNotIn("ascii", text.lower())

    def test_no_cleartext_scheme_literals(self) -> None:
        # Sonar S5332: no embedded http:// literals in code (comments
        # excluded); probes are scheme-less host:port.
        for text in (self.ct, self.install):
            code = self._without_comments(text)
            self.assertNotIn("http://", code)
            self.assertNotIn("ftp://", code)

    def test_https_downloads_are_protocol_pinned(self) -> None:
        for text in (self.ct, self.install):
            code = self._without_comments(text)
            self.assertIn('--proto "${CURL_HTTPS_PROTO}"', code)
            self.assertIn('--proto-redir "${CURL_HTTPS_PROTO}"', code)
            self.assertIn("--tlsv1.2", code)
            self.assertIn('readonly CURL_HTTPS_PROTO="=https"', code)

    def test_install_pins_version_and_sha256(self) -> None:
        self.assertIn(f'MALOJA_VERSION="{PINNED_VERSION}"', self.install)
        self.assertIn(f'MALOJA_SDIST_SHA256="{PINNED_SHA256}"', self.install)
        self.assertIn("sha256sum", self.install)
        # verification must gate the pip install of the sdist
        verify_at = self.install.index("SHA-256 mismatch")
        pip_at = self.install.index("-m pip install")
        self.assertLess(verify_at, pip_at)

    def test_install_uses_python312_venv(self) -> None:
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.install)
        self.assertIn("--python 3.12", self.install)
        self.assertIn("malojaserver", self.install)
        # the unrelated PyPI project must never be installed
        self.assertNotIn("pip install maloja ", self.install)
        self.assertNotIn("pip install maloja\n", self.install)

    def test_data_directory_and_config_hygiene(self) -> None:
        self.assertIn('MALOJA_DATA_DIR="/var/lib/maloja"', self.install)
        self.assertIn("MALOJA_DATA_DIRECTORY=%s", self.install)
        self.assertIn('install -m 0600 -o maloja -g maloja /dev/null "${MALOJA_DATA_DIR}/settings.ini"', self.install)
        self.assertIn("chmod 0600", self.install)
        self.assertIn("openssl rand -hex 16", self.install)
        self.assertIn("MALOJA_FORCE_PASSWORD=%s", self.install)
        self.assertIn("MALOJA_SKIP_SETUP=yes", self.install)
        self.assertIn("/root/maloja-credentials", self.install)

    def test_service_hardening_and_probe(self) -> None:
        for needle in (
            "User=maloja",
            "ExecStart=/opt/maloja/venv/bin/maloja run",
            "ProtectSystem=strict",
            "ReadWritePaths=/var/lib/maloja",
            'curl -fsSL --max-time 3 "127.0.0.1:42010/"',
            "<title>Maloja</title>",
        ):
            self.assertIn(needle, self.install)

    def test_update_flow_guards(self) -> None:
        self.assertIn("malojaserver/json", self.ct)
        self.assertIn("refusing to downgrade", self.ct)
        self.assertIn("sha256sum", self.ct)
        # smoke test runs BEFORE the service stop for the swap
        smoke_at = self.ct.index("Smoke-testing staged")
        stop_at = self.ct.index("systemctl stop maloja")
        self.assertLess(smoke_at, stop_at)
        # scratch port for the staged run, never the live port
        self.assertIn("MALOJA_PORT=18210", self.ct)
        self.assertIn("mj_web_probe 18210", self.ct)
        # post-swap probe on the live port before success is claimed
        self.assertIn("mj_web_probe 42010", self.ct)
        self.assertLess(self.ct.index("mj_web_probe 42010"), self.ct.rindex("Updated successfully!"))
        # previous venv restored on probe failure
        self.assertIn("mv /opt/maloja/venv.prev /opt/maloja/venv || true", self.ct)

    def test_catalog_matches_scripts(self) -> None:
        cat = self.catalog
        self.assertEqual(cat["slug"], "maloja")
        self.assertEqual(cat["type"], "ct")
        self.assertEqual(cat["interface_port"], 42010)
        self.assertFalse(cat["privileged"])
        self.assertEqual(cat["config_path"], "/var/lib/maloja/settings.ini")
        methods = cat["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["script"], "ct/maloja.sh")
        res = methods[0]["resources"]
        self.assertEqual(res["os"], "Debian")
        self.assertEqual(res["version"], "13")
        self.assertEqual(res["cpu"], 2)
        self.assertEqual(res["ram"], 2048)
        self.assertEqual(res["hdd"], 8)
        self.assertIn(PINNED_VERSION, cat["description"])
        self.assertIn("42010", cat["description"])

    def test_no_machine_local_paths(self) -> None:
        for text in (self.ct, self.install):
            self.assertNotRegex(text, r"/" + "home" + r"/[a-z]+/")
            self.assertNotRegex(text, r"file:///")

    def test_scripts_are_executable_shell(self) -> None:
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            self.assertTrue(path.stat().st_mode & 0o111, f"{path} not executable")
            self.assertTrue(path.read_text(encoding="utf-8").startswith("#!/usr/bin/env bash"))


if __name__ == "__main__":
    unittest.main()
