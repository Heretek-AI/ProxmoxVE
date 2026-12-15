#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the OpenLiteSpeed PR (#699).

Covers: the update recording the installed version, restore_backup reading
the layout create_backup writes (and failures after stopping lshttpd
restarting it), the archive's top-level directory being stripped so
install.sh exists at the extraction root (in a mktemp dir, no ignored
positional arguments), and the credentials file recording the password
install.sh actually generated (from adminpasswd) with a real address.
"""

from __future__ import annotations

import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "openlitespeed.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "openlitespeed-install.sh"


class OpenLiteSpeedCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_update_records_installed_version(self) -> None:
        guard = self.ct.index('OLS_RELEASE="${CHECK_UPDATE_RELEASE#v}"')
        stop = self.ct.index("systemctl stop lshttpd", guard)
        self.assertLess(guard, stop)
        record = 'printf \'%s\\n\' "${OLS_RELEASE}" >"$HOME/.openlitespeed"'
        self.assertIn(record, self.ct)
        self.assertIn(
            'printf \'%s\\n\' "${OLS_RELEASE}" >"${HOME:-/root}/.openlitespeed"',
            self.install,
        )
        # Recorded only after a successful start.
        start = self.ct.rindex("systemctl start lshttpd")
        self.assertLess(start, self.ct.index(record))
        self.assertIn("VERSION_INSTALLED", self.install)

    def test_restore_uses_core_helper_matching_backup_layout(self) -> None:
        self.assertEqual(self.ct.count("create_backup"), 1)
        self.assertEqual(self.ct.count("restore_backup"), 1)
        self.assertNotIn('cp -rf "$BACKUP_DIR', self.ct)
        self.assertNotIn('rm -rf "$BACKUP_DIR"', self.ct)

    def test_failure_after_stop_restarts_service(self) -> None:
        self.assertIn("trap - ERR", self.ct)
        wait_at = self.ct.index('wait "${update_pid}" || update_status=$?')
        failure = self.ct.index("if ((update_status != 0))", wait_at)
        restart = self.ct.index("systemctl start lshttpd", failure)
        exit_at = self.ct.index('exit "${update_status}"', restart)
        self.assertLess(failure, restart)
        self.assertLess(restart, exit_at)

    def test_extraction_strips_top_level_into_mktemp(self) -> None:
        for script in (self.ct, self.install):
            self.assertIn("--strip-components=1", script)
            self.assertIn("mktemp -d", script)
            self.assertNotIn("/tmp/openlitespeed", script)
            self.assertNotIn("install.sh /usr/local/lsws", script)

    def test_strip_components_places_installer_at_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "openlitespeed"
            src.mkdir()
            (src / "install.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            archive = Path(tmp) / "ols.tgz"
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(src, arcname="openlitespeed")
            out = Path(tmp) / "out"
            out.mkdir()
            result = subprocess.run(
                ["tar", "-xzf", str(archive), "-C", str(out), "--strip-components=1"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((out / "install.sh").is_file())

    def test_credentials_use_generated_password_and_real_address(self) -> None:
        self.assertIn("/usr/local/lsws/adminpasswd", self.install)
        self.assertNotIn("openssl rand -base64 18", self.install)
        self.assertNotIn('OLS_ADMIN_PASSWORD="$(openssl', self.install)
        self.assertNotIn("<container-ip>", self.install)
        self.assertIn("URL: ${URL_HOST}:7080", self.install)
        self.assertIn('URL_HOST="[${LOCAL_IP}]"', self.install)
        parse = self.install.index("WebAdmin user/password is admin/")
        write = self.install.index("cat <<EOF >/root/openlitespeed.credentials")
        self.assertLess(parse, write)

    def test_scripts_syntax(self) -> None:
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
