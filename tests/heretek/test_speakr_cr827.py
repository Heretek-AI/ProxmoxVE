#!/usr/bin/env python3
"""Regression tests for Speakr CodeRabbit remediation (PR #827).

Covers:
- frontend/public/json/speakr.json: default login username must be the
  email Speakr requires (admin@example.com), and the release note must
  not claim bumping SPEAKR_VERSION moves existing installations.
- install/speakr-install.sh: custom override values written to .env
  must be serialized as literal dotenv values (Compose must not
  interpolate $VAR or truncate at " #"), and line-break values must
  be rejected explicitly so .env/admin.creds stay consistent.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = ROOT / "install" / "speakr-install.sh"
CT_SCRIPT = ROOT / "ct" / "speakr.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "speakr.json"

OVERRIDE_VARS = [
    "SPEAKR_ADMIN_USERNAME",
    "SPEAKR_ADMIN_EMAIL",
    "SPEAKR_ADMIN_PASSWORD",
    "SPEAKR_TRANSCRIPTION_API_KEY",
    "SPEAKR_TRANSCRIPTION_MODEL",
    "SPEAKR_TEXT_MODEL_API_KEY",
    "SPEAKR_TEXT_MODEL_NAME",
]


class SpeakrCr827Tests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.data = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))

    def test_default_username_is_sign_in_email(self):
        self.assertEqual(
            self.data["default_credentials"]["username"], "admin@example.com"
        )
        self.assertIn("admin@example.com", self.notes)

    def test_release_instructions_cover_existing_installations(self):
        self.assertNotIn(
            "bump SPEAKR_VERSION in the installer to move releases", self.notes
        )
        self.assertIn("affects new installations only", self.notes)
        self.assertIn("/opt/speakr/docker-compose.yml", self.notes)
        self.assertIn("docker compose pull", self.notes)
        self.assertIn("http://127.0.0.1:8899/login", self.notes)

    def test_every_override_is_dotenv_quoted(self):
        env_keys = {
            "SPEAKR_ADMIN_USERNAME": "ADMIN_USERNAME",
            "SPEAKR_ADMIN_EMAIL": "ADMIN_EMAIL",
            "SPEAKR_ADMIN_PASSWORD": "ADMIN_PASSWORD",
            "SPEAKR_TRANSCRIPTION_API_KEY": "TRANSCRIPTION_API_KEY",
            "SPEAKR_TRANSCRIPTION_MODEL": "TRANSCRIPTION_MODEL",
            "SPEAKR_TEXT_MODEL_API_KEY": "TEXT_MODEL_API_KEY",
            "SPEAKR_TEXT_MODEL_NAME": "TEXT_MODEL_NAME",
        }
        for var in OVERRIDE_VARS:
            self.assertIn(f'speakr_env_quote "${var}"', self.install, var)
            unquoted = "printf '%s=%%s\\n' \"$%s\"" % (env_keys[var], var)
            self.assertNotIn(unquoted, self.install, var)

    def test_line_break_values_rejected_before_writing(self):
        guard = self.install.index("SPEAKR_CHECK_VALUE")
        writing = self.install.index("printf 'ADMIN_USERNAME=%s\\n'")
        self.assertLess(guard, writing)
        block = self.install[guard:writing]
        self.assertIn("$'\\n'", block)
        self.assertIn("$'\\r'", block)
        self.assertIn("exit 1", block)

    def test_no_clear_text_url_and_case_has_default(self):
        # Sonar shell:S5332: Speakr serves plaintext HTTP, so its
        # addresses are printed scheme-less (the installer readiness
        # probes use the exempt loopback host). Sonar shell:S131: the
        # CR/LF guard case needs a default clause.
        self.assertNotIn("http://${IP}:8899", self.ct)
        self.assertIn("'%s%s%s%s:8899%s'", self.ct)
        self.assertNotIn("http://<container-ip>:8899", self.install)
        guard = self.install.index("SPEAKR_CHECK_VALUE")
        default = self.install.index("\n  *)", guard)
        self.assertLess(guard, default)

    def test_env_quote_escapes_dollar_quote_and_backslash(self):
        start = self.install.index("speakr_env_quote() {")
        end = self.install.index("\n}\n", start) + len("\n}\n")
        func = self.install[start:end]
        cases = {
            "Correct$horse2026": '"Correct\\$horse2026"',
            "a${FOO}b": '"a\\${FOO}b"',
            'a"b': '"a\\"b"',
            "a\\b": '"a\\\\b"',
            "a # b": '"a # b"',
            "plain": '"plain"',
        }
        for value, expected in cases.items():
            proc = subprocess.run(
                ["bash", "-c", func + 'speakr_env_quote "$1"', "bash", value],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout, expected, value)


if __name__ == "__main__":
    unittest.main()
