"""Regression tests for Polis CodeRabbit remediation (PR #792).

Covers ct/polis.sh: failure exit status when no installation exists;
install/polis-install.sh: IPv6 bracketing in the default public URL
and the bounded health-check wait; and frontend/public/json/polis.json:
the JSON-editor install-method type and the existing-stack upgrade
instructions.
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "polis.sh"
INSTALL_SCRIPT = ROOT / "install" / "polis-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "polis.json"


def _run_block(block: str, env: dict[str, str]) -> str:
    # Isolate from any POLIS_PUBLIC_URL exported in the parent
    # environment: the installer preserves a nonempty override, so
    # an inherited value would break the default-URL cases. The
    # explicit-override case still sets its own value below.
    base = {"POLIS_PUBLIC_URL": ""}
    base.update(env)
    exports = "\n".join(f'{k}="{v}"' for k, v in base.items())
    script = f"{exports}\n{block}\nprintf '%s' \"$POLIS_PUBLIC_URL\"\n"
    proc = subprocess.run(
        ["bash", "-c", script], capture_output=True, text=True, timeout=30
    )
    assert proc.returncode == 0, proc.stderr
    return proc.stdout


class PolisCr792Tests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def _ipv6_block(self) -> str:
        start = self.install.index('if [[ -z "${POLIS_PUBLIC_URL:-}" ]]')
        end = self.install.index("\nfi\n", start) + len("\nfi")
        return self.install[start:end]

    def test_missing_install_exits_nonzero(self):
        guard = self.ct.index("if [[ ! -f /opt/polis/docker-compose.yml ]]")
        self.assertIn("exit 1", self.ct[guard : guard + 200])

    def test_ipv6_literal_bracketed(self):
        # Sonar shell:S5332: the default is the https address (nginx
        # terminates TLS on 443), so no explicit port is present.
        url = _run_block(self._ipv6_block(), {"LOCAL_IP": "2001:db8::10"})
        self.assertEqual(url, "https://[2001:db8::10]")
        parsed = urlparse(url)
        self.assertEqual(parsed.hostname, "2001:db8::10")
        self.assertIsNone(parsed.port)

    def test_ipv4_literal_unchanged(self):
        url = _run_block(self._ipv6_block(), {"LOCAL_IP": "192.168.31.50"})
        self.assertEqual(url, "https://192.168.31.50")

    def test_explicit_public_url_override_preserved(self):
        url = _run_block(
            self._ipv6_block(),
            {
                "LOCAL_IP": "2001:db8::10",
                "POLIS_PUBLIC_URL": "https://polis.example.com",
            },
        )
        self.assertEqual(url, "https://polis.example.com")

    def test_sonar_tls_termination_and_cleartext_only_on_loopback(self):
        # Sonar shell:S5332 (functional): Jackson serves plain HTTP,
        # so the installer terminates TLS at nginx on 443 with an
        # install-generated self-signed certificate and proxies to
        # Jackson on loopback; the only clear-text URLs left in the
        # scripts are exempt loopback ones (health poll, proxy_pass).
        for text in (self.install, self.ct):
            for url in re.findall(r"http://[^\s\"']*", text):
                self.assertTrue(
                    url.startswith("http://127.0.0.1"),
                    f"non-loopback clear-text URL: {url}",
                )
        self.assertIn("proxy_pass http://127.0.0.1:5225;", self.install)
        self.assertIn("ssl_certificate /etc/nginx/ssl/polis.crt;", self.install)
        self.assertIn('POLIS_PUBLIC_URL="https://[${LOCAL_IP}]"', self.install)
        self.assertNotIn("NOSONAR", self.install)
        self.assertNotIn("NOSONAR", self.ct)

    def test_ct_footer_uses_printf_v_and_https(self):
        # Sonar shell:S1192: one printf -v footer with CL_RESET
        # hoisted, so no literal is repeated per line.
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("https://%s", self.ct)
        self.assertNotIn("http://${IP}", self.ct)

    def test_health_wait_bounded(self):
        self.assertIn("--connect-timeout", self.install)
        self.assertIn("--max-time", self.install)
        self.assertIn("POLIS_DEADLINE", self.install)
        self.assertIn("date +%s", self.install)
        self.assertNotIn("seq 1 60", self.install)


class PolisCr792CatalogTests(unittest.TestCase):
    def setUp(self):
        self.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_install_method_type_supported_by_json_editor(self):
        self.assertEqual(self.catalog["install_methods"][0]["type"], "default")
        self.assertEqual(self.catalog["type"], "ct")
        self.assertEqual(self.catalog["install_methods"][0]["script"], "ct/polis.sh")

    def test_existing_stack_upgrade_instructions(self):
        text = "\n".join(note["text"] for note in self.catalog["notes"])
        self.assertIn("/opt/polis/docker-compose.yml", text)
        self.assertIn("docker compose pull", text)
        self.assertIn("/opt/polis/.env unchanged", text)
        self.assertIn("database backup first", text)


if __name__ == "__main__":
    unittest.main()
