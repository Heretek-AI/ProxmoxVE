#!/usr/bin/env python3
"""Regression tests for the PG Back Web LXC installer (issue #595).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned to
    pgbackweb, and the optional bind overrides are exported for the guest
    install,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install pgbackweb with an exact 0.6.2 default pin and the
    per-package pgbackweb-latest release base, failing closed when the
    artifact is missing; updates use tap_pkg_update with the same pin,
    never resolve latest, and preserve/roll back current conditionally,
  * PostgreSQL 18 is provisioned through the core helpers (database and
    user pgbackweb, matching upstream's compose postgres:18), the
    generated password and PBW_ENCRYPTION_KEY are written only into
    mode-0600 files and never printed, and an existing env file is
    preserved without regenerating secrets,
  * host validation accepts only IPv4 literals (upstream rejects host
    names and IPv6), port validation is range checked, and env-file
    parsing falls back safely for malformed host/port/path-prefix values,
  * goose (pinned pressly/goose release, checksum verified) applies the
    keg migrations under share/pgbackweb/migrations without sourcing the
    unquoted env file or putting the connection string in argv,
  * the fixed /backups directory is linked to a stable writable directory
    while existing directories or symlinks are preserved,
  * install and update gate on a bounded GET /api/v1/health probe and the
    update rolls back (and probes) when migration, restart, or probe
    fails after a swap.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "pgbackweb-install.sh"
CT = REPO_ROOT / "ct" / "pgbackweb.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "pgbackweb.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
    """
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


def _extract_update_script(text: str) -> str:
    return _extract_function(text, "update_script")


class PgBackWebInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta_text = META.read_text()
        cls.meta = json.loads(cls.meta_text)

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host / port validators --------------------------

    def _validator_results(
        self, source: str, function: str, values: list[str]
    ) -> list[str]:
        fn = _extract_function(source, function)
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            f'  if {function} "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(values) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.splitlines()

    def test_host_validation_accepts_only_ipv4_literals(self) -> None:
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "192.168.31.10",
            "10.0.0.255",
            "255.255.255.255",
        ]
        invalid = [
            "localhost",
            "::1",
            "999.0.0.1",
            "10.0.0.256",
            "127.0.0.1/32",
            "127.0.0.1:18015",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                lines = self._validator_results(
                    source, "pgbackweb_host_valid", valid + invalid
                )
                for host in valid:
                    self.assertIn(f"OK {host}", lines)
                for host in invalid:
                    self.assertIn(f"BAD {host}", lines)

    def test_port_validation_is_range_checked(self) -> None:
        values = ["1", "18015", "65535", "0", "65536", "abc", "", "-1", "18015x"]
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                lines = self._validator_results(source, "pgbackweb_port_valid", values)
                for good in ("1", "18015", "65535"):
                    self.assertIn(f"OK {good}", lines)
                for bad in ("0", "65536", "abc", "", "-1", "18015x"):
                    self.assertIn(f"BAD {bad}", lines)

    # --- behavioral: env parsing + probe URL (installer & ct) --------

    def _run_env_helpers(
        self, source: str, env_content: str, extra_env: str = ""
    ) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "pgbackweb_host_valid",
                "pgbackweb_port_valid",
                "pgbackweb_env_value",
                "pgbackweb_env_host",
                "pgbackweb_env_port",
                "pgbackweb_env_path_prefix",
                "pgbackweb_probe_host",
                "pgbackweb_probe_url",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "pgbackweb.env"
            env_file.write_text(env_content)
            script = (
                "unset PGBACKWEB_HOST PGBACKWEB_PORT\n"
                + extra_env
                + "\n"
                + helpers
                + f'\nPGBACKWEB_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(pgbackweb_env_host)"\n'
                + 'printf "port=%s\\n" "$(pgbackweb_env_port)"\n'
                + 'printf "prefix=%s\\n" "$(pgbackweb_env_path_prefix)"\n'
                + 'printf "probe_host=%s\\n" "$(pgbackweb_probe_host "$(pgbackweb_env_host)")"\n'
                + 'printf "probe_url=%s\\n" "$(pgbackweb_probe_url)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults_and_prefix(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PBW_LISTEN_HOST=127.0.0.1\n"
                    "PBW_LISTEN_PORT=18015\n"
                    "PBW_PATH_PREFIX=/pgbackweb\n",
                )
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18015")
                self.assertEqual(out["prefix"], "/pgbackweb")
                self.assertEqual(
                    out["probe_url"],
                    "http://127.0.0.1:18015/pgbackweb/api/v1/health",
                )

    def test_env_parse_quoted_values_whitespace_and_comments(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "# PBW_LISTEN_HOST=10.0.0.9\n"
                    "; PBW_LISTEN_PORT=1\n"
                    '  PBW_LISTEN_HOST = "127.0.0.2"  \n'
                    "PBW_LISTEN_PORT='18443'\n"
                    'PBW_PATH_PREFIX="/pgbackweb"\n'
                    "\n",
                )
                self.assertEqual(out["host"], "127.0.0.2")
                self.assertEqual(out["port"], "18443")
                self.assertEqual(out["prefix"], "/pgbackweb")
                self.assertEqual(out["probe_host"], "127.0.0.2")
                self.assertEqual(
                    out["probe_url"],
                    "http://127.0.0.2:18443/pgbackweb/api/v1/health",
                )

    def test_env_value_parses_without_shell_execution(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            fn = _extract_function(source, "pgbackweb_env_value")
            with tempfile.TemporaryDirectory() as tmp:
                env_file = Path(tmp) / "pgbackweb.env"
                marker = Path(tmp) / "executed"
                env_file.write_text(
                    'PBW_TEST="$(touch ' + str(marker) + ')"\n'
                    'PBW_ESC="a\\\"b\\\\c"\n'
                    "PBW_SINGLE='literal $HOME \\n'\n"
                )
                script = (
                    "unset PGBACKWEB_HOST PGBACKWEB_PORT\n"
                    + fn
                    + f'\nPGBACKWEB_ENV_FILE="{env_file}"\n'
                    + 'printf "test=%s\\n" "$(pgbackweb_env_value PBW_TEST)"\n'
                    + 'printf "esc=%s\\n" "$(pgbackweb_env_value PBW_ESC)"\n'
                    + 'printf "single=%s\\n" "$(pgbackweb_env_value PBW_SINGLE)"\n'
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertFalse(marker.exists(), "env parser executed shell syntax")
                values = dict(
                    line.split("=", 1)
                    for line in proc.stdout.splitlines()
                    if "=" in line
                )
                self.assertEqual(values["test"], "$(touch " + str(marker) + ")")
                self.assertEqual(values["esc"], 'a"b\\c')
                self.assertEqual(values["single"], "literal $HOME \\n")

    def test_path_prefix_preserves_plus(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PBW_LISTEN_HOST=127.0.0.1\n"
                    "PBW_LISTEN_PORT=18015\n"
                    "PBW_PATH_PREFIX=/pg+backup\n",
                )
                self.assertEqual(out["prefix"], "/pg+backup")
                self.assertEqual(
                    out["probe_url"],
                    "http://127.0.0.1:18015/pg+backup/api/v1/health",
                )

    def test_probe_preserves_specific_loopback_address(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PBW_LISTEN_HOST=127.0.0.2\nPBW_LISTEN_PORT=18015\n",
                )
                self.assertEqual(out["host"], "127.0.0.2")
                self.assertEqual(out["probe_host"], "127.0.0.2")
                self.assertEqual(
                    out["probe_url"],
                    "http://127.0.0.2:18015/api/v1/health",
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name, bind="wildcard"):
                out = self._run_env_helpers(
                    source,
                    "PBW_LISTEN_HOST=0.0.0.0\nPBW_LISTEN_PORT=18443\n",
                )
                self.assertEqual(out["probe_host"], "127.0.0.1")
                self.assertEqual(out["port"], "18443")
                self.assertEqual(
                    out["probe_url"], "http://127.0.0.1:18443/api/v1/health"
                )
            with self.subTest(source=name, bind="lan"):
                out = self._run_env_helpers(
                    source,
                    "PBW_LISTEN_HOST=192.168.31.10\nPBW_LISTEN_PORT=18015\n",
                )
                self.assertEqual(out["probe_host"], "192.168.31.10")
                self.assertEqual(out["probe_url"], "192.168.31.10:18015/api/v1/health")
                self.assertNotIn("http://", out["probe_url"])

    def test_env_parse_malformed_falls_back(self) -> None:
        cases = (
            "PBW_LISTEN_HOST=localhost\nPBW_LISTEN_PORT=99999\n",
            "PBW_LISTEN_HOST=999.0.0.1\nPBW_LISTEN_PORT=abc\n",
            "PBW_LISTEN_HOST=::1\nPBW_LISTEN_PORT=0\n",
            "",
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in cases:
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["port"], "18015")
                    self.assertEqual(
                        out["probe_url"],
                        "http://127.0.0.1:18015/api/v1/health",
                    )

    def test_env_parse_install_fallback_uses_validated_override(self) -> None:
        out = self._run_env_helpers(
            self.installer,
            "PBW_LISTEN_HOST=localhost\nPBW_LISTEN_PORT=abc\n",
            extra_env="PGBACKWEB_HOST=0.0.0.0\nPGBACKWEB_PORT=18443\n",
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "18443")
        self.assertEqual(out["probe_host"], "127.0.0.1")
        self.assertEqual(out["probe_url"], "http://127.0.0.1:18443/api/v1/health")

    def test_malformed_path_prefix_falls_back_to_empty(self) -> None:
        for prefix in (
            "relative",
            "/trailing/",
            "/bad prefix",
            "/foo/../bar",
            "/semi;colon",
            "//double",
        ):
            with self.subTest(prefix=prefix):
                out = self._run_env_helpers(
                    self.installer,
                    f"PBW_LISTEN_HOST=127.0.0.1\nPBW_LISTEN_PORT=18015\nPBW_PATH_PREFIX={prefix}\n",
                )
                self.assertEqual(out["prefix"], "")
                self.assertEqual(
                    out["probe_url"], "http://127.0.0.1:18015/api/v1/health"
                )

    # --- behavioral: health probe ------------------------------------

    def test_health_once_checks_status_and_body(self) -> None:
        fn = _extract_function(self.installer, "pgbackweb_health_once")
        cases = (
            ('{"server_healthy":true}', "200", True),
            ('{"server_healthy":false}', "200", False),
            ('{"server_healthy":true}', "500", False),
            ('{"other":true}', "200", False),
            ('{"server_healthy":true}', "000", False),
        )
        for body, code, expected in cases:
            with self.subTest(body=body, code=code):
                script = (
                    fn
                    + "\n"
                    + f"curl() {{ printf '%s\\n%s' {shlex.quote(body)} {shlex.quote(code)}; }}\n"
                    + 'pgbackweb_health_once "http://127.0.0.1:18015/api/v1/health"\n'
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode == 0, expected, proc.stderr)

    def test_wait_for_health_probes_expected_url_and_is_bounded(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "pgbackweb_host_valid",
                "pgbackweb_port_valid",
                "pgbackweb_env_value",
                "pgbackweb_env_host",
                "pgbackweb_env_port",
                "pgbackweb_env_path_prefix",
                "pgbackweb_probe_host",
                "pgbackweb_probe_url",
                "pgbackweb_health_once",
                "pgbackweb_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "pgbackweb.env"
            env_file.write_text("PBW_LISTEN_HOST=127.0.0.1\nPBW_LISTEN_PORT=18015\n")
            args_file = Path(tmp) / "curl_args"
            script = (
                "unset PGBACKWEB_HOST PGBACKWEB_PORT\n"
                + helpers
                + f'\nPGBACKWEB_ENV_FILE="{env_file}"\n'
                + f'curl_args_file="{args_file}"\n'
                + "curl() { printf '%s\\n' \"$@\" >> \"$curl_args_file\"; printf '%s\\n%s' '{\"server_healthy\":true}' '200'; }\n"
                + "pgbackweb_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text()
        self.assertIn("http://127.0.0.1:18015/api/v1/health", args)
        self.assertIn("--connect-timeout", args)
        self.assertIn("--max-time", args)

        # A never-ready service exits non-zero once the 120s deadline
        # passes; stub sleep advances SECONDS so the test is instant.
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "pgbackweb.env"
            env_file.write_text("PBW_LISTEN_HOST=127.0.0.1\nPBW_LISTEN_PORT=18015\n")
            script = (
                "unset PGBACKWEB_HOST PGBACKWEB_PORT\n"
                + helpers
                + f'\nPGBACKWEB_ENV_FILE="{env_file}"\n'
                + "curl() { printf '000'; }\n"
                + "sleep() { SECONDS=$((SECONDS + 200)); }\n"
                + "pgbackweb_wait_for_health\n"
            )
            proc = self.run_bash(script)
        self.assertNotEqual(proc.returncode, 0)

    # --- behavioral: /backups linking --------------------------------

    def _run_backups_link(self, setup: str) -> tuple[subprocess.CompletedProcess, Path]:
        fn = _extract_function(self.installer, "pgbackweb_ensure_backups_link")
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, True)
        target = Path(tmp) / "var" / "pgbackweb" / "backups"
        link = Path(tmp) / "backups"
        script = (
            setup
            + f'\nPGBACKWEB_BACKUPS_DIR="{target}"\n'
            + f'PGBACKWEB_BACKUPS_LINK="{link}"\n'
            + fn
            + "\npgbackweb_ensure_backups_link\n"
        ).replace("$TMP", tmp)
        proc = self.run_bash(script)
        return proc, Path(tmp)

    def test_backups_link_created_when_missing(self) -> None:
        proc, tmp = self._run_backups_link("")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), "created")
        link = tmp / "backups"
        target = tmp / "var" / "pgbackweb" / "backups"
        self.assertTrue(link.is_symlink())
        self.assertEqual(Path(link.resolve()), target.resolve())
        self.assertTrue(target.is_dir())
        self.assertEqual(target.stat().st_mode & 0o777, 0o700)

    def test_backups_link_preserves_existing_directory(self) -> None:
        proc, tmp = self._run_backups_link(
            'mkdir -p "$TMP/backups"; echo keep > "$TMP/backups/existing.sql"\n'
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), "preserved")
        link = tmp / "backups"
        self.assertFalse(link.is_symlink())
        self.assertEqual((link / "existing.sql").read_text().strip(), "keep")

    def test_backups_link_preserves_operator_symlink(self) -> None:
        proc, tmp = self._run_backups_link(
            'mkdir -p "$TMP/custom"; ln -s "$TMP/custom" "$TMP/backups"\n'
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), "preserved")
        link = tmp / "backups"
        self.assertTrue(link.is_symlink())
        self.assertEqual(Path(link.resolve()), (tmp / "custom").resolve())

    def test_backups_link_idempotent_and_rejects_regular_file(self) -> None:
        proc, tmp = self._run_backups_link("")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        # Re-running with the link already pointing at the target reports
        # 'linked' and leaves it in place.
        fn = _extract_function(self.installer, "pgbackweb_ensure_backups_link")
        target = tmp / "var" / "pgbackweb" / "backups"
        link = tmp / "backups"
        script = (
            f'PGBACKWEB_BACKUPS_DIR="{target}"\n'
            + f'PGBACKWEB_BACKUPS_LINK="{link}"\n'
            + fn
            + "\npgbackweb_ensure_backups_link\n"
        )
        proc2 = self.run_bash(script)
        self.assertEqual(proc2.returncode, 0, proc2.stderr)
        self.assertEqual(proc2.stdout.strip(), "linked")

        tmp2 = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp2, True)
        (Path(tmp2) / "backups").write_text("not a directory")
        script2 = (
            f'PGBACKWEB_BACKUPS_DIR="{Path(tmp2) / "target"}"\n'
            + f'PGBACKWEB_BACKUPS_LINK="{Path(tmp2) / "backups"}"\n'
            + fn
            + "\npgbackweb_ensure_backups_link\n"
        )
        proc3 = self.run_bash(script2)
        self.assertNotEqual(proc3.returncode, 0)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_after_variables_and_exports_bind_vars(self) -> None:
        lines = self.ct.splitlines()
        var_idx = lines.index("variables")
        nsapp_idx = next(i for i, l in enumerate(lines) if l == 'NSAPP="pgbackweb"')
        self.assertGreater(nsapp_idx, var_idx)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('APP="PG Back Web"', self.ct)
        self.assertIn("export var_pgbackweb_host=", self.ct)
        self.assertIn("export var_pgbackweb_port=", self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)

    def test_ct_update_pins_version_and_uses_latest_release_base(self) -> None:
        update = _extract_update_script(self.ct)
        self.assertIn('local version="0.6.2"', update)
        self.assertIn(
            'tap_pkg_update pgbackweb "$version" "${TAP_ARCH:-linux-x86_64}"',
            update,
        )
        self.assertIn("pgbackweb-latest", update)
        self.assertIn("releases-shaped", update)
        self.assertNotIn("tap_pkg_update pgbackweb latest", self.ct)
        self.assertIn("current_before", update)
        self.assertIn("current_after", update)
        self.assertIn("Tap update failed before activation", update)
        # Download/verify happens before the service is stopped, and
        # migrations run on the swapped keg after the stop.
        self.assertLess(
            update.index("tap_pkg_update pgbackweb"),
            update.index("systemctl stop pgbackweb"),
        )
        self.assertLess(
            update.index("systemctl stop pgbackweb"),
            update.index("pgbackweb_run_migrate"),
        )

    def test_update_rolls_back_and_probes(self) -> None:
        update = _extract_update_script(self.ct)
        rollback = _extract_function(self.ct, "pgbackweb_rollback_and_probe")
        self.assertIn("tap_pkg_rollback pgbackweb", rollback)
        self.assertIn("ln -sf /opt/pgbackweb/current/bin/pgbackweb", rollback)
        self.assertIn("systemctl restart pgbackweb", rollback)
        self.assertIn("pgbackweb_wait_for_health", rollback)
        self.assertIn("pgbackweb_rollback_and_probe", update)
        self.assertIn("pgbackweb_wait_for_health", update)
        self.assertGreaterEqual(update.count("pgbackweb_rollback_and_probe"), 4)
        self.assertGreaterEqual(self.ct.count("pgbackweb_wait_for_health"), 3)

    def test_update_unchanged_package_restarts_without_rollback(self) -> None:
        update = _extract_update_script(self.ct)
        self.assertIn(
            'local current_before="" current_after="" package_changed=0',
            update,
        )
        self.assertIn(
            'if [[ "$current_after" != "$current_before" ]]; then\n'
            "    package_changed=1\n"
            "  fi",
            update,
        )
        self.assertGreater(
            update.index("package_changed=1"),
            update.index("tap_pkg_update pgbackweb"),
        )
        self.assertLess(
            update.index("package_changed=1"),
            update.index("systemctl stop pgbackweb"),
        )
        # One rollback on failed activation plus three conditional recovery
        # paths (migration, restart, health); unchanged packages restart and
        # probe instead of invoking tap_pkg_rollback.
        self.assertEqual(update.count("pgbackweb_rollback_and_probe"), 4)
        self.assertEqual(update.count("pgbackweb_restart_and_probe"), 3)
        self.assertEqual(update.count('if [[ "$package_changed" == "1" ]]; then'), 3)
        restart = _extract_function(self.ct, "pgbackweb_restart_and_probe")
        self.assertNotIn("tap_pkg_rollback", restart)
        self.assertIn("systemctl restart pgbackweb", restart)
        self.assertIn("pgbackweb_wait_for_health", restart)

    def test_restart_and_probe_recovers_unchanged_package(self) -> None:
        fn = _extract_function(self.ct, "pgbackweb_restart_and_probe")
        for rc, phrase in (
            ("0", "healthy again"),
            ("1", "also failed the /api/v1/health probe"),
        ):
            with self.subTest(health_rc=rc):
                script = (
                    "APP='PG Back Web'\n"
                    'msg_error() { printf "%s\\n" "$*" >&2; }\n'
                    'systemctl() { printf "systemctl %s\\n" "$*" >&2; }\n'
                    'ln() { printf "ln %s\\n" "$*" >&2; }\n'
                    f"pgbackweb_wait_for_health() {{ return {rc}; }}\n"
                    + fn
                    + "\npgbackweb_restart_and_probe\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn("systemctl restart pgbackweb", proc.stderr)
                self.assertIn(phrase, proc.stderr)
                self.assertNotIn("tap_pkg_rollback", script)

    # --- structural: installer ---------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('PGBACKWEB_VERSION="${PGBACKWEB_VERSION:-0.6.2}"', self.installer)
        self.assertIn(
            'tap_pkg_install pgbackweb "$PGBACKWEB_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("pgbackweb-latest", self.installer)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertNotIn("tap_pkg_install pgbackweb latest", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=pgbackweb", self.installer)

    def test_postgresql18_core_helpers_and_db_identity(self) -> None:
        self.assertIn('PG_VERSION="18" setup_postgresql', self.installer)
        self.assertIn(
            "/usr/share/postgresql/18/extension/${pgbackweb_ext}.control",
            self.installer,
        )
        for ext in ("uuid-ossp", "pgcrypto", "hstore"):
            self.assertIn(ext, self.installer)
        self.assertIn('PG_DB_NAME="pgbackweb"', self.installer)
        self.assertIn('PG_DB_USER="pgbackweb"', self.installer)
        self.assertIn('PG_DB_PASS="$pgbackweb_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$PGBACKWEB_CREDS_FILE"', self.installer)
        self.assertIn("/root/pgbackweb-db-credentials.txt", self.installer)
        self.assertIn("/usr/lib/postgresql/18/bin/psql", self.installer)
        self.assertIn("/usr/lib/postgresql/18/bin/pg_dump", self.installer)
        # Required runtime tools for remote restores and the tap payload.
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in ("wget", "unzip", "zstd", "curl", "openssl"):
            self.assertIn(pkg, deps)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn(
            'PGBACKWEB_ENV_FILE="/opt/pgbackweb/pgbackweb.env"', self.installer
        )
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$PGBACKWEB_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$PGBACKWEB_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn(
            "printf 'PBW_ENCRYPTION_KEY=%s\\n' \"$pgbackweb_encryption_key\"",
            self.installer,
        )
        self.assertIn(
            "printf 'PBW_POSTGRES_CONN_STRING=%s\\n' \"$pgbackweb_conn\"",
            self.installer,
        )
        self.assertIn(
            "postgresql://pgbackweb:${pgbackweb_db_password}@127.0.0.1:5432/pgbackweb?sslmode=disable",
            self.installer,
        )
        # Existing env preserved; secrets never regenerated over it. The
        # preservation branch precedes the one-time generation branch.
        self.assertIn("preserved; secrets not regenerated", self.installer)
        self.assertIn("secrets are never regenerated automatically", self.installer)
        seed_start = self.installer.index(
            'msg_info "Seeding PG Back Web service environment'
        )
        seed_block = self.installer[seed_start:]
        self.assertLess(
            seed_block.index('if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then'),
            seed_block.index("pgbackweb_db_password="),
        )
        self.assertLess(
            seed_block.index('if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then'),
            seed_block.index("pgbackweb_encryption_key="),
        )
        secret_vars = (
            "pgbackweb_db_password",
            "pgbackweb_encryption_key",
            "pgbackweb_conn",
            "PG_DB_PASS",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_env_file_is_not_sourced(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            self.assertNotIn('source "$PGBACKWEB_ENV_FILE"', text, name)
            self.assertNotIn('. "$PGBACKWEB_ENV_FILE"', text, name)
        self.assertIn("do not source the unquoted env file", self.installer.lower())

    def test_goose_install_is_pinned_and_checksum_verified(self) -> None:
        self.assertIn('PGBACKWEB_GOOSE_VERSION="3.30.2"', self.installer)
        self.assertIn("goose_linux_x86_64", self.installer)
        self.assertIn(
            "82d5818c1f33a28396822ce6bbaa18d05ee1c4591ed4b2257a2395743f2d12b5",
            self.installer,
        )
        self.assertIn("sha256sum -c --status", self.installer)
        self.assertIn("goose checksum mismatch", self.installer)
        self.assertIn('dest="/usr/local/bin/goose"', self.installer)
        self.assertNotIn("goose@latest", self.installer)
        self.assertNotIn("goose@", self.installer)
        self.assertIn(
            'if ! install -m 0755 "$tmp" "$dest"; then',
            self.installer,
        )

    def test_goose_install_propagates_install_failure(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "pgbackweb_goose_asset_name",
                "pgbackweb_goose_expected_sha256",
                "pgbackweb_install_goose",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "goose"
            helpers = helpers.replace(
                'local dest="/usr/local/bin/goose"', f'local dest="{dest}"'
            )
            script = (
                "TAP_ARCH=linux-x86_64\n"
                "CURL_HTTPS_OPTS=()\n"
                'msg_error() { printf "%s\\n" "$*" >&2; }\n'
                + helpers
                + "\n"
                + "curl() { local prev=''; for a in \"$@\"; do "
                + 'if [[ "$prev" == "-o" ]]; then printf payload > "$a"; fi; '
                + 'prev="$a"; done; }\n'
                + "sha256sum() { printf '%s  %s\\n' "
                + '"82d5818c1f33a28396822ce6bbaa18d05ee1c4591ed4b2257a2395743f2d12b5" '
                + '"$1"; }\n'
                + "install() { printf 'install-failed\\n' >&2; return 1; }\n"
                + "pgbackweb_install_goose\n"
            )
            proc = self.run_bash(script)
            self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("Failed to install goose", proc.stderr)
            self.assertNotIn("untouched", proc.stderr)
            self.assertIn("reprovision goose", proc.stderr)
            self.assertFalse(dest.exists())

    def test_migrations_use_goose_env_and_keg_dir(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            migrate = _extract_function(source, "pgbackweb_run_migrate")
            self.assertIn("/opt/pgbackweb/current/share/pgbackweb/migrations", migrate)
            self.assertIn("GOOSE_DRIVER=postgres", migrate)
            self.assertIn('GOOSE_DBSTRING="$conn"', migrate)
            self.assertIn('goose -dir "$migrations_dir" up', migrate)
            self.assertIn("PBW_POSTGRES_CONN_STRING", migrate)
            self.assertIn("command -v goose", migrate)

    def test_backups_dir_and_link_in_installer(self) -> None:
        self.assertIn('PGBACKWEB_BACKUPS_LINK="/backups"', self.installer)
        self.assertIn(
            'PGBACKWEB_BACKUPS_DIR="${PGBACKWEB_VAR_DIR}/backups"',
            self.installer,
        )
        self.assertIn('chmod 700 "$PGBACKWEB_VAR_DIR"', self.installer)
        self.assertIn("pgbackweb_ensure_backups_link", self.installer)
        self.assertIn("Existing ${PGBACKWEB_BACKUPS_LINK} preserved", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn(
            "EnvironmentFile=${PGBACKWEB_ENV_FILE}",
            self.installer,
        )
        self.assertIn(
            "Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/pgbackweb", self.installer)
        self.assertIn("WorkingDirectory=${PGBACKWEB_VAR_DIR}", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q pgbackweb", self.installer)
        self.assertIn(
            "ln -sf /opt/pgbackweb/current/bin/pgbackweb /usr/local/bin/pgbackweb",
            self.installer,
        )
        self.assertIn("/opt/pgbackweb/current/libexec/change-password", self.installer)

    # --- structural: probe + metadata --------------------------------

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/v1/health", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("pgbackweb_wait_for_health", text, name)
            self.assertIn("server_healthy", text, name)
            self.assertIn("--connect-timeout 2 --max-time 5", text, name)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", self.meta_text),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        personal_home = "/".join(("", "home", "john"))
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", self.meta_text),
        ):
            self.assertNotIn(personal_home, text, name)
            self.assertNotIn("file:///", text, name)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "pgbackweb")
        self.assertEqual(self.meta["name"], "PG Back Web")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18015)
        self.assertEqual(self.meta["config_path"], "/opt/pgbackweb/pgbackweb.env")
        self.assertRegex(self.meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertIn(7, self.meta["categories"])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/pgbackweb.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for expected in (
            "create-first-user",
            "change-password",
            "PostgreSQL 18",
            "18015",
            "loopback",
            "TLS",
            "IPv4",
            "PBW_ENCRYPTION_KEY",
            "PBW_POSTGRES_CONN_STRING",
            "PBW_WEBHOOK_ALLOWED_CIDRS",
            "PBW_TRUSTED_PROXIES",
            "goose",
            "/usr/lib/postgresql/<major>/bin/",
            "postgresql-client-",
            "/backups",
            "0.6.2",
            "releases-shaped",
            "AGPL-3.0-only",
        ):
            self.assertIn(expected, notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})
        self.assertIn("never orphan them", notes)
        web_ui_note = next(
            n["text"]
            for n in self.meta["notes"]
            if n["text"].startswith("Web UI address:")
        )
        for expected in (
            "http://127.0.0.1:18015",
            "loopback",
            "var_pgbackweb_host",
            "PBW_LISTEN_HOST",
            "/opt/pgbackweb/pgbackweb.env",
            "reverse proxy",
            "var_pgbackweb_port",
        ):
            self.assertIn(expected, web_ui_note)


if __name__ == "__main__":
    unittest.main()
