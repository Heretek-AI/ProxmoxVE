#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #700 (Ory Kratos).

1. Major (PRRT_kwDOT3k7I87ES3ac): update_script stopped Kratos BEFORE
   downloading the new release; a failed download left authentication
   down with no restart. The update must stage (download+deploy to a
   temp dir) and smoke-test before stopping, and a failed
   download/stage must leave the service running on the previous
   version. A failed migration must restore the $HOME/.kratos version
   stamp so a retry re-runs the update instead of reporting
   "no update available" (same class as #704/#702 pending-marker).
2. Major (PRRT_kwDOT3k7I87ES3aq): create_backup is idempotent per path
   (a path already in the manifest from a previous failed attempt is
   kept), so a stale store restored over current data on retry. Each
   attempt must use a fresh backup, and the binary-only success path
   must NOT restore configuration/data over the live directories.
3. Minor (PRRT_kwDOT3k7I87ES3az): logo URL returns HTTP 404 (verified
   live; kratos.webp/ory-kratos.webp absent from selfhst/icons).
   Must be null (catalog falls back to the sigil).
4. Major (PRRT_kwDOT3k7I87ES3a9): generated public base_url was plain
   http://$IP:4433, but Kratos keeps Secure on session/CSRF cookies
   outside --dev, so browsers never send them over HTTP. The install
   must document/enforce the HTTPS public-URL prerequisite (warn +
   KRATOS_PUBLIC_URL override + config/JSON notes), never --dev.
5. Major (PRRT_kwDOT3k7I87ES3bJ): serve.admin.base_url does not bind
   the listener; Kratos defaults admin to 0.0.0.0:4434 with no access
   control. The admin listener must bind loopback by default
   (serve.admin.host: 127.0.0.1) and the advertised URL must say so.
6. Major (PRRT_kwDOT3k7I87ES3bP): /var/lib/kratos was chmod 755, so
   any local user could traverse to the 0644 SQLite identity store.
   Must be restricted to owner+group (750).
7. Major (PRRT_kwDOT3k7I87ETYUS): the rerun deleted the pre-update
   recovery snapshot before downloading, so a download failure on
   retry left no snapshot at all. Each attempt must take a fresh,
   separate snapshot without deleting the previous failed snapshot.
8. Major (PRRT_kwDOT3k7I87ETYUY): backup/install failures after
   staging restarted the old binary but kept the new version stamp,
   so the next update reported no update. Both branches must restore
   the previous stamp before exiting.
9. Minor (PRRT_kwDOT3k7I87ETYUi): KRATOS_PUBLIC_URL without a trailing
   slash produced broken ui_urls (https://hostlogin). The base URL
   must be normalized to end with / before deriving endpoint URLs.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "kratos.sh"
INSTALL_PATH = REPO_ROOT / "install" / "kratos-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "kratos.json"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


def lines_between(text: str, start_pat: str, end_pat: str) -> str:
    lines = text.splitlines()
    start = line_no(text, start_pat) - 1
    end = line_no(text, end_pat) - 1
    return "\n".join(lines[start:end])


class KratosUpdateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    # -- thread 1: stop-before-fetch ordering + recovery -----------------
    def test_stage_download_before_stopping_service(self):
        stage_at = line_no(self.ct, r"fetch_and_deploy_gh_release.*_kratos_stage")
        stop_at = line_no(self.ct, r"systemctl stop kratos")
        self.assertLess(stage_at, stop_at)
        # No unconditional stop before the staged deploy.
        for i, line in enumerate(self.ct.splitlines(), start=1):
            if re.search(r"systemctl stop kratos", line):
                self.assertGreater(i, stage_at)

    def test_stage_failure_leaves_service_running(self):
        between = lines_between(
            self.ct,
            r"fetch_and_deploy_gh_release.*_kratos_stage",
            r'msg_ok "Staged Kratos binary"',
        )
        self.assertIn("service left running on previous version", between)
        self.assertIn("exit 1", between)
        # Staged binary is smoke-tested before it may replace the live one.
        self.assertIn("--help", between)

    def test_migration_failure_restores_version_stamp(self):
        between = lines_between(
            self.ct,
            r"migrate sql",
            r'msg_ok "Migrated Database"',
        )
        self.assertIn("kratos_restore_version_stamp", between)
        self.assertIn("migration failed", between)
        helper = lines_between(
            self.ct,
            r"function kratos_restore_version_stamp",
            r"function update_script",
        )
        self.assertIn('>"${HOME}/.kratos"', helper)
        self.assertIn('rm -f "${HOME}/.kratos"', helper)

    # -- thread 2: fresh backup, no restore on success -------------------
    def test_fresh_backup_per_attempt(self):
        # ETYUS: a fresh, separate snapshot per attempt (mktemp dir);
        # the previous failed attempt's snapshot is NOT deleted first.
        self.assertNotRegex(
            self.ct,
            r'rm -rf "\$\{_kratos_backup_store\}"\n\n  if check_for_gh_release',
        )
        self.assertIn('mktemp -d "${_kratos_backup_prefix}.XXXXXXXX"', self.ct)
        mktemp_at = line_no(self.ct, r'mktemp -d "\$\{_kratos_backup_prefix\}')
        stop_at = line_no(self.ct, r"systemctl stop kratos")
        self.assertGreater(mktemp_at, stop_at)

    def test_failed_snapshot_kept_and_only_attempt_store_discarded(self):
        # Migration failure keeps the attempt snapshot for recovery...
        migrate_fail = lines_between(
            self.ct, r"migrate sql", r'msg_ok "Migrated Database"'
        )
        self.assertIn("backup kept at ${_kratos_backup_store}", migrate_fail)
        self.assertNotIn('rm -rf "${_kratos_backup_store}"', migrate_fail)
        # ...and success discards only that attempt's store (retained
        # from test_no_restore_on_success_path).
        between = lines_between(
            self.ct,
            r'msg_ok "Started Service"',
            r'msg_ok "Updated successfully!"',
        )
        self.assertIn('rm -rf "${_kratos_backup_store}"', between)

    def test_backup_and_install_failures_restore_version_stamp(self):
        # ETYUY: both pre-install failure branches restore the stamp.
        backup_fail = lines_between(
            self.ct,
            r"Backing up Configuration and Data",
            r'msg_ok "Backed up Configuration and Data"',
        )
        self.assertIn("kratos_restore_version_stamp", backup_fail)
        self.assertIn("exit 1", backup_fail)
        install_fail = lines_between(
            self.ct,
            r"install -m 0755 \"\$\{_kratos_stage\}/kratos\" /opt/kratos/kratos\.new",
            r'msg_ok "Updated Kratos binary"',
        )
        self.assertIn("kratos_restore_version_stamp", install_fail)
        self.assertIn("exit 1", install_fail)

    def test_no_restore_on_success_path(self):
        # No invocation of the manifest-based helpers (names may still
        # appear in comments explaining why they are not used).
        for line in self.ct.splitlines():
            stripped = line.strip()
            self.assertFalse(stripped.startswith("restore_backup"), line)
            self.assertFalse(stripped.startswith("create_backup"), line)
        # The pre-update snapshot is discarded after a successful start.
        between = lines_between(
            self.ct,
            r'msg_ok "Started Service"',
            r'msg_ok "Updated successfully!"',
        )
        self.assertIn('rm -rf "${_kratos_backup_store}"', between)

    # -- thread 3: logo ----------------------------------------------------
    def test_logo_is_null(self):
        self.assertIsNone(self.data["logo"])

    # -- thread 4: HTTPS public URL prerequisite -------------------------
    def test_public_url_https_prerequisite_documented(self):
        self.assertIn("KRATOS_PUBLIC_URL", self.install)
        self.assertIn('msg_warn "Public URL is plain HTTP', self.install)
        self.assertIn("${KRATOS_PUBLIC_URL}", self.install)
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("HTTPS", notes)
        self.assertIn("Secure", notes)
        self.assertIn("--dev", notes)
        # Generated config must carry the warning where operators edit it.
        self.assertIn("Do not enable --dev", self.install)
        self.assertNotIn(
            "--dev",
            "\n".join(
                line for line in self.install.splitlines() if "ExecStart=" in line
            ),
        )

    # -- thread 5: admin loopback ----------------------------------------
    def test_admin_binds_loopback(self):
        self.assertRegex(self.install, r"host: 127\.0\.0\.1")
        self.assertIn("base_url: http://127.0.0.1:4434/", self.install)
        self.assertNotIn("base_url: http://${KRATOS_HOST}:4434/", self.install)
        warning = " ".join(
            n.get("text", "")
            for n in self.data.get("notes", [])
            if n.get("type") == "warning"
        )
        self.assertIn("loopback", warning)
        self.assertIn("127.0.0.1", warning)
        # Advertised URL must not point operators at the routable IP.
        self.assertNotIn("http://${IP}:4434", self.ct)
        self.assertIn("loopback only", self.ct)

    # -- thread 9: public URL trailing-slash normalization ----------------
    def test_public_url_normalized_before_deriving_ui_urls(self):
        norm_at = line_no(
            self.install,
            r'\[\[ "\$\{KRATOS_PUBLIC_URL\}" == \*/ \]\] \|\| KRATOS_PUBLIC_URL="\$\{KRATOS_PUBLIC_URL\}/"',
        )
        warn_at = line_no(self.install, r'msg_warn "Public URL is plain HTTP')
        ui_at = line_no(self.install, r"ui_url: \$\{KRATOS_PUBLIC_URL\}error")
        self.assertLess(norm_at, warn_at)
        self.assertLess(norm_at, ui_at)

    # -- thread 6: data dir perms ----------------------------------------
    def test_data_dir_restricted_before_migration(self):
        chmod_at = line_no(self.install, r"chmod 750 /var/lib/kratos")
        migrate_at = line_no(
            self.install, r"runuser -u kratos -- /opt/kratos/kratos migrate"
        )
        self.assertLess(chmod_at, migrate_at)
        self.assertNotRegex(self.install, r"chmod 755 /var/lib/kratos")


if __name__ == "__main__":
    unittest.main()
