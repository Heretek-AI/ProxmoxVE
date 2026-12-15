#!/usr/bin/env python3
"""Regression tests for the PR #716 (Piler) review remediation.

Covers the six CodeRabbit findings on ``ct/piler.sh``,
``install/piler-install.sh`` and ``frontend/public/json/piler.json``:

1. update path: a ``dpkg -i`` failure after the archive services were
   stopped must preserve the dpkg error, restore the prior service
   state when that is safe, and print recovery instructions when
   dpkg left packages needing configuration;
2. catalog ``default_credentials`` must carry the actual upstream
   default password (``pilerrocks``) and ``~/piler.creds`` must
   include the admin password;
3. the built-in ``auditor@local`` / ``auditor`` account must appear
   in the credential-change warnings (catalog note + installer);
4. ``/etc/piler/manticore.conf`` (contains the DB password) must be
   ``root:piler`` mode 0750, not world-readable;
5. ``SITE_URL`` must default to the reachable container IP, not the
   container hostname;
6. nginx must be config-tested and reloaded after the Piler site is
   enabled, so a fresh install does not keep serving the old site;
7. the dpkg log must be allocated before the archive services are
   stopped, so a mktemp failure (missing TMPDIR) leaves the running
   archive untouched instead of aborting with services stopped;
8. forward recovery must include service startup: the package scripts
   do not start piler/piler-smtp, so repairing packages left needing
   configuration must be followed by an explicit start (and the
   'already up to date' retry path must start them too), while
   automatic startup stays disabled while packages still need
   configuration;
9. both ``dpkg --audit`` gates must capture stderr (``2>&1``): a fatal
   audit failure reports on stderr with empty stdout, which the old
   ``2>/dev/null`` form treated as a clean audit;
10. automatic startup on the already-up-to-date path must be limited
    to services recorded as awaiting recovery before they were
    stopped - an operator's deliberate stop must not be overridden by
    an ordinary update check;
11. the forward-recovery regression checks must match executable
    statements and the audit predicate inside their branches (empty
    audit executes startup; non-empty audit exits without startup),
    not command text that also appears in recovery messages;
12. the pending-recovery record write must fail closed before any
    service is stopped (no ``|| true``), and must merge the prior
    record via a separate temp file (no same-file truncation);
13. scoped regression checks: the failed-update clean-audit branch's
    own startup before restoration reporting/record removal, the
    nonempty (``-gt 0``) pending guard in the up-to-date branch, and
    record cleanup asserted in each of the three startup branches.

Upstream defaults verified in ``jsuto/piler`` ``util/db-mysql.sql``
(1.4.9): admin hash matches ``pilerrocks``, auditor hash matches
``auditor`` (md5crypt, checked with ``openssl passwd -1``).
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "piler.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "piler-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "piler.json"


class PilerRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_scripts_parse(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(
                ["bash", "-n", str(path)],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(r.returncode, 0, f"{path}: {r.stderr}")

    def test_update_dpkg_failure_restores_prior_service_state(self):
        ct = self.ct
        # Prior state is recorded before the services are stopped.
        for svc in ("piler", "piler-smtp"):
            marker = f"systemctl is-active --quiet {svc}"
            self.assertIn(marker, ct)
            self.assertLess(
                ct.index(marker), ct.index("systemctl stop piler piler-smtp")
            )
        self.assertIn("systemctl is-active --quiet piler", ct)
        self.assertIn("piler_services_to_restore", ct)
        # The dpkg error is preserved (logged, re-emitted, exit code kept)
        # instead of aborting via the ERR trap with services stopped.
        self.assertIn('dpkg_log="$(mktemp)"', ct)
        self.assertIn('if dpkg -i "${deb_file}" >"${dpkg_log}"', ct)
        self.assertIn('cat "${dpkg_log}" >&2', ct)
        self.assertIn('exit "${dpkg_rc}"', ct)
        # Safe path: services awaiting recovery are restarted. Scoped to
        # the failed-update clean-audit branch: the same start text in
        # the up-to-date branch (piler.sh:75) must not satisfy this, so
        # deleting the restore at the failed-update site fails here.
        lines = self._failed_update_branch_lines()
        else_idx = next(i for i, ln in enumerate(lines) if ln.strip() == "else")
        clean = lines[else_idx:]
        starts = [
            (i, ln.strip())
            for i, ln in enumerate(clean)
            if ln.strip().startswith("systemctl start")
        ]
        self.assertEqual(len(starts), 1, starts)
        start_rel, start_line = starts[0]
        self.assertEqual(
            start_line,
            'systemctl start "${piler_pending_services[@]}" || restore_rc=$?',
        )
        guard_rel = max(
            i
            for i, ln in enumerate(clean[:start_rel])
            if ln.strip().startswith("if [[")
        )
        self.assertIn("${#piler_pending_services[@]} -gt 0", clean[guard_rel])
        restored_rel = next(
            i for i, ln in enumerate(clean) if 'msg_ok "Restored ${APP} services' in ln
        )
        rm_rel = next(
            i for i, ln in enumerate(clean) if 'rm -f "$piler_pending_file"' in ln
        )
        self.assertLess(start_rel, restored_rel)
        self.assertLess(restored_rel, rm_rel)

    def test_update_dpkg_failure_unsafe_recovery_instructions(self):
        ct = self.ct
        self.assertIn("dpkg --audit", ct)
        self.assertIn("dpkg --configure -a", ct)
        self.assertIn("apt-get install -f", ct)
        # The failure path must explain the package was kept for retry.
        self.assertIn("${deb_file} kept for retry", ct)

    def test_dpkg_log_allocated_before_service_stop(self):
        ct = self.ct
        # mktemp runs before the services are stopped, so an allocation
        # failure leaves the running archive unchanged.
        self.assertLess(
            ct.index('dpkg_log="$(mktemp)"'),
            ct.index("systemctl stop piler piler-smtp"),
        )
        self.assertIn(
            "Failed to allocate a temporary log file; aborting update with "
            "${APP} services still running.",
            ct,
        )

    def test_forward_recovery_starts_previously_running_services(self):
        ct = self.ct
        # Steps 1-3 repair the package but do not start the services;
        # the guidance must start the previously running ones (the
        # package scripts do not).
        self.assertIn(
            "then start the services that were running "
            "(the package scripts do not start them)",
            ct,
        )
        self.assertIn(
            "systemctl start ${piler_pending_services[*]:-piler piler-smtp pilersearch}",
            ct,
        )
        # Automatic startup stays disabled while packages still need
        # configuration: that branch errors instead of starting.
        self.assertIn(
            "dpkg left packages needing configuration; run 'dpkg --configure -a'",
            ct,
        )

    def test_audit_gates_capture_stderr(self):
        # A fatal dpkg --audit failure reports on stderr with empty
        # stdout; discarding stderr made it indistinguishable from a
        # clean audit, so both gates must capture it (2>&1).
        self.assertIn("dpkg --audit 2>&1", self.ct)
        self.assertNotIn("dpkg --audit 2>/dev/null", self.ct)
        self.assertEqual(self.ct.count("dpkg --audit 2>&1"), 2)

    def _failed_update_branch_lines(self):
        ct = self.ct
        start = ct.index('if [[ -n "$(dpkg --audit 2>&1)" ]]; then')
        end = ct.index('exit "${dpkg_rc}"', start)
        return ct[start:end].splitlines()

    def _up_to_date_branch_lines(self):
        ct = self.ct
        start = ct.index('if [[ "$current_version" == "$latest_version" ]]')
        end = ct.index("deb_url=", start)
        return ct[start:end].splitlines()

    def _executable_starts(self, lines):
        return [
            (i, ln.strip())
            for i, ln in enumerate(lines)
            if ln.strip().startswith("systemctl start")
        ]

    def test_up_to_date_branch_clean_audit_starts_pending_services(self):
        # Check the executable statement in the branch, not the command
        # text in the recovery message: deleting the real startup must
        # fail this test even though the message still names it.
        lines = self._up_to_date_branch_lines()
        audit_idx = next(i for i, ln in enumerate(lines) if "dpkg --audit 2>&1" in ln)
        # Predicate must be the empty-audit (clean) form.
        self.assertIn('-z "$(dpkg --audit 2>&1)"', lines[audit_idx])
        starts = self._executable_starts(lines)
        self.assertEqual(len(starts), 1, starts)
        start_idx, start_line = starts[0]
        self.assertEqual(start_line, 'systemctl start "${piler_pending_services[@]}"')
        # Startup executes only on the clean-audit side of the gate...
        self.assertGreater(start_idx, audit_idx)
        else_idx = next(
            i for i, ln in enumerate(lines) if i > audit_idx and ln.strip() == "else"
        )
        self.assertLess(start_idx, else_idx)
        # ...and only when a pending-recovery record exists, so an
        # ordinary no-update run (no record) cannot override a service
        # the operator deliberately stopped.
        guard_idx = max(
            i
            for i, ln in enumerate(lines[:start_idx])
            if ln.strip().startswith("if [[")
        )
        self.assertIn("piler_pending_services", lines[guard_idx])
        # Positive predicate: flipping -gt 0 to -eq 0 would skip startup
        # for a nonempty pending set and run it for an empty one, and
        # must fail here. Empty set executes no startup because the only
        # executable start sits inside this guard block (before its fi).
        self.assertIn("${#piler_pending_services[@]} -gt 0", lines[guard_idx])
        self.assertNotIn("-eq 0", lines[guard_idx])
        fi_idx = next(
            i
            for i, ln in enumerate(lines[start_idx:], start=start_idx)
            if ln.strip() == "fi"
        )
        self.assertLess(start_idx, fi_idx)
        # Non-empty audit side: exits without any executable startup.
        dirty = lines[else_idx:]
        self.assertEqual(self._executable_starts(dirty), [])
        self.assertTrue(any(ln.strip().startswith("exit 1") for ln in dirty), dirty)

    def test_pending_recovery_recorded_before_stop_and_cleared_after(self):
        ct = self.ct
        # The record write fails closed BEFORE the services are stopped:
        # its call site aborts (exit 1) and precedes the stop, with no
        # permissive || true on the write path.
        call_at = ct.index("! piler_write_pending_recovery; then")
        stop_at = ct.index("systemctl stop piler piler-smtp")
        self.assertLess(call_at, stop_at)
        abort_block = ct[call_at:stop_at]
        self.assertIn("exit 1", abort_block)
        self.assertIn("Failed to record", abort_block)
        self.assertNotIn("piler_write_pending_recovery || true", ct)
        self.assertNotIn('>"$piler_pending_file"', ct)
        self.assertIn('mv "$pending_tmp" "$piler_pending_file"', ct)
        self.assertIn('piler_pending_file="/var/lib/piler/pending-recovery"', ct)

    def _pending_writer_harness(
        self,
        root: Path,
        pending_file: Path,
        services: str,
        *,
        conditional: bool = False,
        fail_printf: bool = False,
    ):
        start = self.ct.index("piler_write_pending_recovery() {")
        end = self.ct.index("\n  }\n", start) + len("\n  }\n")
        func = self.ct[start:end]
        harness = root / "harness.sh"
        # Production invokes the writer through
        # `if ! piler_write_pending_recovery`, which disables implicit
        # errexit inside the function; the standalone form below keeps
        # the merge checks exercising the original `set -e` context.
        if conditional:
            invoke = "if ! piler_write_pending_recovery; then exit 1; fi\n"
        else:
            invoke = "piler_write_pending_recovery\n"
        # fail_printf injects a write failure AFTER mktemp has
        # allocated the temp file (a bash function shadows the printf
        # builtin the writer uses for the record write), so only the
        # writer's explicit write guard can stop the failed write
        # from reaching `mv`.
        inject = "printf() { return 1; }\n" if fail_printf else ""
        harness.write_text(
            "#!/usr/bin/env bash\n"
            "set -Ee -o pipefail\n"
            f'piler_pending_file="{pending_file}"\n'
            f"piler_services_to_restore=({services})\n" + func + "\n" + inject + invoke,
            encoding="utf-8",
        )
        return harness

    def test_pending_record_write_failure_fails_closed_under_conditional_caller(self):
        # Behavioural: under the production caller's conditional
        # context there is no implicit errexit inside the writer, so a
        # write failure after a successful mktemp must be caught by
        # the explicit guard: the call returns nonzero and the prior
        # recovery record is left byte-for-byte unchanged. Without the
        # guard the failed (empty) temp file reaches `mv`, replaces
        # the prior record and the writer returns success.
        import tempfile

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pending = root / "pending-recovery"
            prior = "pilersearch\npiler\n"
            pending.write_text(prior, encoding="utf-8")
            harness = self._pending_writer_harness(
                root, pending, "piler-smtp", conditional=True, fail_printf=True
            )
            r = subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True, timeout=60
            )
            self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(pending.read_text(encoding="utf-8"), prior)

    def test_pending_record_merges_prior_record_without_truncation(self):
        # Behavioural: extract the writer and run it. A prior pending
        # service that is already stopped (not in the new active set)
        # survives a retry; the same-file truncation implementation
        # (cat + redirect onto one file) loses it and fails here.
        import tempfile

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pending = root / "pending-recovery"
            pending.write_text("pilersearch\npiler\n", encoding="utf-8")
            harness = self._pending_writer_harness(root, pending, "piler piler-smtp")
            r = subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True, timeout=60
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(
                pending.read_text(encoding="utf-8").splitlines(),
                ["pilersearch", "piler", "piler-smtp"],
            )
            # Retry with nothing currently active: prior record survives.
            harness = self._pending_writer_harness(root, pending, "")
            r = subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True, timeout=60
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(
                pending.read_text(encoding="utf-8").splitlines(),
                ["pilersearch", "piler", "piler-smtp"],
            )
            # Fail closed: unwritable location (missing directory)
            # returns non-zero instead of silently dropping the record.
            harness = self._pending_writer_harness(
                root, root / "missing-dir" / "pending-recovery", "piler"
            )
            r = subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True, timeout=60
            )
            self.assertNotEqual(r.returncode, 0)

    def test_pending_record_cleared_in_each_startup_branch(self):
        ct = self.ct
        # Exactly the three cleanup sites; removing any one fails both
        # this count and its scoped ordering check below.
        self.assertEqual(ct.count('rm -f "$piler_pending_file"'), 3)
        # Branch 1: already-up-to-date clean-audit startup, then clear.
        lines = self._up_to_date_branch_lines()
        start_idx = next(
            i for i, ln in enumerate(lines) if ln.strip().startswith("systemctl start")
        )
        rm_idx = next(
            i for i, ln in enumerate(lines) if 'rm -f "$piler_pending_file"' in ln
        )
        self.assertLess(start_idx, rm_idx)
        # Branch 2: failed-update clean-audit restore (scoped above):
        # clear only after the restore_rc success report.
        flines = self._failed_update_branch_lines()
        else_idx = next(i for i, ln in enumerate(flines) if ln.strip() == "else")
        clean = flines[else_idx:]
        restored_idx = next(
            i for i, ln in enumerate(clean) if 'msg_ok "Restored ${APP} services' in ln
        )
        rm_idx = next(
            i for i, ln in enumerate(clean) if 'rm -f "$piler_pending_file"' in ln
        )
        self.assertLess(restored_idx, rm_idx)
        # The restore-failure side must not clear the record.
        dirty = flines[:else_idx]
        self.assertNotIn('rm -f "$piler_pending_file"', "\n".join(dirty))
        # Branch 3: successful update starts all services, then clears.
        tail_at = ct.index('rm -f "${deb_file}" "${dpkg_log}"')
        tail = ct[tail_at:]
        self.assertLess(
            tail.index("systemctl start pilersearch"),
            tail.index("systemctl start piler-smtp"),
        )
        self.assertLess(
            tail.index("systemctl start piler-smtp"),
            tail.index('rm -f "$piler_pending_file"'),
        )
        self.assertLess(
            tail.index('rm -f "$piler_pending_file"'),
            tail.index('msg_ok "Updated successfully!"'),
        )

    def test_default_credentials_password_is_upstream_default(self):
        creds = self.catalog["default_credentials"]
        self.assertEqual(creds["username"], "admin@local")
        self.assertEqual(creds["password"], "pilerrocks")

    def test_auditor_account_in_credential_warnings(self):
        warnings = " ".join(
            n["text"] for n in self.catalog["notes"] if n.get("type") == "warning"
        ).lower()
        self.assertIn("auditor@local", warnings)
        self.assertIn("change or disable", warnings)
        # Installer instruction (~/piler.creds) matches the catalog note.
        self.assertIn("admin@local / pilerrocks", self.install)
        self.assertIn("auditor@local / auditor", self.install)
        creds_block = self.install[self.install.index("cat >~/piler.creds") :]
        self.assertIn("change or disable", creds_block.lower())

    def test_manticore_conf_restricted_permissions(self):
        self.assertIn("chown root:piler /etc/piler/manticore.conf", self.install)
        self.assertIn("chmod 750 /etc/piler/manticore.conf", self.install)
        self.assertNotIn("chmod +x /etc/piler/manticore.conf", self.install)

    def test_site_url_defaults_to_container_ip(self):
        self.assertIn("hostname -I", self.install)
        site_url_lines = [
            line for line in self.install.splitlines() if "SITE_URL" in line
        ]
        self.assertTrue(site_url_lines, "no SITE_URL assignment found")
        joined = " ".join(site_url_lines)
        self.assertIn("${CONTAINER_IP}", joined)
        self.assertNotIn("SITE_NAME", joined)
        # Mail hostname stays separate from the web address.
        self.assertIn("SMTP_DOMAIN'] = '${PILER_FQDN}'", self.install)

    def test_nginx_configtest_and_reload_after_site_enable(self):
        enable_link = self.install.index("sites-enabled/piler")
        nginx_t = self.install.index("nginx -t")
        reload_idx = self.install.index("systemctl reload nginx")
        self.assertLess(enable_link, nginx_t)
        self.assertLess(nginx_t, reload_idx)
        # Existing enable step is preserved before the reload.
        self.assertLess(self.install.index("systemctl enable --now nginx"), reload_idx)


if __name__ == "__main__":
    unittest.main()
