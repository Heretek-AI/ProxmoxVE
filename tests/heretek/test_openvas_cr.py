#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the OpenVAS PR (#694).

Covers: the unused Kali template pre-download in the ct entrypoint
(``build_container`` selects and overwrites ``TEMPLATE`` itself), the
admin password being forwarded by ``$STD``/``tee`` into the framework
installation log, the admin password being written to a world-readable
log before ``chmod 600``, the missing ``pipefail`` around ``gvm-setup``,
the password parser storing a mangled sentence instead of the generated
password, and the gsad listener override being written into the
package-owned systemd unit (lost on upgrade). The password-extraction
test executes the exact line shipped in the installer.
"""

from __future__ import annotations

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

    # The Kali template date-pattern test from the first review round is
    # gone with the pre-download itself: ct/openvas.sh no longer parses
    # the linuxcontainers.org listing (build_container owns template
    # selection), so there is no shipped pattern left to pin.

    def test_setup_log_created_mode_600_before_gvm_setup_and_pipefail(self) -> None:
        create = self.install.index('install -m 600 /dev/null "${SETUP_LOG}"')
        setup = self.install.index('gvm-setup >>\\"${SETUP_LOG}\\" 2>&1')
        self.assertLess(create, setup)
        self.assertIn("bash -o pipefail -c", self.install)
        # The output (which includes the generated admin password) must
        # reach only the private setup log: $STD forwards output to the
        # framework log, which error handling later copies host-side.
        self.assertNotIn("| tee", self.install)
        self.assertNotIn('$STD bash -o pipefail -c "gvm-setup', self.install)

    def test_no_kali_template_predownload_in_ct_entrypoint(self) -> None:
        # build_container selects TEMPLATE itself (and overwrites any
        # preset); a manual download before it only wastes bandwidth
        # and disk on a fresh cache.
        self.assertNotIn("fetch_kali_template", self.ct)
        self.assertNotIn("images.linuxcontainers.org", self.ct)
        self.assertNotIn("build_openvas_container", self.ct)
        entry = self.ct.index("\nbuild_container\n")
        self.assertLess(self.ct.index("\nstart\n"), entry)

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
