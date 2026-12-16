#!/usr/bin/env python3
"""Regression tests for the OCS Inventory NG LXC installer (issue #455).

Covers the contract the installer must keep:
  * the ct script's first three lines stay byte-identical to the template
    and NSAPP is pinned after variables() so the spaced APP name maps to
    install/ocs-inventory-ng-install.sh,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install ocs-inventory-ng with the exact 3.1.0 pin (releases-
    shaped per-package manifest: "latest" fails closed) and the
    per-package rolling release base,
  * PostgreSQL 15 is provisioned through the core helpers with a
    generated ocsdb/ocsuser password stored only in mode-0600 files and
    never printed; existing env files are preserved, never regenerated
    over, and the default migration admin/admin password is replaced,
  * the env reader parses OCS_INVENTORY_NG_HOST/PORT (bind/port fall back
    to loopback 18120), host/port validation accepts only loopback,
    localhost, ::1 or dotted-quad IPv4 and 1-65535, and the bounded
    /api-check/ probe checks both HTTP 200 and "API is online!",
  * updates run tap_pkg_update before stopping the service, migrate before
    restart and roll back once when migrate/restart/probe fails; the
    minutely automation timer is installed,
  * catalog metadata and resource defaults agree with the ct script.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "ocs-inventory-ng-install.sh"
CT = REPO_ROOT / "ct" / "ocs-inventory-ng.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "ocs-inventory-ng.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class OcsInventoryNgInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- structure: header, slug, pin, release base -------------------

    def test_ct_header_nsapp_and_port(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text().splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], ztnet)
        self.assertIn('APP="OCS Inventory NG"', self.ct)
        self.assertIn('NSAPP="ocs-inventory-ng"', self.ct)
        self.assertGreater(
            self.ct.index('NSAPP="ocs-inventory-ng"'),
            self.ct.index("\nvariables\n"),
        )
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_ocs_inventory_ng_host=", self.ct)
        self.assertIn("export var_ocs_inventory_ng_port=", self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-16}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertNotIn("wait -n", self.ct)
        self.assertNotIn("wait -n", self.installer)

    def test_installer_uses_tap_pkg_pinned_and_fails_closed(self) -> None:
        self.assertIn(
            'OCS_INVENTORY_NG_VERSION="${OCS_INVENTORY_NG_VERSION:-3.1.0}"',
            self.installer,
        )
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ocs-inventory-ng-latest"',
            self.installer,
        )
        self.assertIn(
            'if ! tap_pkg_install ocs-inventory-ng "$OCS_INVENTORY_NG_VERSION" "$TAP_ARCH"; then',
            self.installer,
        )
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        self.assertIn('PG_VERSION="15" setup_postgresql', self.installer)
        self.assertIn(
            'PG_DB_NAME="ocsdb" PG_DB_USER="ocsuser" PG_DB_PASS="$ocs_db_password"',
            self.installer,
        )
        self.assertIn(
            "/opt/ocs-inventory-ng/current/bin/ocs-inventory-ng", self.installer
        )
        self.assertIn("/opt/ocs-inventory-ng/ocs-inventory-ng.env", self.installer)
        self.assertIn("/root/ocs-inventory-ng-credentials.txt", self.installer)
        self.assertIn("ocs-inventory-ng-automation.timer", self.installer)
        self.assertIn("OnCalendar=minutely", self.installer)

    def test_updater_order_pin_migrate_probe_and_rollback(self) -> None:
        # ProxmoxVE keeps update_script in the ct launcher; the guest
        # install script only creates the container service.
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertIn('local version="3.1.0"', update)
        self.assertIn(
            'tap_pkg_update ocs-inventory-ng "$version" "${TAP_ARCH:-linux-x86_64}"',
            update,
        )
        self.assertIn("tap_pkg_rollback ocs-inventory-ng", self.ct)
        self.assertIn("ocs_inventory_ng_run_migrate", self.ct)
        self.assertIn("ocs_inventory_ng_run_migrate", self.installer)
        self.assertIn("/api-check/", self.ct)
        self.assertIn("/api-check/", self.installer)
        self.assertIn("ocs_inventory_ng_rollback_and_probe", self.ct)
        self.assertIn("ocs_inventory_ng_rollback_and_probe", self.installer)
        # Download/verify (tap_pkg_update) precedes the first stop/restart,
        # then migrations, then restart and the bounded health probe.
        self.assertLess(
            update.index("tap_pkg_update ocs-inventory-ng"),
            update.index("systemctl stop ocs-inventory-ng"),
        )
        self.assertLess(
            update.index("systemctl stop ocs-inventory-ng"),
            update.index("ocs_inventory_ng_run_migrate"),
        )
        self.assertLess(
            update.index("ocs_inventory_ng_run_migrate"),
            update.index("systemctl restart ocs-inventory-ng"),
        )
        # Rollback only when current actually changed on failure.
        self.assertIn("current_before=", update)
        self.assertIn("current_after=", update)
        self.assertIn('if [[ "$current_after" != "$current_before" ]]; then', update)
        self.assertIn("ocs_inventory_ng_wait_for_health", update)
        self.assertNotIn("prisma", self.installer)
        self.assertNotIn("node -v", self.installer)

    def test_env_file_permissions_preservation_and_admin_password(self) -> None:
        self.assertIn(
            'OCS_INVENTORY_NG_ENV_FILE="/opt/ocs-inventory-ng/ocs-inventory-ng.env"',
            self.installer,
        )
        self.assertIn(
            'OCS_INVENTORY_NG_CREDS_FILE="/root/ocs-inventory-ng-credentials.txt"',
            self.installer,
        )
        self.assertIn(
            'OCS_INVENTORY_NG_VAR_DIR="/opt/ocs-inventory-ng/var"', self.installer
        )
        self.assertIn('if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            "Existing ${OCS_INVENTORY_NG_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        self.assertIn('chmod 600 "$OCS_INVENTORY_NG_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$OCS_INVENTORY_NG_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("FIELD_ENCRYPTION_KEY=%s", self.installer)
        self.assertIn("SECRET_KEY=%s", self.installer)
        self.assertIn("OCS_ADMIN_PASSWORD=%s", self.installer)
        self.assertIn("setup_postgresql_db", self.installer)
        self.assertIn("motd_ssh", self.installer)
        self.assertIn("cleanup_lxc", self.installer)
        # Never echo/print generated secrets to the terminal.
        for secret in (
            "ocs_db_password",
            "ocs_secret_key",
            "ocs_field_encryption_key",
            "ocs_admin_password",
        ):
            self.assertNotRegex(
                self.installer, rf"msg_(info|ok|warn|error)[^\n]*\$\{{?{secret}\b"
            )
            self.assertNotRegex(self.installer, rf"echo[^\n]*\$\{{?{secret}\b")
        # Default admin/admin is replaced through the launcher env, never argv.
        self.assertIn(
            'u.set_password(os.environ["OCS_ADMIN_PASSWORD"])', self.installer
        )
        self.assertNotIn('set_password("admin")', self.installer)
        # Heredoc delimiters at column 0 for embedded systemd units.
        for delimiter in ("EOF",):
            for line in self.installer.splitlines():
                if line.strip() == delimiter and not line.startswith(delimiter):
                    self.fail(
                        f"heredoc delimiter {delimiter} not at column 0: {line!r}"
                    )

    # --- behavioral: host/port validation ------------------------------

    def test_host_and_port_validation(self) -> None:
        host_fn = _extract_function(self.installer, "ocs_inventory_ng_host_valid")
        port_fn = _extract_function(self.installer, "ocs_inventory_ng_port_valid")
        valid_hosts = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "::1",
            "192.168.31.10",
        ]
        invalid_hosts = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = (
            host_fn
            + '\nwhile IFS= read -r h; do if ocs_inventory_ng_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid_hosts + invalid_hosts) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid_hosts:
            self.assertIn(f"OK {host}", lines)
        for host in invalid_hosts:
            self.assertIn(f"BAD {host}", lines)

        checker = (
            "msg_error() { printf 'ERR %s\\n' \"$*\"; }\n"
            + port_fn
            + '\nwhile IFS= read -r p; do if ocs_inventory_ng_port_valid PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi; done\n'
        )
        proc = subprocess.run(
            ["bash", "-c", checker],
            input="\n".join(
                ["1", "18120", "65535", "0", "65536", "abc", "-1", "", "80x"]
            )
            + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = proc.stdout
        for p in ("1", "18120", "65535"):
            self.assertIn(f"OK {p}", out)
        for p in ("0", "65536", "abc", "-1", "", "80x"):
            self.assertIn(f"BAD {p}", out)

    # --- behavioral: env parsing + fallback ---------------------------

    def test_env_host_port_parsing_and_fallback(self) -> None:
        for source, host_fn, port_fn in (
            (self.ct, "ocs_inventory_ng_config_host", "ocs_inventory_ng_config_port"),
            (self.installer, "ocs_inventory_ng_env_host", "ocs_inventory_ng_env_port"),
        ):
            with self.subTest(source=host_fn):
                helpers = "\n".join(
                    _extract_function(source, n)
                    for n in ("ocs_inventory_ng_env_value", host_fn, port_fn)
                )
                with tempfile.TemporaryDirectory() as tmp:
                    envfile = Path(tmp) / "ocs.env"
                    envfile.write_text(
                        "OCS_INVENTORY_NG_HOST=0.0.0.0\nOCS_INVENTORY_NG_PORT=18099\n"
                    )
                    script = (
                        'OCS_INVENTORY_NG_HOST="127.0.0.1"\n'
                        'OCS_INVENTORY_NG_PORT="18120"\n'
                        f'OCS_INVENTORY_NG_ENV_FILE="{envfile}"\n'
                        + helpers
                        + '\nprintf "%s %s\\n" "$('
                        + host_fn
                        + ')" "$('
                        + port_fn
                        + ')"\n'
                    )
                    proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.strip(), "0.0.0.0 18099")

                # Missing/malformed values fall back to loopback and 18120.
                with tempfile.TemporaryDirectory() as tmp:
                    envfile = Path(tmp) / "ocs.env"
                    envfile.write_text(
                        "OCS_INVENTORY_NG_HOST=bad host!\nOCS_INVENTORY_NG_PORT=99999\n"
                    )
                    script = (
                        'OCS_INVENTORY_NG_HOST="127.0.0.1"\n'
                        'OCS_INVENTORY_NG_PORT="18120"\n'
                        f'OCS_INVENTORY_NG_ENV_FILE="{envfile}"\n'
                        + helpers
                        + '\nprintf "%s %s\\n" "$('
                        + host_fn
                        + ')" "$('
                        + port_fn
                        + ')"\n'
                    )
                    proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.strip(), "127.0.0.1 18120")

    def test_probe_host_normalizes_wildcard_and_loopback(self) -> None:
        for source, fn in (
            (self.installer, "ocs_inventory_ng_probe_host"),
            (self.ct, "ocs_inventory_ng_probe_host"),
        ):
            helper = _extract_function(source, fn)
            script = (
                helper
                + "\nfor h in 0.0.0.0 127.0.0.1 localhost 192.168.31.10 ::1; do "
                + 'printf "%s=%s\\n" "$h" "$(ocs_inventory_ng_probe_host "$h")"; done\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("0.0.0.0=127.0.0.1", proc.stdout)
            self.assertIn("127.0.0.1=127.0.0.1", proc.stdout)
            self.assertIn("localhost=127.0.0.1", proc.stdout)
            self.assertIn("192.168.31.10=192.168.31.10", proc.stdout)
            self.assertIn("::1=[::1]", proc.stdout)

    # --- behavioral: health probe -------------------------------------

    def test_health_probe_requires_200_and_body_token(self) -> None:
        for source in (self.installer, self.ct):
            helper = _extract_function(source, "ocs_inventory_ng_health_once")
            cases = (
                ('{"message":"API is online!"}', "200", 0),
                ('{"message":"API is online!"}', "500", 1),
                ('{"message":"maintenance"}', "200", 1),
            )
            for body, code, expected in cases:
                script = (
                    "curl() { printf '%s\\n%s' "
                    + "'"
                    + body
                    + "' "
                    + "'"
                    + code
                    + "'; }\n"
                    + helper
                    + '\nif ocs_inventory_ng_health_once "http://127.0.0.1:18120/api-check/"; then exit 0; else exit 1; fi\n'
                )
                proc = self.run_bash(script)
                self.assertEqual(
                    proc.returncode,
                    expected,
                    f"body={body} code={code} stderr={proc.stderr}",
                )
            # Request is scheme-restricted and bounded.
            self.assertIn("--proto '=http'", helper)
            self.assertIn("--max-time 5", helper)
            self.assertIn("--connect-timeout 2", helper)

    def test_wait_for_health_is_bounded_and_hits_api_check(self) -> None:
        for source in (self.installer, self.ct):
            text = source
            self.assertIn("deadline=$((SECONDS + 180))", text)
            self.assertIn("/api-check/", text)
            self.assertIn("sleep 3", text)

    # --- metadata ------------------------------------------------------

    def test_metadata_matches_script_and_contract(self) -> None:
        meta = self.meta
        self.assertEqual(meta["slug"], "ocs-inventory-ng")
        self.assertEqual(meta["type"], "ct")
        self.assertTrue(meta["updateable"])
        self.assertFalse(meta["privileged"])
        self.assertEqual(meta["interface_port"], 18120)
        self.assertEqual(
            meta["config_path"], "/opt/ocs-inventory-ng/ocs-inventory-ng.env"
        )
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertIn("documentation.ocsinventory-ng.org", meta["documentation"])
        self.assertIn("ocsinventory-ng.org", meta["website"])
        methods = meta["install_methods"]
        self.assertEqual(methods[0]["script"], "ct/ocs-inventory-ng.sh")
        res = methods[0]["resources"]
        self.assertEqual(res["cpu"], 2)
        self.assertEqual(res["ram"], 2048)
        self.assertEqual(res["hdd"], 16)
        self.assertEqual(res["os"], "Debian")
        self.assertEqual(res["version"], "13")
        self.assertIsNone(meta["default_credentials"]["username"])
        self.assertIsNone(meta["default_credentials"]["password"])
        note_text = "\n".join(n["text"] for n in meta["notes"])
        for needle in (
            "admin",
            "FIELD_ENCRYPTION_KEY",
            "mode 0600",
            "127.0.0.1:18120",
            "TLS reverse proxy",
            "3.1.0",
            "GPL-3.0-only",
            "ocs-inventory-ng-automation.timer",
        ):
            self.assertIn(needle, note_text)
        # No scheme-less host:port literal in JSON notes/description (S5332 parity).
        self.assertNotIn("http://example.com", meta["description"])


if __name__ == "__main__":
    unittest.main()
