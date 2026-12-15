#!/usr/bin/env python3
"""Regression tests for OpenUEM installer (#749 CodeRabbit)."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "openuem.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "openuem-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "openuem.json"
AGENTS_MD = REPO_ROOT / "AGENTS.md"


def _code_lines(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


class OpenUEMCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_updater_falls_through_to_apt_on_github_current(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        # exit 1 (already at latest GitHub tag) must reach the apt
        # candidate comparison so Debian package revisions install.
        self.assertIn('"$gh_rc" != "1"', update)
        self.assertLess(update.index('"$gh_rc" != "1"'), update.index("apt-get update"))
        self.assertNotIn(
            'msg_ok "No update required. ${APP} is already at the latest release."',
            update,
        )

    def test_completion_uses_certificate_dns_name(self) -> None:
        tail = self.ct[self.ct.index("openuem_name=") :]
        self.assertIn("console-server", tail)
        self.assertIn("https://${openuem_name}:1323", tail)
        self.assertIn("${openuem_name}:4433", tail)
        self.assertNotIn("https://${HN}:1323", tail)
        # PRRT_kwDOT3k7I87EVb44: ct/openuem.sh runs on the Proxmox host;
        # openuem.ini exists only inside the container. The lookup must
        # run through pct exec, not host awk (which always returned "").
        self.assertIn('pct exec "$CTID" -- awk', tail)
        self.assertNotRegex(tail, r'(?m)^openuem_name="\$\(awk ')
        self.assertGreaterEqual(tail.count('pct exec "$CTID" -- awk'), 2)

    def test_catalog_password_field_is_bare_password(self) -> None:
        # The frontend copies this value verbatim into the PFX import
        # dialog; parenthetical text would become part of the password.
        self.assertEqual(self.catalog["default_credentials"]["password"], "changeit")

    def test_installer_documents_bootstrap_exception(self) -> None:
        self.assertIn("FUNCTIONS_FILE_PATH", self.install)
        self.assertIn("install/ztnet-install.sh", self.install)
        # PRRT_kwDOT3k7I87EVb4g: the authoritative AGENTS.md rule must
        # record the installer exception; no host bootstrap is added.
        agents = AGENTS_MD.read_text(encoding="utf-8")
        self.assertIn("`install/<app>-install.sh` exception", agents)
        self.assertIn("must not be sourced in the guest", agents)
        self.assertNotIn("community-scripts/core", _code_lines(self.install))

    def test_umask_stays_restrictive_through_package_install(self) -> None:
        # PRRT_kwDOT3k7I87EVb4o: `umask 022` reset before installing
        # openuem-server made the postinst create the CA/component keys
        # 0644 in 0755 dirs (world-readable until its final chmod).
        code = _code_lines(self.install)
        self.assertIn("umask 077", code)
        self.assertNotIn("umask 022", code)
        # The restrictive mask must still be in force when the package
        # install runs (no reset between the secrets write and apt).
        self.assertLess(
            code.index("OPENUEM_SECRETS_FILE}.tmp."),
            code.index("apt-get install -y openuem-server"),
        )
        self.assertLess(
            code.rindex("umask 077"), code.index("apt-get install -y openuem-server")
        )

    def test_recovers_ini_credentials_before_generating(self) -> None:
        # PRRT_kwDOT3k7I87EVb4j: with an existing openuem.ini and an
        # empty/missing secrets file, the installer must recover
        # [DB] PostgresPassword / [JWT] Key from the INI — or stop
        # before ALTER ROLE — never generate+persist+apply a new
        # password that the unchanged INI cannot authenticate with.
        # Index code lines only: the comments mention ALTER ROLE before
        # the real statements.
        code = _code_lines(self.install)
        recovery = code.index("ini_db_val=")
        generate = code.index("openssl rand -hex 24")
        persist = code.index("OPENUEM_SECRETS_FILE}.tmp.")
        # Executable ALTER ROLE (the guard's error text also names it).
        alter = code.index("\n    ALTER ROLE")
        self.assertLess(recovery, generate)
        self.assertLess(generate, persist)
        self.assertLess(persist, alter)
        self.assertIn("/etc/openuem-server/openuem.ini", self.install)
        self.assertIn("PostgresPassword", self.install)
        # The hard-stop guard sits between recovery and generation.
        guard = code.index("Refusing to generate a replacement")
        self.assertLess(recovery, guard)
        self.assertLess(guard, generate)
        # Recovery only fills empty values (existing secrets preserved).
        self.assertIn(
            'if [[ -z "${OPENUEM_DB_PASSWORD:-}" && -n "$ini_db_val" ]]',
            self.install,
        )

    def test_keyring_dearmor_noninteractive(self) -> None:
        self.assertIn("gpg --batch --yes --dearmor", self.install)

    def test_secrets_persisted_atomically_before_postgres(self) -> None:
        persist = self.install.index("OPENUEM_SECRETS_FILE}.tmp.")
        pg_touch = self.install.index("runuser -u postgres")
        self.assertLess(persist, pg_touch)
        # Validation must precede the write (bad values never persisted).
        self.assertLess(
            self.install.index("Refusing unsafe database password"), persist
        )
        self.assertIn('mv -f "${OPENUEM_SECRETS_FILE}.tmp.$$"', self.install)

    def test_recovery_awks_extract_ini_values(self) -> None:
        # Behavioural: run the actual awk programs shipped in the
        # installer against a sample openuem.ini ([JWT] before [DB], so
        # the section tracking in the JWT awk is exercised).
        programs = re.findall(
            r"awk -F'=' '([^']+)' /etc/openuem-server/openuem\.ini", self.install
        )
        self.assertGreaterEqual(len(programs), 2)
        db_prog = next(p for p in programs if "PostgresPassword" in p)
        jwt_prog = next(p for p in programs if "in_jwt" in p)
        # Sample values are built at runtime, not literals: a 32-char
        # hex literal trips the gitleaks generic-api-key rule.
        sample_db = "deadbeef" * 2
        sample_jwt = "abcdef01" * 4
        sample = (
            "[Components]\nConsole=yes\n"
            f"[JWT]\nKey = {sample_jwt}\n"
            "[DB]\nPostgresHost=127.0.0.1\n"
            f"PostgresPassword = {sample_db}\n"
            f"PostgresUrl=postgres://openuem:{sample_db}@127.0.0.1:5432/openuem\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            ini = Path(tmp) / "openuem.ini"
            ini.write_text(sample, encoding="utf-8")
            for prog, expected in (
                (db_prog, sample_db),
                (jwt_prog, sample_jwt),
            ):
                r = subprocess.run(
                    ["awk", "-F=", prog, str(ini)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout.strip(), expected)
            # No usable values -> empty (the installer's hard-stop fires).
            ini.write_text("[DB]\nPostgresHost=127.0.0.1\n", encoding="utf-8")
            for prog in (db_prog, jwt_prog):
                r = subprocess.run(
                    ["awk", "-F=", prog, str(ini)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(r.stdout.strip(), "")

    def test_component_keys_match_unit_names(self) -> None:
        # Spaced keys ([openuem - console]) never match the hyphenated
        # unit names used in the lookup loop, silently skipping checks.
        for unit, ini_key in {
            "openuem-console": "Console",
            "openuem-agent-worker": "AgentWorker",
            "openuem-cert-manager-worker": "CertManagerWorker",
            "openuem-notification-worker": "NotificationWorker",
            "openuem-nats": "NATS",
            "openuem-ocsp-responder": "OCSP",
        }.items():
            self.assertIn(f'[{unit}]="{ini_key}"', self.install)

    def test_syntax_and_json(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
