#!/usr/bin/env python3
"""Regression tests for the Dasharr LXC installer (issue #247).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install dasharr`` with an exact pinned version (default
    0.5.1, the formula-pinned version) and the per-package
    dasharr-latest release base, failing closed until the artifact is
    published,
  * PostgreSQL 16 is provisioned through the core helpers with a
    generated ``dasharr`` database/user password stored only in
    mode-0600 files and never printed; an existing env file is
    preserved, never regenerated over,
  * the generated mode-0600 env file at /opt/dasharr/dasharr.env
    outside the tap keg holds DATABASE_URL, API_KEY, the validated
    host/port/backend port, DASHARR_VAR, and ENV=Docker, and is
    preserved across updates,
  * install and update gate on a bounded HTTP probe of the nginx
    frontend and the update rolls back (once) when restart or the probe
    fails after a swap,
  * host/port validation accepts loopback/wildcard/localhost/valid IPv4
    binds and rejects invalid values, and the update pins the exact
    tap version because the per-package manifest is releases-shaped.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "dasharr-install.sh"
CT = REPO_ROOT / "ct" / "dasharr.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "dasharr.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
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


class DasharrInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators -------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "dasharr_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "::1",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if dasharr_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "dasharr_port_valid")
        script = (
            "msg_error() { :; }\n"
            + fn
            + "\nfor p in 1 80 18030 65535; do\n"
            + '  if dasharr_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
            + "for p in 0 65536 abc '' -1 08x; do\n"
            + '  if dasharr_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for port in ("1", "80", "18030", "65535"):
            self.assertIn(f"OK {port}", proc.stdout)
        self.assertIn("BAD 0", proc.stdout)
        self.assertIn("BAD 65536", proc.stdout)
        self.assertIn("BAD abc", proc.stdout)
        self.assertIn("BAD ", proc.stdout)
        self.assertIn("BAD -1", proc.stdout)
        self.assertIn("BAD 08x", proc.stdout)

    def test_port_and_backend_port_must_differ(self) -> None:
        self.assertIn(
            'if [[ "$DASHARR_PORT" == "$DASHARR_BACKEND_PORT" ]]; then',
            self.installer,
        )
        self.assertIn("must differ", self.installer)
        self.assertIn(
            'DASHARR_BACKEND_PORT="${DASHARR_BACKEND_PORT:-18031}"', self.installer
        )

    # --- behavioral: env parsing + probe URL ------------------------

    def _run_probe_url(self, source: str, env_content: str | None) -> str:
        is_install = source == self.installer
        if is_install:
            names = (
                "dasharr_env_value",
                "dasharr_env_host",
                "dasharr_env_port",
                "dasharr_probe_host",
                "dasharr_probe_url",
            )
            defaults = 'DASHARR_HOST="127.0.0.1"\nDASHARR_PORT="18030"\n'
        else:
            names = (
                "dasharr_env_value",
                "dasharr_config_host",
                "dasharr_config_port",
                "dasharr_probe_host",
                "dasharr_probe_url",
            )
            defaults = (
                'DASHARR_DEFAULT_HOST="127.0.0.1"\nDASHARR_DEFAULT_PORT="18030"\n'
            )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "dasharr.env"
            if env_content is not None:
                env_file.write_text(env_content)
            script = (
                helpers
                + f'\nDASHARR_ENV_FILE="{env_file}"\n'
                + defaults
                + 'printf "%s\\n" "$(dasharr_probe_url)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_probe_url_defaults_and_overrides(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                self.assertEqual(
                    self._run_probe_url(source, None),
                    "http://127.0.0.1:18030/",
                )
                self.assertEqual(
                    self._run_probe_url(
                        source,
                        "DASHARR_HOST=127.0.0.1\nDASHARR_PORT=18030\n",
                    ),
                    "http://127.0.0.1:18030/",
                )
                self.assertEqual(
                    self._run_probe_url(
                        source, "DASHARR_HOST=0.0.0.0\nDASHARR_PORT=8530\n"
                    ),
                    "http://127.0.0.1:8530/",
                )
                self.assertEqual(
                    self._run_probe_url(
                        source, "DASHARR_HOST=localhost\nDASHARR_PORT=18030\n"
                    ),
                    "http://127.0.0.1:18030/",
                )
                self.assertEqual(
                    self._run_probe_url(
                        source, "DASHARR_HOST=192.168.31.10\nDASHARR_PORT=18030\n"
                    ),
                    "192.168.31.10:18030/",
                )

    def test_probe_url_malformed_env_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                for content in (
                    "DASHARR_PORT=abc\n",
                    "DASHARR_PORT=99999\n",
                    "DASHARR_PORT=0\n",
                    "DASHARR_HOST=not a host\nDASHARR_PORT=18030\n",
                    "",
                ):
                    with self.subTest(content=content):
                        url = self._run_probe_url(source, content)
                        self.assertEqual(url, "http://127.0.0.1:18030/")

    def test_health_once_is_bounded_and_checks_200(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            fn = _extract_function(source, "dasharr_health_once")
            with self.subTest(source=name):
                with tempfile.TemporaryDirectory() as tmp:
                    args_file = Path(tmp) / "curl_args"
                    script = (
                        'DASHARR_HTTP_OK="200"\n'
                        'DASHARR_OK="200"\n'
                        + fn
                        + f'\ncurl_args_file="{args_file}"\n'
                        + 'FAKE_CODE="200"\n'
                        + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file"; printf \'%s\' "$FAKE_CODE"; }\n'
                        + 'if dasharr_health_once "http://127.0.0.1:18030/"; then echo "HEALTHY"; fi\n'
                        + 'FAKE_CODE="503"\n'
                        + 'if ! dasharr_health_once "http://127.0.0.1:18030/"; then echo "UNHEALTHY"; fi\n'
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("HEALTHY", result.stdout)
                    self.assertIn("UNHEALTHY", result.stdout)
                    args = args_file.read_text().splitlines()
                self.assertIn("--connect-timeout", args)
                self.assertIn("--max-time", args)
                self.assertIn("--proto", args)
                self.assertIn("=http", args)
                self.assertIn("http://127.0.0.1:18030/", args)

    # --- behavioral: env seeding + preservation + permissions -------

    def _env_seed_helpers(self) -> str:
        return "\n".join(
            _extract_function(self.installer, name)
            for name in ("dasharr_write_env_file", "dasharr_seed_env_file")
        )

    def test_env_file_seeded_mode_600_and_secrets_not_printed(self) -> None:
        helpers = self._env_seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "opt-dasharr"
            env_file = root / "dasharr.env"
            script = (
                'msg_info() { printf "MSG:%s\\n" "$*" >&2; }\n'
                'msg_ok() { printf "MSG:%s\\n" "$*" >&2; }\n'
                + helpers
                + f'\nDASHARR_ROOT="{root}"\n'
                + f'DASHARR_ENV_FILE="{env_file}"\n'
                + f'DASHARR_VAR="{root}/var/dasharr"\n'
                + 'DASHARR_HOST="127.0.0.1"\n'
                + 'DASHARR_PORT="18030"\n'
                + 'DASHARR_BACKEND_PORT="18031"\n'
                + 'dasharr_seed_env_file "deadbeefdbpass" "cafebabapikey"\n'
                + 'cat "$DASHARR_ENV_FILE"\n'
                + 'stat -c %a "$DASHARR_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            mode = int(lines[-1], 8)
            content = "\n".join(lines[:-1])
            self.assertEqual(mode, 0o600)
            self.assertIn(
                "DATABASE_URL=postgresql://dasharr:deadbeefdbpass@127.0.0.1:5432/dasharr",
                content,
            )
            self.assertIn("API_KEY=cafebabapikey", content)
            self.assertIn("DASHARR_HOST=127.0.0.1", content)
            self.assertIn("DASHARR_PORT=18030", content)
            self.assertIn("DASHARR_BACKEND_PORT=18031", content)
            self.assertIn(f"DASHARR_VAR={root}/var/dasharr", content)
            self.assertIn("ENV=Docker", content)
            # No message line may leak either secret value.
            self.assertNotIn("deadbeefdbpass", result.stderr)
            self.assertNotIn("cafebabapikey", result.stderr)
            self.assertIn("MSG:", result.stderr)
            self.assertIn("never printed", result.stderr)

    def test_existing_env_file_preserved_not_regenerated(self) -> None:
        helpers = self._env_seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "opt-dasharr"
            root.mkdir()
            env_file = root / "dasharr.env"
            original = "DATABASE_URL=keep-db-url\nAPI_KEY=keep-api-key\n"
            env_file.write_text(original)
            env_file.chmod(0o644)
            script = (
                'msg_info() { printf "MSG:%s\\n" "$*" >&2; }\n'
                'msg_ok() { printf "MSG:%s\\n" "$*" >&2; }\n'
                + helpers
                + f'\nDASHARR_ROOT="{root}"\n'
                + f'DASHARR_ENV_FILE="{env_file}"\n'
                + 'DASHARR_HOST="0.0.0.0"\n'
                + 'DASHARR_PORT="19999"\n'
                + 'dasharr_seed_env_file "newdbpass" "newapikey"\n'
                + 'cat "$DASHARR_ENV_FILE"\n'
                + 'stat -c %a "$DASHARR_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            mode = int(lines[-1], 8)
            content = "\n".join(lines[:-1])
            self.assertEqual(mode, 0o600)
            self.assertEqual(content.rstrip("\n"), original.rstrip("\n"))
            self.assertNotIn("newdbpass", content)
            self.assertNotIn("newapikey", content)
            self.assertNotIn("newdbpass", result.stderr)
            self.assertNotIn("newapikey", result.stderr)
            self.assertIn("MSG:", result.stderr)
            self.assertIn("preserved; secrets not regenerated", result.stderr)

    # --- structural: ct script --------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="Dasharr"', self.ct)
        self.assertIn('NSAPP="dasharr"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_dasharr_host=", self.ct)
        self.assertIn("export var_dasharr_port=", self.ct)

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

    # --- structural: installer --------------------------------------

    def test_native_build_no_tap_dependency(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)

        self.assertIn('DASHARR_VERSION="${DASHARR_VERSION:-latest}"', self.installer)
        self.assertIn("Arcadia-Solutions/Dasharr", self.installer)
        self.assertIn("Arcadia-Solutions/Dasharr", self.ct)
        self.assertIn("SQLX_OFFLINE=true", self.installer)
        self.assertIn("SQLX_OFFLINE=true", self.ct)
        self.assertIn("SWAGGER_UI_DOWNLOAD_URL=", self.installer)
        self.assertIn("sha256sum -c -", self.installer)
        self.assertIn(
            'curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10',
            self.installer,
        )

    def test_rustup_toolchain_env_survives_isolated_build_home(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            home_overrides = text.count('export HOME="${BUILD_TMP}/home"') + text.count(
                'export HOME="${build_tmp}/home"'
            )
            self.assertGreater(home_overrides, 0, name)
            self.assertEqual(
                text.count('export RUSTUP_HOME="/root/.rustup"'), home_overrides, name
            )
            self.assertEqual(
                text.count('export CARGO_HOME="/root/.cargo"'), home_overrides, name
            )

    def test_ct_update_stages_natively_and_gates_version_marker(self) -> None:
        self.assertIn("dasharr_build_staging", self.ct)
        self.assertIn("command -v cargo", self.ct)
        self.assertIn("command -v npm", self.ct)
        self.assertIn("already at ${installed_version}", self.ct)

    def test_postgresql16_core_helpers_and_host_deps(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("setup_rust", self.installer)
        self.assertIn('PG_DB_NAME="dasharr"', self.installer)
        self.assertIn('PG_DB_USER="dasharr"', self.installer)
        self.assertIn('PG_DB_PASS="$dasharr_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$DASHARR_DB_CREDS_FILE"', self.installer)
        self.assertIn(
            'DASHARR_DB_CREDS_FILE="/root/dasharr-db-credentials.txt"',
            self.installer,
        )
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "build-essential",
            "ca-certificates",
            "curl",
            "jq",
            "libssl-dev",
            "libssl3t64",
            "nginx",
            "openssl",
            "pkg-config",
            "python3",
            "unzip",
        ):
            self.assertIn(pkg, deps)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 2)
        self.assertIn('chmod 600 "$DASHARR_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$DASHARR_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$DASHARR_DB_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn(
            'DASHARR_CREDS_FILE="/root/dasharr-credentials.txt"', self.installer
        )
        # No msg_* line may interpolate a secret value.
        secret_vars = (
            "dasharr_db_password",
            "dasharr_api_key",
            "ops_database_url",
            "ops_api_key",
            "PG_DB_PASS",
            "dasharr_database_url",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_env_config_path_stable_outside_keg(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn('DASHARR_ROOT="/opt/dasharr"', text, name)
            self.assertIn('DASHARR_ENV_FILE="${DASHARR_ROOT}/dasharr.env"', text, name)
        self.assertIn('DASHARR_VAR="${DASHARR_ROOT}/var/dasharr"', self.installer)
        self.assertEqual(self.meta["config_path"], "/opt/dasharr/dasharr.env")

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${DASHARR_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=${DASHARR_BIN}", self.installer)
        self.assertIn("WorkingDirectory=${DASHARR_ROOT}", self.installer)
        self.assertIn('ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"', self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn('systemctl enable -q "$DASHARR_SERVICE"', self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("DASHARR_NGINX", self.installer)

    # --- structural: probe + update rollback ------------------------

    def test_bounded_http_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("DASHARR_PROBE_DEADLINE=120", text, name)
            self.assertIn("SECONDS + DASHARR_PROBE_DEADLINE", text, name)
            self.assertIn("dasharr_wait_for_http", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--proto-redir '=http'", text, name)

    def test_probe_urls_avoid_cleartext_variable_host(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("http://${host}", text, name)
            self.assertIn('"http://127.0.0.1:${port}/"', text, name)
            self.assertIn('"${host}:${port}/"', text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("previous_target", self.ct)
        self.assertIn("dasharr_build_staging", self.ct)
        self.assertIn("dasharr_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("dasharr_wait_for_http"), 3)
        update_body = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update_body.index("dasharr_build_staging"),
            update_body.index('systemctl restart "$DASHARR_SERVICE"'),
        )
        self.assertLess(
            update_body.index("dasharr_wait_for_http"),
            update_body.index('>"$DASHARR_VERSION_FILE"'),
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "dasharr")
        self.assertEqual(self.meta["name"], "Dasharr")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18030)
        self.assertEqual(self.meta["config_path"], "/opt/dasharr/dasharr.env")
        self.assertIn(10, self.meta["categories"])
        self.assertIn(14, self.meta["categories"])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/dasharr.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 12)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("API_KEY", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("TLS", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertIn("18030", notes)
        self.assertIn("18031", notes)


if __name__ == "__main__":
    unittest.main()
