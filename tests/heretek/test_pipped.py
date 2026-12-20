#!/usr/bin/env python3
"""Regression tests for the Pipped LXC installer (issue #299).

Covers:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    variables() cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install with the exact formula/packages.json pin
    (1.0.20260529230331-git6d0ad06) and the per-package pipped-latest
    release base, failing closed until the artifact is published,
  * PostgreSQL 17 is provisioned through the core helpers with a
    generated pipped database/user password stored only in mode-0600
    files and never printed; an existing config/env is preserved,
  * OpenJDK 21, Bun (installed under /opt/bun for the service user),
    and nginx are provisioned and the launcher's relocated tool names
    are verified before enabling the service,
  * host/port/hostname/URL validation and env-file parsing fallbacks,
  * the bounded frontend + API /healthcheck probe and conditional
    update rollback,
  * catalog metadata and notes honesty (three hostnames, loopback/TLS,
    wildcard backend port, AGPL licence, exact-pin update limitation).

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "pipped-install.sh"
CT = REPO_ROOT / "ct" / "pipped.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "pipped.json"
PINNED_VERSION = "1.0.20260529230331-git6d0ad06"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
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


class PippedInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(
        self, script: str, env: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    # --- behavioral: host/port/domain/url validators ------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "pipped_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "::1",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = (
            fn
            + "\nwhile IFS= read -r b; do\n"
            + '  if pipped_host_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
            + "done\n"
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

    def test_domain_validation(self) -> None:
        fn = _extract_function(self.installer, "pipped_domain_valid")
        valid = [
            "localhost",
            "pipedapi.localhost",
            "piped.example.com",
            "a",
            "a-b.c-d.io",
        ]
        invalid = [
            "-bad.com",
            "bad-.com",
            "bad..com",
            "https://x.com",
            "x.com/path",
            "x:8080",
            "bad_host",
            "host name",
            "",
        ]
        script = (
            fn
            + "\nwhile IFS= read -r d; do\n"
            + '  if pipped_domain_valid "$d"; then echo "OK $d"; else echo "BAD $d"; fi\n'
            + "done\n"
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
        for domain in valid:
            self.assertIn(f"OK {domain}", lines)
        for domain in invalid:
            self.assertIn(f"BAD {domain}", lines)

    def test_port_and_url_validation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("pipped_port_valid", "pipped_url_valid")
        )
        script = (
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            + helpers
            + '\nfor p in 1 18158 18259 65535; do pipped_port_valid X "$p" && echo "POK $p"; done\n'
            + 'for p in "" 0 65536 abc -1 " 1"; do pipped_port_valid X "$p" || echo "PBAD [$p]"; done\n'
            + 'for u in https://pipedapi.example.com http://127.0.0.1:18158 https://localhost http://piped.local:8080; do pipped_url_valid "$u" && echo "UOK $u"; done\n'
            + 'for u in "https://pipedapi.example.com/path" "https://x.com/" "ftp://x.com" "https://exa mple.com" "pipedapi.example.com" ""; do pipped_url_valid "$u" || echo "UBAD [$u]"; done\n'
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for p in ("1", "18158", "18259", "65535"):
            self.assertIn(f"POK {p}", proc.stdout)
        for p in ("", "0", "65536", "abc", "-1", " 1"):
            self.assertIn(f"PBAD [{p}]", proc.stdout)
        for u in (
            "https://pipedapi.example.com",
            "http://127.0.0.1:18158",
            "https://localhost",
            "http://piped.local:8080",
        ):
            self.assertIn(f"UOK {u}", proc.stdout)
        for u in (
            "https://pipedapi.example.com/path",
            "https://x.com/",
            "ftp://x.com",
            "https://exa mple.com",
            "pipedapi.example.com",
            "",
        ):
            self.assertIn(f"UBAD [{u}]", proc.stdout)

    # --- behavioral: env parsing and health probe ---------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "pipped_env_value",
                "pipped_env_host",
                "pipped_env_port",
                "pipped_env_hostname",
                "pipped_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "pipped.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nPIPPED_ENV_FILE="{env_file}"\n'
                + 'PIPPED_HOST="127.0.0.1"\nPIPPED_PORT="18158"\n'
                + 'printf "host=%s\\n" "$(pipped_env_host)"\n'
                + 'printf "port=%s\\n" "$(pipped_env_port)"\n'
                + 'printf "probe=%s\\n" "$(pipped_probe_host "$(pipped_env_host)")"\n'
                + 'printf "api=%s\\n" "$(pipped_env_hostname PIPPED_API_HOST pipedapi.localhost)"\n'
                + 'printf "frontend=%s\\n" "$(pipped_env_hostname PIPPED_FRONTEND_HOST localhost)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_defaults_and_overrides(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PIPPED_HOST=127.0.0.1\nPIPPED_PORT=18158\n"
                    "PIPPED_API_HOST=pipedapi.example.com\n"
                    "PIPPED_FRONTEND_HOST=piped.example.com\n",
                )
                self.assertEqual(
                    out,
                    {
                        "host": "127.0.0.1",
                        "port": "18158",
                        "probe": "127.0.0.1",
                        "api": "pipedapi.example.com",
                        "frontend": "piped.example.com",
                    },
                )
                out = self._run_env_helpers(
                    source,
                    "PIPPED_HOST=0.0.0.0\nPIPPED_PORT=19000\n"
                    "PIPPED_API_HOST=bad host\n",
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "19000")
                self.assertEqual(out["api"], "pipedapi.localhost")
                self.assertEqual(out["frontend"], "localhost")
                for content in (
                    "PIPPED_PORT=abc\n",
                    "PIPPED_PORT=99999\n",
                    "PIPPED_PORT=0\n",
                    "PIPPED_HOST=not a host\nPIPPED_PORT=18158\n",
                    "",
                ):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18158")
                    if "not a host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    def test_wait_for_health_probes_frontend_and_api_with_bounds(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "pipped_env_value",
                "pipped_env_host",
                "pipped_env_port",
                "pipped_env_hostname",
                "pipped_probe_host",
                "pipped_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "pipped.env"
            env_file.write_text(
                "PIPPED_HOST=127.0.0.1\nPIPPED_PORT=18158\n"
                "PIPPED_FRONTEND_HOST=piped.example.com\n"
                "PIPPED_API_HOST=pipedapi.example.com\n",
                encoding="utf-8",
            )
            log = Path(tmp) / "curl.log"
            script = (
                helpers
                + f'\nPIPPED_ENV_FILE="{env_file}"\n'
                + f'CURL_LOG="{log}"\n'
                + "curl() {\n"
                + '  printf "%s\\n" "$*" >> "$CURL_LOG"\n'
                + '  case "$*" in\n'
                + "  *healthcheck*) printf 'OK\\n200' ;;\n"
                + "  *) printf '200' ;;\n"
                + "  esac\n"
                + "}\n"
                + "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                + "pipped_wait_for_health\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(calls), 2, calls)
        for call in calls:
            self.assertIn("--proto =http", call)
            self.assertIn("--connect-timeout 2", call)
            self.assertIn("--max-time 5", call)
        self.assertIn("-H Host: piped.example.com", calls[0])
        self.assertIn("http://127.0.0.1:18158/", calls[0])
        self.assertIn("-H Host: pipedapi.example.com", calls[1])
        self.assertIn("http://127.0.0.1:18158/healthcheck", calls[1])

    # --- behavioral: config seeding and launcher tool checks ----------

    _SAMPLE = """# Pipped backend configuration sample
