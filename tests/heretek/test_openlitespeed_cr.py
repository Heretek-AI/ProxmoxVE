#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the OpenLiteSpeed PR (#699).

Covers: the update recording the installed version, restore_backup reading
the layout create_backup writes (and failures after stopping lshttpd
restarting it), the archive's top-level directory being stripped so
install.sh exists at the extraction root (in a mktemp dir, no ignored
positional arguments), and the credentials file recording the password
install.sh actually generated (from adminpasswd) with a real address. A
retained backup manifest from an earlier failed update must block a new
update before anything is stopped or overwritten: create_backup would
skip the already-manifested paths (keeping the stale snapshot) and the
later restore_backup would silently replace configuration edited since
the failure with that older snapshot.
"""

from __future__ import annotations

import os
import re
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

    def test_retained_backup_manifest_blocks_update_before_stop(self) -> None:
        # A manifest left by an earlier failed update is detected before
        # the service stop and before create_backup merges into the same
        # store; the refusal names the retained store and does not
        # auto-restore or delete it.
        guard = self.ct.index("Unresolved backup")
        stop = self.ct.index("systemctl stop lshttpd")
        create = self.ct.index("create_backup /usr/local/lsws/conf")
        self.assertLess(guard, stop)
        self.assertLess(guard, create)
        assign = self.ct.index("BACKUP_DIR:-/opt/openlitespeed.backup")
        self.assertLess(assign, guard)
        self.assertLess(assign, stop)
        self.assertIn("exit 1", self.ct[guard:stop])
        self.assertNotIn("restore_backup", self.ct[:guard])
        self.assertNotIn('rm -rf "${BACKUP_DIR', self.ct[:guard])

    def test_unresolved_backup_aborts_update_behaviorally(self) -> None:
        # Run update_script with a retained manifest in BACKUP_DIR: it must
        # refuse before stopping the service or backing anything up, and
        # leave the retained snapshot untouched for manual reconciliation.
        match = re.search(r"(function update_script\(\) \{.*?\n\})", self.ct, re.S)
        self.assertIsNotNone(match, "update_script() not found in ct/openlitespeed.sh")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            store = root / "backup"
            store.mkdir()
            manifest = store / ".manifest"
            manifest.write_text("/usr/local/lsws/conf\n", encoding="utf-8")
            fake_lshttpd = root / "lshttpd"
            fake_lshttpd.write_text("#!/bin/sh\n", encoding="utf-8")
            fake_lshttpd.chmod(0o755)
            call_log = root / "calls.log"
            call_log.touch()
            body = match.group(1).replace(
                "/usr/local/lsws/bin/lshttpd", str(fake_lshttpd)
            )
            script = root / "run-update.sh"
            script.write_text(
                "#!/usr/bin/env bash\n"
                "set -e\n"
                f'BACKUP_DIR="{store}"\n'
                f'CALL_LOG="{call_log}"\n'
                'APP="OpenLiteSpeed"\n'
                'HOME="' + str(root) + '"\n'
                "header_info() { :; }\n"
                "check_container_storage() { :; }\n"
                "check_container_resources() { :; }\n"
                'msg_info() { echo "INFO: $*"; }\n'
                'msg_ok() { echo "OK: $*"; }\n'
                'msg_warn() { echo "WARN: $*" >&2; }\n'
                'msg_error() { echo "ERROR: $*" >&2; }\n'
                'check_for_gh_release() { CHECK_UPDATE_RELEASE="v1.2.3"; }\n'
                'systemctl() { echo "systemctl $*" >>"$CALL_LOG"; }\n'
                'create_backup() { echo "create_backup $*" >>"$CALL_LOG"; }\n'
                'restore_backup() { echo "restore_backup $*" >>"$CALL_LOG"; }\n'
                + body
                + "\nupdate_script\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                ["/bin/bash", str(script)],
                capture_output=True,
                text=True,
                env=dict(os.environ),
                timeout=30,
                check=False,
            )
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("Unresolved backup", result.stderr)
            self.assertIn(str(store), result.stderr)
            self.assertEqual(call_log.read_text(encoding="utf-8"), "")
            self.assertEqual(
                manifest.read_text(encoding="utf-8"), "/usr/local/lsws/conf\n"
            )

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
