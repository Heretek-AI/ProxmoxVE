#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #702 (Ory Keto).

1. Major (PRRT_kwDOT3k7I87ES6xV): APP="Ory Keto" makes variables()
   derive NSAPP=oryketo / var_install=oryketo-install, but the shipped
   installer is install/keto-install.sh. NSAPP/var_install must be set
   AFTER variables() (#662/#704 pattern).
2. Major (PRRT_kwDOT3k7I87ES6xk): install made /opt/keto writable by
   the keto user, who could replace the binary that root executes on
   update. /opt/keto must stay root-owned; only the data dir is
   keto-writable. The version probe must run as keto, like migration.
3. Major (PRRT_kwDOT3k7I87ES6xo): the binary version doubled as the
   update-completion marker, so a failed migration made a retry report
   "No update required" and skip migration+startup. A pending-update
   marker must be recorded before the swap, checked before the
   no-update exit, and cleared only after migration+startup succeed.
4. Major (PRRT_kwDOT3k7I87ES6xy): update stopped Keto before
   downloading; a download failure left it stopped (Restart=on-failure
   does not recover an explicit stop). Download+verify+extract must
   happen before the stop, with recovery for post-stop failures.
5. Minor (PRRT_kwDOT3k7I87ES6x8): interface_port 4466 made the catalog
   list headless Keto under "Has web UI" and label 4466 "Web UI".
   Must be null (ports remain in the notes).
6. Minor (PRRT_kwDOT3k7I87ES6yC): DSN-switch instructions omitted
   database initialization; Keto refuses to serve with pending
   migrations. The note must include stop + migrate up + start.
7. Major (PRRT_kwDOT3k7I87ETjDU): Type=simple + immediate is-active
   does not prove Keto finished initializing, yet it cleared the
   pending marker. A bounded /health/ready check (as in the
   installer) must pass before the marker is cleared.
8. Major (PRRT_kwDOT3k7I87ETjDf): pending recovery ran only after
   querying GitHub for the latest release. Recovery of an
   already-swapped binary needs no release metadata and must be
   handled before that lookup.
9. Minor (PRRT_kwDOT3k7I87ETjDm): pending recovery reported success
   without verifying the marker target was actually installed. The
   target must be compared with the installed binary; if the swap
   did not complete, that target is installed before migration.
10. Major (PRRT_kwDOT3k7I87ETjDx): the marker lived in keto-owned
    /var/lib/keto, where the keto user could plant a dangling
    symlink that a root redirect would follow. The marker must live
    in a root-owned directory (/etc/keto).
11. Major (PRRT_kwDOT3k7I87ETjD9): keto.yml was mode 0644, exposing
    any DSN password to every local user. Operators must be told to
    set root:keto 0640 before adding credentials (and the installer
    must ship those perms).
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "keto.sh"
INSTALL_PATH = REPO_ROOT / "install" / "keto-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "keto.json"
INSTALLER_PATH = REPO_ROOT / "install" / "keto-install.sh"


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


class KetoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    # -- thread 1: NSAPP slug --------------------------------------------
    def test_var_install_set_after_variables(self):
        variables_at = line_no(self.ct, r"^variables$")
        nsapp_at = line_no(self.ct, r'^NSAPP="keto"$')
        install_at = line_no(self.ct, r'^var_install="\$\{NSAPP\}-install"$')
        self.assertGreater(nsapp_at, variables_at)
        self.assertGreater(install_at, variables_at)
        self.assertTrue(INSTALLER_PATH.exists())

    # -- thread 2: root-owned binary dir, probe as keto ------------------
    def test_opt_keto_not_writable_by_service_user(self):
        self.assertRegex(self.install, r"install -d -m 0755 /opt/keto /etc/keto")
        self.assertRegex(
            self.install, r"install -d -o keto -g keto -m 0755 /var/lib/keto"
        )
        for line in self.install.splitlines():
            if "/opt/keto" in line and "install -d" in line:
                self.assertNotIn("-o keto", line, line)

    def test_version_probe_runs_as_keto(self):
        self.assertIn("runuser -u keto -- /opt/keto/keto version", self.ct)

    # -- thread 3: pending marker ----------------------------------------
    def test_pending_marker_checked_before_no_update_exit(self):
        pending_at = line_no(
            self.ct, r'if \[\[ -f "\$PENDING_FILE" && ! -L "\$PENDING_FILE" \]\]; then$'
        )
        noupdate_at = line_no(self.ct, r'msg_ok "No update required\.')
        self.assertLess(pending_at, noupdate_at)
        resume = lines_between(
            self.ct,
            r'if \[\[ -f "\$PENDING_FILE" && ! -L "\$PENDING_FILE" \]\]; then',
            r'msg_ok "No update required\.',
        )
        self.assertIn("keto_migrate_and_start", resume)

    def test_pending_recovery_before_github_lookup(self):
        # ETjDf: recovery must not depend on release metadata.
        pending_at = line_no(
            self.ct, r'if \[\[ -f "\$PENDING_FILE" && ! -L "\$PENDING_FILE" \]\]; then$'
        )
        github_at = line_no(self.ct, r"api\.github\.com/repos/ory/keto/releases/latest")
        self.assertLess(pending_at, github_at)

    def test_pending_target_verified_before_success(self):
        # ETjDm: read marker target, resume only if already installed,
        # otherwise fall through to install that recorded target.
        resume = lines_between(
            self.ct,
            r'if \[\[ -f "\$PENDING_FILE" && ! -L "\$PENDING_FILE" \]\]; then',
            r'msg_ok "No update required\.',
        )
        self.assertIn('PENDING_VERSION="$(tr -d', resume)
        self.assertIn('"${PENDING_VERSION#v}" == "${CURRENT_VERSION#v}"', resume)
        self.assertIn('LATEST_VERSION="$PENDING_VERSION"', resume)
        self.assertIn("installing pending target", resume)
        # Empty/corrupt marker is an error, not a silent success.
        self.assertIn("is empty", resume)

    def test_readiness_gate_before_clearing_marker(self):
        # ETjDU: bounded /health/ready probe (installer pattern) must
        # pass before rm of the marker; failure keeps the marker.
        # Ports are parameterized: keto_config_port parses the
        # effective config (serve.read.port / serve.write.port) with
        # the 4466/4467 defaults, and BOTH APIs must report ready
        # (joined with &&) before the marker is cleared — Keto can
        # report read readiness while the write listener failed.
        helper = lines_between(
            self.ct,
            r"function keto_migrate_and_start",
            r"function update_script",
        )
        self.assertIn("function keto_config_port()", self.ct)
        self.assertIn('_keto_read_port="$(keto_config_port read 4466)"', helper)
        self.assertIn('_keto_write_port="$(keto_config_port write 4467)"', helper)
        read_probe = (
            "curl -fsS --max-time 2 --connect-timeout 2 "
            '"http://127.0.0.1:${_keto_read_port}/health/ready" >/dev/null 2>&1 &&'
        )
        write_probe = (
            "curl -fsS --max-time 2 --connect-timeout 2 "
            '"http://127.0.0.1:${_keto_write_port}/health/ready" >/dev/null 2>&1'
        )
        self.assertIn(read_probe, helper)
        self.assertIn(write_probe, helper)
        # Both probes bounded; neither port hard-coded in the URL.
        self.assertEqual(2, helper.count("--max-time 2 --connect-timeout 2"))
        self.assertNotIn("127.0.0.1:4466", helper)
        self.assertNotIn("127.0.0.1:4467", helper)
        # Bounded overall: two attempts, 30s deadline per attempt.
        self.assertIn("seq 1 2", helper)
        self.assertIn("_keto_deadline=$(($(date +%s) + 30))", helper)
        self.assertIn("sleep 2", helper)
        # Config-derived ports are resolved before they are probed.
        derive_at = line_no(helper, r"keto_config_port read 4466")
        probe_at = line_no(helper, r"\$\{_keto_read_port\}/health/ready")
        self.assertLess(derive_at, probe_at)
        ready_at = line_no(helper, r"/health/ready")
        clear_at = line_no(helper, r'rm -f "\$pending_file"')
        self.assertLess(ready_at, clear_at)
        # Marker clearing is gated on BOTH APIs: the not-ready branch
        # keeps the marker and returns before rm is reachable.
        gate_at = line_no(helper, r"if ! \(\(_keto_ready\)\); then")
        self.assertLess(gate_at, clear_at)
        gate = lines_between(
            helper,
            r"if ! \(\(_keto_ready\)\); then",
            r'rm -f "\$pending_file"',
        )
        self.assertIn("did not become ready on both APIs", gate)
        self.assertIn("pending marker kept", gate)
        self.assertIn("return 1", gate)

    def test_marker_in_root_owned_directory(self):
        # ETjDx: not in keto-owned /var/lib/keto; symlink guard before
        # the root redirect that writes it.
        self.assertIn('local PENDING_FILE="/etc/keto/.update-pending"', self.ct)
        self.assertNotIn('"/var/lib/keto/.update-pending"', self.ct)
        self.assertRegex(self.install, r"install -d -m 0755 /opt/keto /etc/keto")
        guard_at = line_no(self.ct, r'\[\[ -L "\$PENDING_FILE" \]\]')
        write_at = line_no(self.ct, r'>"\$PENDING_FILE"')
        self.assertLess(guard_at, write_at)
        self.assertIn("refusing to follow", self.ct)

    def test_pending_marker_written_before_swap_cleared_after_start(self):
        write_at = line_no(self.ct, r'>"\$PENDING_FILE"')
        mv_at = line_no(self.ct, r"mv -f /opt/keto/keto\.new /opt/keto/keto")
        self.assertLess(write_at, mv_at)
        helper = lines_between(
            self.ct,
            r"function keto_migrate_and_start",
            r"function update_script",
        )
        active_at = line_no(helper, r"is-active --quiet keto")
        clear_at = line_no(helper, r'rm -f "\$pending_file"')
        self.assertGreater(clear_at, active_at)
        # Migration failure keeps the marker (no rm on that path).
        migrate_fail = lines_between(
            helper, r"migrate up", r'msg_ok "Ran Database Migrations"'
        )
        self.assertNotIn("rm -f", migrate_fail)
        self.assertIn("pending update marker kept", migrate_fail)

    # -- thread 4: fetch before stop + post-stop recovery ----------------
    def test_download_and_verify_before_stopping_service(self):
        download_at = line_no(self.ct, r'curl .*"\$\{RELEASE_URL\}/\$\{KETO_ASSET\}"')
        checksum_at = line_no(
            self.ct, r"EXPECTED_SHA256.*!=.*ACTUAL_SHA256|ACTUAL_SHA256"
        )
        stop_at = line_no(self.ct, r"systemctl stop keto")
        self.assertLess(download_at, stop_at)
        self.assertLess(checksum_at, stop_at)
        # Download failures are handled explicitly, service untouched.
        self.assertIn("service left running on previous version", self.ct)

    def test_swap_failure_restarts_previous_version(self):
        between = lines_between(
            self.ct,
            r"mv -f /opt/keto/keto\.new /opt/keto/keto",
            r'msg_ok "Updated Ory Keto"',
        )
        self.assertIn("systemctl start keto", between)
        self.assertIn("exit 1", between)
        # Marker is cleared on swap failure (binary unchanged: a retry
        # must take the normal update path, not the resume path).
        self.assertIn('rm -f "$PENDING_FILE"', between)

    # -- thread 5: headless interface_port --------------------------------
    def test_interface_port_null(self):
        self.assertIsNone(self.data["interface_port"])
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("4466", notes)
        self.assertIn("4467", notes)

    # -- thread 6: DSN-switch initialization -----------------------------
    def test_dsn_switch_note_includes_migration(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("systemctl stop keto", notes)
        self.assertIn(
            "runuser -u keto -- /opt/keto/keto migrate up -y -c /etc/keto/keto.yml",
            notes,
        )
        self.assertIn("systemctl start keto", notes)

    def test_config_restricted_before_dsn_credentials(self):
        # ETjD9: DSN may carry a password; restrict before adding it.
        warnings = " ".join(
            n.get("text", "")
            for n in self.data.get("notes", [])
            if n.get("type") == "warning"
        )
        self.assertIn("chown root:keto /etc/keto/keto.yml", warnings)
        self.assertIn("chmod 0640 /etc/keto/keto.yml", warnings)
        # Installer ships the restricted perms, not world-readable 0644.
        self.assertIn("chown root:keto /etc/keto/keto.yml", self.install)
        self.assertIn("chmod 0640 /etc/keto/keto.yml", self.install)
        self.assertNotIn("chmod 0644 /etc/keto/keto.yml", self.install)


if __name__ == "__main__":
    unittest.main()
