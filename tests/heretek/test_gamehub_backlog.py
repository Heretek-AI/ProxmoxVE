#!/usr/bin/env python3
"""Regression tests for the GameHub Backlog LXC installer (issue #324).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install gamehub-backlog`` with an exact version pin
    (0.1.0.20260224-git196a9b8083a3) and the per-package release base,
    failing closed until the artifact is published,
  * PostgreSQL 16 and Node 24 are provisioned through the core helpers
    with a generated ``gamehub`` database/user password stored only in
    mode-0600 files and never printed; an existing env file is
    preserved, never regenerated over,
  * the editable env file lives outside the versioned tap keg, seeds
    placeholders for the required sign-in provider and IGDB data, and
    the keg-local Prisma CLI runs migrate deploy at install and update,
  * install and update gate on a bounded root probe and the update
    rolls back when migration, restart, or probe fails after a swap,
  * host/port validation accepts only loopback/wildcard/IPv4 addresses
    and all-digit ports.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "gamehub-backlog-install.sh"
CT = REPO_ROOT / "ct" / "gamehub-backlog.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "gamehub-backlog.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose body contains a column-0 ``}`` intact.
    """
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


class GameHubBacklogInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port / URL validators --------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "gamehub_backlog_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if gamehub_backlog_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "gamehub_backlog_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\"; }\n"
            + fn
            + "\nfor p in 1 18048 65535 abc 0 65536 ''; do\n"
            '  if gamehub_backlog_port_valid GAMEHUB_BACKLOG_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for port in ("1", "18048", "65535"):
            self.assertIn(f"OK {port}", proc.stdout.splitlines())
        for port in ("", "0", "65536", "abc"):
            self.assertIn(f"BAD {port}", proc.stdout.splitlines())

    def test_url_validation_rejects_paths_and_scheme_free(self) -> None:
        self.assertIn(
            r"^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?", self.installer
        )
        self.assertIn("no path or trailing slash", self.installer)
        self.assertIn(
            'GAMEHUB_BACKLOG_URL="http://127.0.0.1:${GAMEHUB_BACKLOG_PORT}"',
            self.installer,
        )

    # --- behavioral: env parsing + probe host ------------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "gamehub_backlog_env_value",
                "gamehub_backlog_env_host",
                "gamehub_backlog_env_port",
                "gamehub_backlog_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "gamehub-backlog.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nGAMEHUB_BACKLOG_ENV_FILE="{env_file}"\n'
                + 'GAMEHUB_BACKLOG_HOST="127.0.0.1"\n'
                + 'GAMEHUB_BACKLOG_PORT="18048"\n'
                + 'printf "host=%s\\n" "$(gamehub_backlog_env_host)"\n'
                + 'printf "port=%s\\n" "$(gamehub_backlog_env_port)"\n'
                + 'printf "probe=%s\\n" "$(gamehub_backlog_probe_host "$(gamehub_backlog_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        out = self._run_env_helpers(self.installer, "HOSTNAME=127.0.0.1\nPORT=18048\n")
        self.assertEqual(
            out, {"host": "127.0.0.1", "port": "18048", "probe": "127.0.0.1"}
        )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(self.installer, "HOSTNAME=0.0.0.0\nPORT=18048\n")
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_env_helpers(
            self.installer, "HOSTNAME=192.168.31.10\nPORT=18100\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["port"], "18100")
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "PORT=abc\n",
            "PORT=99999\n",
            "PORT=0\n",
            "HOSTNAME=bad host\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18048")
                self.assertEqual(out["host"], "127.0.0.1")

    def test_ct_env_helpers_parse_seeded_env(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, name)
            for name in (
                "gamehub_backlog_env_value",
                "gamehub_backlog_config_host",
                "gamehub_backlog_config_port",
                "gamehub_backlog_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "gamehub-backlog.env"
            env_file.write_text("HOSTNAME=127.0.0.1\nPORT=18048\n")
            script = (
                helpers
                + f'\nGAMEHUB_BACKLOG_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(gamehub_backlog_config_host)"\n'
                + 'printf "port=%s\\n" "$(gamehub_backlog_config_port)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("host=127.0.0.1", result.stdout)
        self.assertIn("port=18048", result.stdout)

    # --- behavioral: bounded health probe ----------------------------

    def test_health_once_accepts_2xx_and_3xx_rejects_others(self) -> None:
        fn = _extract_function(self.installer, "gamehub_backlog_health_once")
        for code, expected in (
            ("200", 0),
            ("204", 0),
            ("302", 0),
            ("401", 1),
            ("500", 1),
            ("", 1),
        ):
            with self.subTest(code=code):
                script = (
                    "curl() { printf '%s' "
                    + repr(code)
                    + "; }\n"
                    + fn
                    + "\nif gamehub_backlog_health_once 'http://127.0.0.1:18048/'; then echo OK; else echo BAD; fi\n"
                )
                result = self.run_bash(script)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    result.stdout.strip(), "OK" if expected == 0 else "BAD"
                )

    def test_probe_is_bounded_and_uses_loopback_for_wildcard(self) -> None:
        for name, source, host_fn in (
            ("install", self.installer, "gamehub_backlog_env_host"),
            ("ct", self.ct, "gamehub_backlog_config_host"),
        ):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "gamehub_backlog_env_value",
                    host_fn,
                    host_fn.replace("_host", "_port"),
                    "gamehub_backlog_probe_host",
                    "gamehub_backlog_health_once",
                    "gamehub_backlog_wait_for_health",
                )
            )
            with self.subTest(source=name):
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "gamehub-backlog.env"
                    env_file.write_text("HOSTNAME=0.0.0.0\nPORT=18048\n")
                    args_file = Path(tmp) / "curl_args"
                    script = (
                        "GAMEHUB_BACKLOG_HOST=127.0.0.1\nGAMEHUB_BACKLOG_PORT=18048\n"
                        + helpers
                        + f'\nGAMEHUB_BACKLOG_ENV_FILE="{env_file}"\n'
                        + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "200"; }}\n'
                        + "gamehub_backlog_wait_for_health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    args = args_file.read_text().splitlines()
                self.assertIn("http://127.0.0.1:18048/", args)
                self.assertIn("--max-time", args)
                self.assertIn("--proto", args)

    # --- behavioral: env seeding + preservation ----------------------

    def _seed_script(self, env_file: Path, creds_file: Path) -> str:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "gamehub_backlog_env_value",
                "gamehub_backlog_seed_env",
                "gamehub_backlog_write_creds",
            )
        )
        return (
            "msg_info() { :; }\nmsg_ok() { :; }\nmsg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            "setup_postgresql_db() {\n"
            "  printf 'PG_DB_NAME=%s PG_DB_USER=%s PG_DB_PASS_SET=%s CREDS=%s\\n' \\\n"
            '    "$PG_DB_NAME" "$PG_DB_USER" "${PG_DB_PASS:+yes}" "$PG_DB_CREDS_FILE" \\\n'
            '    >> "$PG_CALL_LOG"\n'
            "  printf 'gamehub-db-password\\n' >> \"$PG_DB_CREDS_FILE\"\n"
            "}\n"
            "openssl() {\n"
            '  case "$*" in\n'
            "    *-base64*) printf 'fakeauthsecret123=\\n' ;;\n"
            "    *hex*) printf 'fakehexsecret123\\n' ;;\n"
            "    *) printf 'fakerandom\\n' ;;\n"
            "  esac\n"
            "}\n"
            + helpers
            + f'\nGAMEHUB_BACKLOG_ENV_FILE="{env_file}"\n'
            + f'GAMEHUB_BACKLOG_CREDS_FILE="{creds_file}"\n'
            + 'GAMEHUB_BACKLOG_HOST="127.0.0.1"\n'
            + 'GAMEHUB_BACKLOG_PORT="18048"\n'
            + 'GAMEHUB_BACKLOG_URL="http://127.0.0.1:18048"\n'
            + "gamehub_backlog_seed_env\n"
            + "gamehub_backlog_write_creds\n"
        )

    def test_seed_env_generates_secrets_placeholders_and_mode600(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "gamehub-backlog.env"
            creds_file = Path(tmp) / "gamehub-backlog-credentials.txt"
            pg_log = Path(tmp) / "pg.log"
            script = f'PG_CALL_LOG="{pg_log}"\n' + self._seed_script(
                env_file, creds_file
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text()
            self.assertEqual(stat.S_IMODE(os.stat(env_file).st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(os.stat(creds_file).st_mode), 0o600)
            self.assertIn(
                "DATABASE_URL=postgresql://gamehub:fakehexsecret123@127.0.0.1:5432/gamehub?schema=public",
                content,
            )
            self.assertIn("AUTH_SECRET=fakeauthsecret123=", content)
            self.assertIn("AUTH_SALT=fakehexsecret123", content)
            self.assertIn("NEXTAUTH_URL=http://127.0.0.1:18048", content)
            self.assertIn(
                "NEXTAUTH_STEAM_SECRET=replace-with-steam-provider-secret", content
            )
            self.assertIn("IGDB_CLIENT=replace-with-twitch-client-id", content)
            self.assertIn(
                "IGDB_CLIENT_SECRET=replace-with-twitch-client-secret", content
            )
            self.assertIn("IGDB_API_URL=https://api.igdb.com/", content)
            self.assertIn("HOSTNAME=127.0.0.1", content)
            self.assertIn("PORT=18048", content)
            self.assertIn("NODE_ENV=production", content)
            self.assertIn(
                "PG_DB_NAME=gamehub PG_DB_USER=gamehub PG_DB_PASS_SET=yes CREDS=",
                pg_log.read_text(),
            )
            creds = creds_file.read_text()
            self.assertIn("AUTH_SECRET=fakeauthsecret123=", creds)
            self.assertIn("gamehub-db-password", creds)
            # Secrets must never appear on stdout/stderr.
            self.assertNotIn("fakeauthsecret123", result.stdout + result.stderr)
            self.assertNotIn("fakehexsecret123", result.stdout + result.stderr)

    def test_seed_env_preserves_existing_file_and_never_regenerates(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "gamehub-backlog.env"
            creds_file = Path(tmp) / "gamehub-backlog-credentials.txt"
            pg_log = Path(tmp) / "pg.log"
            script = f'PG_CALL_LOG="{pg_log}"\n' + self._seed_script(
                env_file, creds_file
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            env_file.write_text(env_file.read_text() + "OPERATOR_SENTINEL=keep-me\n")
            before = env_file.read_text()
            second = self.run_bash(script)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(env_file.read_text(), before)
            self.assertIn("OPERATOR_SENTINEL=keep-me", env_file.read_text())
            # setup_postgresql_db ran only on the first (empty) seed.
            self.assertEqual(pg_log.read_text().count("PG_DB_NAME="), 1)
            # Credentials block was not duplicated on the second pass.
            self.assertEqual(creds_file.read_text().count("AUTH_SECRET="), 1)

    def test_no_generated_secret_printed_in_messages(self) -> None:
        secret_vars = (
            "db_password",
            "auth_secret",
            "auth_salt",
            "PG_DB_PASS",
            "ops_auth_secret",
            "ops_database_url",
            "database_url",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="gamehub-backlog"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_gamehub_backlog_host=", self.ct)
        self.assertIn("export var_gamehub_backlog_port=", self.ct)
        self.assertIn("export var_gamehub_backlog_url=", self.ct)
        self.assertIn('APP="GameHub Backlog"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        pin = "0.1.0.20260224-git196a9b8083a3"
        self.assertIn(
            f'GAMEHUB_BACKLOG_VERSION="${{GAMEHUB_BACKLOG_VERSION:-{pin}}}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install gamehub-backlog "$GAMEHUB_BACKLOG_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("gamehub-backlog-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("--proto '=https'", self.installer)
        self.assertIn("--proto-redir '=https'", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=gamehub-backlog", self.installer)
        # "latest" is rejected so the exact pin cannot be bypassed.
        self.assertIn('if [[ "$GAMEHUB_BACKLOG_VERSION" == "latest"', self.installer)

    def test_ct_update_uses_pin_and_per_package_latest_base(self) -> None:
        pin = "0.1.0.20260224-git196a9b8083a3"
        self.assertIn(f'GAMEHUB_BACKLOG_PIN_VERSION="{pin}"', self.ct)
        self.assertIn("gamehub-backlog-latest", self.ct)
        self.assertIn(
            'tap_pkg_update gamehub-backlog "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback gamehub-backlog", self.ct)
        self.assertGreaterEqual(self.ct.count("gamehub_backlog_wait_for_health"), 1)

    def test_postgresql16_node24_and_launcher_relocation_check(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="gamehub"', self.installer)
        self.assertIn('PG_DB_USER="gamehub"', self.installer)
        self.assertIn('PG_DB_PASS="$db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$GAMEHUB_BACKLOG_CREDS_FILE"', self.installer)
        self.assertIn("/root/gamehub-backlog-credentials.txt", self.installer)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('"$node_major" != "24"', self.installer)
        self.assertIn("GAMEHUB_BACKLOG_NODE", self.installer)
        self.assertIn("not relocated for this host yet", self.installer)
        self.assertIn(
            "ln -sf /opt/gamehub-backlog/current/bin/gamehub-backlog /usr/local/bin/gamehub-backlog",
            self.installer,
        )

    def test_env_and_migrate_paths_stable_outside_keg(self) -> None:
        self.assertIn(
            'GAMEHUB_BACKLOG_ENV_FILE="/opt/gamehub-backlog/gamehub-backlog.env"',
            self.installer,
        )
        self.assertIn(
            'GAMEHUB_BACKLOG_ENV_FILE="/opt/gamehub-backlog/gamehub-backlog.env"',
            self.ct,
        )
        schema_glob = (
            "/opt/gamehub-backlog/current/share/gamehub-backlog/prisma/schema.prisma"
        )
        prisma_glob = "/opt/gamehub-backlog/current/libexec/app/node_modules/prisma/build/index.js"
        self.assertIn(schema_glob, self.installer)
        self.assertIn(prisma_glob, self.installer)
        self.assertIn(schema_glob, self.ct)
        self.assertIn(prisma_glob, self.ct)
        self.assertIn("migrate deploy", self.installer)
        self.assertIn("migrate deploy", self.ct)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${GAMEHUB_BACKLOG_ENV_FILE}", self.installer)
        self.assertIn(
            "Environment=GAMEHUB_BACKLOG_ENV_FILE=${GAMEHUB_BACKLOG_ENV_FILE}",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/gamehub-backlog", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q gamehub-backlog", self.installer)
        self.assertIn("/etc/systemd/system/gamehub-backlog.service", self.installer)

    def test_update_rolls_back_then_probes(self) -> None:
        self.assertIn("gamehub_backlog_rollback_and_probe", self.ct)
        self.assertIn("tap_pkg_rollback gamehub-backlog", self.ct)
        self.assertIn("gamehub_backlog_wait_for_health", self.ct)
        self.assertIn("gamehub_backlog_run_migrate", self.ct)
        self.assertIn(
            "prisma migrate deploy failed on the updated package; rolling back", self.ct
        )
        self.assertIn(
            "did not pass the / probe on the updated package; rolling back", self.ct
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "gamehub-backlog")
        self.assertEqual(self.meta["name"], "GameHub Backlog")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18048)
        self.assertEqual(
            self.meta["config_path"], "/opt/gamehub-backlog/gamehub-backlog.env"
        )
        self.assertEqual(self.meta["categories"], [24])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/gamehub-backlog.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 12)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("no default application credentials", notes.lower())
        self.assertIn("AUTH_SECRET", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("IGDB", notes)
        self.assertIn("18048", notes)
        self.assertIn("gamehub-backlog-latest", notes)
        self.assertIn("MIT", notes)
        self.assertIn("0.1.0.20260224-git196a9b8083a3", self.meta["description"])
        self.assertIn("PostgreSQL 16", self.meta["description"])


if __name__ == "__main__":
    unittest.main()
