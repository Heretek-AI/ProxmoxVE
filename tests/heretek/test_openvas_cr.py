#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the OpenVAS PR (#694).

Covers: the seven-digit Kali template date pattern (which matched
``0261215_17:14`` for directory ``20261215_17:14/``), the admin password
being written to a world-readable log before ``chmod 600``, the missing
``pipefail`` around ``gvm-setup | tee``, the password parser storing a
mangled sentence instead of the generated password, and the gsad listener
override being written into the package-owned systemd unit (lost on
upgrade). The date-pattern and password-extraction tests execute the
exact patterns/lines shipped in the scripts.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "openvas.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "openvas-install.sh"


class OpenVasCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_kali_date_pattern_matches_eight_digits(self) -> None:
        match = re.search(r"grep -o '([^']+)'", self.ct)
        self.assertIsNotNone(match)
        pattern = match.group(1)
        self.assertEqual(pattern.count("[0-9]"), 12)  # 8 date + 2 hour + 2 minute
        result = subprocess.run(
            ["grep", "-o", pattern],
            input="20261215_17:14/\n",
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.stdout.strip(), "20261215_17:14")

    def test_setup_log_created_mode_600_before_gvm_setup_and_pipefail(self) -> None:
        create = self.install.index('install -m 600 /dev/null "${SETUP_LOG}"')
        setup = self.install.index("gvm-setup 2>&1 | tee")
        self.assertLess(create, setup)
        self.assertIn("bash -o pipefail -c", self.install)

    def test_credentials_created_mode_600_before_write(self) -> None:
        create = self.install.index(
            "install -m 600 /dev/null /opt/openvas/credentials.txt"
        )
        write = self.install.index("cat <<EOF >/opt/openvas/credentials.txt")
        self.assertLess(create, write)

    def _extract_password(self, log_text: str) -> str:
        line = next(
            text_line
            for text_line in self.install.splitlines()
            if text_line.startswith("ADMIN_PASSWORD=")
        )
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "gvm-setup.log"
            log.write_text(log_text, encoding="utf-8")
            script = f'SETUP_LOG="{log}"\n{line}\nprintf "%s" "${{ADMIN_PASSWORD}}"'
            result = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, check=False
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_password_extraction_from_documented_message(self) -> None:
        uuid = "9f1c2e3d-1111-2222-3333-444455556666"
        ansi_sample = (
            "some password-related decoy line\n"
            f"\x1b[32mUser created with password '{uuid}'.\x1b[0m\n"
        )
        self.assertEqual(self._extract_password(ansi_sample), uuid)
        plain_sample = f"User created with password '{uuid}'.\n"
        self.assertEqual(self._extract_password(plain_sample), uuid)

    def test_unrecognized_password_output_rejected_before_storing(self) -> None:
        self.assertEqual(self._extract_password("no credentials here\n"), "")
        guard = self.install.index("refusing to store unrecognized credentials")
        stored = self.install.index('msg_ok "Stored Credentials')
        self.assertLess(guard, stored)
        self.assertIn("exit 1", self.install[guard:stored])

    def test_gsad_listener_override_is_dropin_not_unit_edit(self) -> None:
        self.assertIn("/etc/systemd/system/gsad.service.d/listen.conf", self.install)
        self.assertIn(r"printf '[Service]\nExecStart=\nExecStart=%s\n'", self.install)
        self.assertNotIn("sed -i 's/--listen=", self.install)

    def test_scripts_syntax(self) -> None:
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
