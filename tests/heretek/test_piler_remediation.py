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
   configuration.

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
        self.assertIn("piler_services_to_restore", ct)
        # The dpkg error is preserved (logged, re-emitted, exit code kept)
        # instead of aborting via the ERR trap with services stopped.
        self.assertIn('dpkg_log="$(mktemp)"', ct)
        self.assertIn('if dpkg -i "${deb_file}" >"${dpkg_log}"', ct)
        self.assertIn('cat "${dpkg_log}" >&2', ct)
        self.assertIn('exit "${dpkg_rc}"', ct)
        # Safe path: previously-running services are restarted.
        self.assertIn('systemctl start "${piler_services_to_restore[@]}"', ct)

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
            "systemctl start ${piler_services_to_restore[*]:-piler piler-smtp pilersearch}",
            ct,
        )
        # The retry path must not exit as 'already up to date' before
        # startup when the packages are repaired.
        up_to_date = ct.index("is already up to date")
        audit = ct.index("dpkg --audit", up_to_date)
        self.assertLess(up_to_date, audit)
        self.assertIn("systemctl start pilersearch piler piler-smtp", ct[audit:])
        # Automatic startup stays disabled while packages still need
        # configuration: that branch errors instead of starting.
        self.assertIn(
            "dpkg left packages needing configuration; run 'dpkg --configure -a'",
            ct,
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