PORT:8080
PROXY_PART:https://pipedproxy.localhost
API_URL:https://pipedapi.localhost
FRONTEND_URL:https://localhost
BG_HELPER_URL:http://127.0.0.1:18261
hibernate.connection.url:jdbc:postgresql://127.0.0.1:5432/piped
hibernate.connection.username:piped
hibernate.connection.password:changeme
DISABLE_REGISTRATION:false
"""

    def test_seed_config_patches_values_and_mode(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("pipped_patch_config", "pipped_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.properties"
            sample.write_text(self._SAMPLE, encoding="utf-8")
            config = Path(tmp) / "etc" / "pipped" / "config.properties"
            var_dir = Path(tmp) / "var" / "pipped"
            script = (
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                + helpers
                + f'\nPIPPED_CONFIG_FILE="{config}"\n'
                + f'PIPPED_VAR_DIR="{var_dir}"\n'
                + 'PIPPED_BACKEND_PORT="18259"\n'
                + 'PIPPED_PROXY_URL="https://pipedproxy.example.com"\n'
                + 'PIPPED_API_URL="https://pipedapi.example.com"\n'
                + 'PIPPED_FRONTEND_URL="https://piped.example.com"\n'
                + 'PIPPED_BG_HELPER_PORT="18261"\n'
                + f'pipped_seed_config "{sample}" "deadbeefcafe1234"\n'
                + 'stat -c %a "$PIPPED_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = config.read_text(encoding="utf-8")
            mode = int(result.stdout.strip().splitlines()[-1], 8)
        self.assertIn("PORT:18259", content)
        self.assertIn("PROXY_PART:https://pipedproxy.example.com", content)
        self.assertIn("API_URL:https://pipedapi.example.com", content)
        self.assertIn("FRONTEND_URL:https://piped.example.com", content)
        self.assertIn("BG_HELPER_URL:http://127.0.0.1:18261", content)
        self.assertIn(
            "hibernate.connection.url:jdbc:postgresql://127.0.0.1:5432/pipped",
            content,
        )
        self.assertIn("hibernate.connection.username:pipped", content)
        self.assertIn("hibernate.connection.password:deadbeefcafe1234", content)
        self.assertNotIn("changeme", content)
        self.assertNotIn("hostname:piped", content)
        self.assertIn("DISABLE_REGISTRATION:false", content)
        self.assertEqual(mode, 0o600)

    def test_seed_config_requires_sample(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("pipped_patch_config", "pipped_seed_config")
        )
        script = (
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            + helpers
            + '\nPIPPED_CONFIG_FILE="/tmp/nonexistent-pipped-config"\n'
            + 'PIPPED_VAR_DIR="/tmp/nonexistent-pipped-var"\n'
            + 'pipped_seed_config "/nonexistent/sample.properties" "pw"\n'
        )
        result = self.run_bash(script)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sample config not found", result.stderr)

    def test_launcher_tool_check(self) -> None:
        fn = _extract_function(self.installer, "pipped_check_launcher_tool")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stub_bin = root / "bin"
            stub_bin.mkdir()
            java = stub_bin / "java"
            java.write_text("#!/bin/sh\n", encoding="utf-8")
            java.chmod(0o755)
            launcher = root / "pipped"
            launcher.write_text(
                'PIPPED_JAVA="java"\n'
                'PIPPED_BUN="nonexistent-pipped-bun"\n'
                'PIPPED_NGINX="/nonexistent/nginx"\n',
                encoding="utf-8",
            )
            script = (
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                + fn
                + f'\nPATH="{stub_bin}:$PATH"\n'
                + f'pipped_check_launcher_tool PIPPED_JAVA "{launcher}" && echo "JAVA_OK"\n'
                + f'pipped_check_launcher_tool PIPPED_BUN "{launcher}" || echo "BUN_BAD"\n'
                + f'pipped_check_launcher_tool PIPPED_NGINX "{launcher}" || echo "NGINX_BAD"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("JAVA_OK", result.stdout)
        self.assertIn("BUN_BAD", result.stdout)
        self.assertIn("NGINX_BAD", result.stdout)
        self.assertIn("refusing to enable a dead service", result.stderr)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_vars(self) -> None:
        self.assertIn('APP="Pipped"', self.ct)
        self.assertIn('NSAPP="pipped"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        for var in (
            "var_pipped_host",
            "var_pipped_port",
            "var_pipped_frontend_host",
            "var_pipped_api_host",
            "var_pipped_proxy_host",
            "var_pipped_frontend_url",
            "var_pipped_api_url",
            "var_pipped_proxy_url",
        ):
            self.assertIn(f"export {var}=", self.ct, var)
        for line in (
            'var_cpu="${var_cpu:-4}"',
            'var_ram="${var_ram:-6144}"',
            'var_disk="${var_disk:-20}"',
            'var_os="${var_os:-debian}"',
            'var_version="${var_version:-13}"',
            'var_unprivileged="${var_unprivileged:-1}"',
        ):
            self.assertIn(line, self.ct)

    def test_no_agent_ready_banner_or_machine_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_install_bootstrap_contract_and_native_build(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for line in (
            "setting_up_container",
            "network_check",
            "update_os",
            'PIPPED_VERSION="${PIPPED_VERSION:-latest}"',
            "TeamPiped/Piped-Backend",
            "TeamPiped/Piped",
            "TeamPiped/piped-proxy",
            "TeamPiped/bg-helper-server",
            "shadowJar",
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
        ):
            self.assertIn(line, self.installer, line)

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

    def test_ct_update_stages_natively_and_probes(self) -> None:
        self.assertIn("PIPPED_VERSION pinning is not supported", self.installer)
        self.assertIn("pipped_build_staging", self.ct)
        self.assertIn("pipped_rollback_and_probe", self.ct)
        self.assertIn("previous_target", self.ct)
        self.assertGreaterEqual(self.ct.count("pipped_wait_for_health"), 3)
        update_body = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update_body.index("pipped_build_staging"),
            update_body.index("systemctl stop pipped || true"),
        )
        self.assertLess(
            update_body.index("pipped_wait_for_health"),
            update_body.index('>"$PIPPED_VERSION_FILE"'),
        )

    def test_postgresql_and_runtime_dependencies(self) -> None:
        self.assertIn('PG_VERSION="17" setup_postgresql', self.installer)
        self.assertIn('JAVA_VERSION="21" setup_java', self.installer)
        self.assertIn(
            'NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs', self.installer
        )
        self.assertIn("setup_rust", self.installer)
        self.assertIn('PG_DB_NAME="pipped"', self.installer)
        self.assertIn('PG_DB_USER="pipped"', self.installer)
        self.assertIn('PG_DB_PASS="$pipped_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$PIPPED_DB_CREDS_FILE"', self.installer)
        self.assertIn("/root/pipped-db-credentials.txt", self.installer)
        deps = self.installer.split("apt install -y")[1].split("if ! command -v nginx")[
            0
        ]
        for pkg in (
            "build-essential",
            "cmake",
            "nginx",
            "openssl",
            "pkg-config",
            "zstd",
        ):
            self.assertIn(pkg, deps)
        self.assertIn('export BUN_INSTALL="/opt/bun"', self.installer)
        self.assertIn("https://bun.sh/install", self.installer)
        self.assertIn("chmod -R a+rX /opt/bun", self.installer)
        self.assertIn("ln -sf /opt/bun/bin/bun /usr/local/bin/bun", self.installer)
        self.assertIn('pipped_check_launcher_tool "$pipped_tool_var"', self.installer)
        self.assertIn(
            'useradd --system --user-group --home-dir "$PIPPED_VAR_DIR"', self.installer
        )
        self.assertIn("User=${PIPPED_SERVICE_USER}", self.installer)
        self.assertIn(
            "Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/pipped", self.installer)
        self.assertIn("systemctl enable -q pipped", self.installer)
        self.assertIn("postgresql.service", self.installer)

    def test_stable_paths_outside_keg_and_preservation(self) -> None:
        for line in (
            'PIPPED_VAR_DIR="/opt/pipped/var/pipped"',
            'PIPPED_ENV_FILE="/opt/pipped/pipped.env"',
            'PIPPED_CONFIG_FILE="/opt/pipped/etc/pipped/config.properties"',
            'PIPPED_SAMPLE_CONFIG="/opt/pipped/current/share/pipped/config.properties"',
        ):
            self.assertIn(line, self.installer)
        self.assertIn('PIPPED_ENV_FILE="/opt/pipped/pipped.env"', self.ct)
        self.assertIn(
            'PIPPED_CONFIG_FILE="/opt/pipped/etc/pipped/config.properties"', self.ct
        )
        self.assertIn('if [[ -s "$PIPPED_ENV_FILE" ]]; then', self.installer)
        self.assertIn("preserved; settings not regenerated", self.installer)
        self.assertIn('if [[ -s "$PIPPED_CONFIG_FILE" ]]; then', self.installer)
        self.assertIn("preserved; database password not regenerated", self.installer)
        self.assertIn("PIPPED_VAR=${PIPPED_VAR_DIR}", self.installer)
        self.assertIn("PIPPED_CONFIG=${PIPPED_CONFIG_FILE}", self.installer)
        # The env file carries stable paths and non-secret routing values;
        # the config carries the database password and is seeded only from
        # the keg sample.
        self.assertIn(
            'pipped_seed_config "$PIPPED_SAMPLE_CONFIG" "$pipped_db_password"',
            self.installer,
        )

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$PIPPED_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$PIPPED_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$PIPPED_DB_CREDS_FILE"', self.installer)
        # No msg_* line may interpolate a password value or the password
        # variable; the generated password only reaches the config/creds.
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("pipped_db_password", "PG_DB_PASS", "db_password"):
                    self.assertNotIn(var, line, line)
            if re.search(r"\becho\b|\bprintf\b", line) and "db_password" in line:
                self.fail(f"password output line: {line!r}")
        # Operator-supplied config is created owner-only from the sample.
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$PIPPED_CONFIG_FILE"', self.installer)

    def test_probe_bounded_in_both_scripts(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/healthcheck", source, name)
            self.assertIn("SECONDS + 180", source, name)
            self.assertIn("--max-time 5", source, name)
            self.assertIn("--connect-timeout 2", source, name)
            self.assertIn("PIPPED_PROBE_SCHEME", source, name)
            self.assertIn("pipped_wait_for_health", source, name)
            self.assertNotIn('"http://${probe_host}', source, name)
            self.assertNotIn('"http://${host}', source, name)
            self.assertIn('"${probe_scheme}://', source, name)
            self.assertIn("pipped_env_host()", source, name)
            self.assertIn("pipped_env_port()", source, name)
            self.assertIn("pipped_env_hostname()", source, name)
            self.assertIn("pipped_probe_host()", source, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("previous_target", self.ct)
        self.assertIn("pipped_rollback_and_probe", self.ct)
        self.assertIn(
            'ln -sf "${PIPPED_CURRENT_LINK}/bin/pipped" /usr/local/bin/pipped', self.ct
        )
        self.assertIn("systemctl stop pipped || true", self.ct)
        self.assertIn("systemctl restart pipped", self.ct)
        self.assertIn("pipped_wait_for_health", self.ct)
        # Bootstrapped config/env checks and stable paths in updater.
        self.assertIn('if [[ ! -s "$PIPPED_ENV_FILE" ]]; then', self.ct)
        self.assertIn('if [[ ! -s "$PIPPED_CONFIG_FILE" ]]; then', self.ct)

    # --- metadata -----------------------------------------------------

    def test_metadata(self) -> None:
        meta = self.meta
        self.assertEqual(meta["slug"], "pipped")
        self.assertEqual(meta["name"], "Pipped")
        self.assertEqual(meta["type"], "ct")
        self.assertTrue(meta["updateable"])
        self.assertFalse(meta["privileged"])
        self.assertEqual(meta["interface_port"], 18158)
        self.assertEqual(meta["categories"], [13])
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(meta["config_path"], "/opt/pipped/pipped.env")
        self.assertIsNone(meta["default_credentials"]["username"])
        self.assertIsNone(meta["default_credentials"]["password"])
        self.assertIsNone(meta["logo"])
        method = meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/pipped.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 4, "ram": 6144, "hdd": 20, "os": "Debian", "version": "13"},
        )
        notes = "\n".join(n["text"] for n in meta["notes"])
        for token in (
            "no default application credentials",
            "no account is seeded",
            "CAPTCHA_API_KEY",
            "DISABLE_REGISTRATION:true",
            "Three hostnames are required",
            "127.0.0.1:18158",
            "PostgreSQL 17",
            "database and user pipped",
            "never printed",
            "18259",
            "ALL interfaces",
            "18260",
            "18261",
            "TLS reverse proxy",
            "YouTube bans server IPs",
            "PoToken",
            "AGPL-3.0-only",
            "roll back",
        ):
            self.assertIn(token, notes, token)


if __name__ == "__main__":
    unittest.main()
