#!/usr/bin/env python3
"""Regression tests for the Alexandrie LXC installer (native Go + Nuxt build).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation builds directly from upstream GitHub release source
    using Go (CGO_ENABLED=0), Bun, and Node.js 26 without tap-pkg,
    staging releases under /opt/alexandrie/releases and swapping
    /opt/alexandrie/current,
  * MySQL/MariaDB is provisioned through the core setup_mysql helpers
    with a generated ``alexandrie`` database/user password stored only
    in mode-0600 files and never printed; an existing env file is
    preserved, never regenerated over,
  * the editable service env lives outside versioned releases at
    /opt/alexandrie/alexandrie.env, holds HOST/PORT, FRONTEND_URL,
    NUXT_PUBLIC_BASE_URL, generated secrets and commented external
    S3/SMTP/OIDC/ADMIN_ACCOUNTS options, and an existing file is never
    overwritten,
  * install and update gate on a bounded GET
    /api/auth/oidc/providers probe through the Nitro same-origin /api
    proxy (HTTP 200 or 404 with a JSON status body) and the update rolls
    back to the previous release symlink when restart or probe fails,
  * host/port/public-URL validation accepts only loopback/wildcard/IPv4
    binds, ports in range excluding the internal backend port, and bare
    http(s) origins; ALLOW_UNSECURE is derived from the URL scheme.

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
INSTALLER = REPO_ROOT / "install" / "alexandrie-install.sh"
CT = REPO_ROOT / "ct" / "alexandrie.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "alexandrie.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc/string template contains a column-0 ``}`` intact.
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


class AlexandrieInstallerTests(unittest.TestCase):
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

    # --- behavioral: validators ---------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "alexandrie_host_valid")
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
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if alexandrie_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "alexandrie_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if alexandrie_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
        )
        valid = ["1", "80", "18123", "65535"]
        invalid = ["", "abc", "0", "65536", "-1", "18123x", "99999"]
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_public_url_validation(self) -> None:
        fn = _extract_function(self.installer, "alexandrie_public_url_valid")
        valid = [
            "http://127.0.0.1:18123",
            "http://localhost:18123",
            "https://notes.example.com",
            "https://notes.example.com:8443",
            "https://notes-1.example.co.uk",
        ]
        invalid = [
            "",
            "notes.example.com",
            "ftp://notes.example.com",
            "https://notes.example.com/",
            "https://notes.example.com/path",
            "https://notes.example.com/path?q=1",
            "http://-bad.example.com",
            "http://notes..example.com",
            "http://notes example.com",
            "http://notes.example.com:99999999999",
        ]
        script = fn + (
            "\nwhile IFS= read -r u; do\n"
            '  if alexandrie_public_url_valid "$u"; then echo "OK $u"; else echo "BAD $u"; fi\n'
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
        for url in valid:
            self.assertIn(f"OK {url}", lines)
        for url in invalid:
            self.assertIn(f"BAD {url}", lines)

    def test_allow_unsecure_derived_from_scheme(self) -> None:
        fn = _extract_function(self.installer, "alexandrie_allow_unsecure_for_url")
        script = fn + (
            '\nfor u in "https://notes.example.com" "http://127.0.0.1:18123" '
            '"http://notes.example.com"; do\n'
            '  printf "%s=%s\\n" "$u" "$(alexandrie_allow_unsecure_for_url "$u")"\n'
            "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(
            dict(line.split("=", 1) for line in proc.stdout.splitlines()),
            {
                "https://notes.example.com": "false",
                "http://127.0.0.1:18123": "true",
                "http://notes.example.com": "true",
            },
        )

    # --- behavioral: config parsing + probe host (installer & ct) ----

    def _run_env_helpers(
        self, source: str, env_content: str, *, ct: bool = False
    ) -> dict:
        names = (
            (
                "alexandrie_env_value",
                "alexandrie_config_host",
                "alexandrie_config_port",
                "alexandrie_probe_host",
            )
            if ct
            else (
                "alexandrie_env_value",
                "alexandrie_env_host",
                "alexandrie_env_port",
                "alexandrie_probe_host",
            )
        )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        host_fn = "alexandrie_config_host" if ct else "alexandrie_env_host"
        port_fn = "alexandrie_config_port" if ct else "alexandrie_env_port"
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "alexandrie.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nALEXANDRIE_ENV_FILE="{env_file}"\n'
                + 'ALEXANDRIE_HOST="127.0.0.1"\n'
                + 'ALEXANDRIE_PORT="18123"\n'
                + f'printf "host=%s\\n" "$({host_fn})"\n'
                + f'printf "port=%s\\n" "$({port_fn})"\n'
                + 'printf "probe=%s\\n" "$(alexandrie_probe_host "$('
                + host_fn
                + ')")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults_and_overrides(self) -> None:
        content = "HOST=127.0.0.1\nPORT=18123\n"
        for name, source, ct in (
            ("install", self.installer, False),
            ("ct", self.ct, True),
        ):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content, ct=ct)
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18123", "probe": "127.0.0.1"}
                )
        for name, source, ct in (
            ("install", self.installer, False),
            ("ct", self.ct, True),
        ):
            with self.subTest(source=name, bind="wildcard"):
                out = self._run_env_helpers(source, "HOST=0.0.0.0\nPORT=18200\n", ct=ct)
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "18200")
                self.assertEqual(out["probe"], "127.0.0.1")
            with self.subTest(source=name, bind="lan"):
                out = self._run_env_helpers(
                    source, "HOST=192.168.31.10\nPORT=18123\n", ct=ct
                )
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "HOST=not a host\nPORT=abc\n",
            "HOST=127.0.0.1\nPORT=99999\n",
            "HOST=127.0.0.1\nPORT=0\n",
            "",
        ):
            with self.subTest(content=content):
                for source, ct in ((self.installer, False), (self.ct, True)):
                    out = self._run_env_helpers(source, content, ct=ct)
                    self.assertEqual(out["port"], "18123")
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["probe"], "127.0.0.1")

    # --- behavioral: health probe -------------------------------------

    def _run_health_once(self, source: str, code: str, body: str) -> tuple[int, str]:
        fn = _extract_function(source, "alexandrie_health_once")
        script = (
            'curl() { printf "%s\\n%s" "$FAKE_BODY" "$FAKE_CODE"; }\n'
            + fn
            + (
                '\nalexandrie_health_once "http://127.0.0.1:18123/api/auth/oidc/providers"\n'
            )
        )
        env = dict(**{"FAKE_CODE": code, "FAKE_BODY": body})
        proc = subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env={**__import__("os").environ, **env},
        )
        return proc.returncode, proc.stdout

    def test_health_once_accepts_200_and_404_status_json(self) -> None:
        for source in (self.installer, self.ct):
            with self.subTest(source=source[:20]):
                rc, _ = self._run_health_once(
                    source, "200", '{"status":"success","result":{"enabled":true}}'
                )
                self.assertEqual(rc, 0)
                rc, _ = self._run_health_once(
                    source,
                    "404",
                    '{"status":"error","message":"OIDC is not configured"}',
                )
                self.assertEqual(rc, 0)

    def test_health_once_rejects_bad_code_or_missing_status(self) -> None:
        for source in (self.installer, self.ct):
            with self.subTest(source=source[:20]):
                for code, body in (
                    ("502", '{"status":"error"}'),
                    ("200", "<html>not alexandrie</html>"),
                    ("404", ""),
                    ("", ""),
                    ("500", '{"status":"error"}'),
                ):
                    rc, _ = self._run_health_once(source, code, body)
                    self.assertNotEqual(rc, 0, f"{code} {body!r}")

    def test_health_once_curl_is_bounded_and_protocol_restricted(self) -> None:
        fn = _extract_function(self.installer, "alexandrie_health_once")
        script = (
            'curl() { printf "%s\\n" "$*" >"$CURL_ARGS"; '
            'printf \'{"status":"success"}\\n200\'; }\n'
            + fn
            + '\nCURL_ARGS="${CURL_ARGS:-/dev/null}"\n'
            + 'alexandrie_health_once "http://127.0.0.1:18123/api/auth/oidc/providers"\n'
        )
        with tempfile.TemporaryDirectory() as tmp:
            args_file = Path(tmp) / "curl_args"
            env = dict(__import__("os").environ)
            env["CURL_ARGS"] = str(args_file)
            proc = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=60,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            args = args_file.read_text()
        self.assertIn("--max-time 5", args)
        self.assertIn("--connect-timeout 2", args)
        self.assertIn("--proto =http", args)
        self.assertIn("--proto-redir =http", args)
        self.assertIn("/api/auth/oidc/providers", args)

    # --- behavioral: rollback helper ----------------------------------

    def _run_rollback(
        self, rollback_rc: int = 0, health_rc: int = 0
    ) -> subprocess.CompletedProcess:
        fn = _extract_function(self.ct, "alexandrie_rollback_and_probe")
        with tempfile.TemporaryDirectory() as tmp:
            prev_dir = Path(tmp) / "prev"
            failed_dir = Path(tmp) / "failed"
            prev_dir.mkdir()
            failed_dir.mkdir()
            arg = str(prev_dir) if rollback_rc == 0 else "/nonexistent/prev"
            script = (
                'APP="Alexandrie"\n'
                f'ALEXANDRIE_CURRENT_LINK="{Path(tmp) / "current"}"\n'
                "alexandrie_wait_for_health() { echo health; return "
                f"{health_rc}; }}\n"
                'ln() { echo "ln:$*"; }\n'
                'systemctl() { echo "systemctl:$*"; return 0; }\n'
                'msg_error() { echo "error:$*"; }\n'
                + fn
                + f'\nalexandrie_rollback_and_probe "{arg}" "{failed_dir}"\n'
            )
            return self.run_bash(script)

    def test_rollback_helper_relinks_restarts_and_probes(self) -> None:
        proc = self._run_rollback(0, 0)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("ln:-sfn", proc.stdout)
        self.assertIn("ln:-sf", proc.stdout)
        self.assertIn("/usr/local/bin/alexandrie", proc.stdout)
        self.assertIn("systemctl:restart alexandrie", proc.stdout)
        self.assertIn("health", proc.stdout)
        self.assertIn("Rolled back to the previous Alexandrie version", proc.stdout)

    def test_rollback_helper_reports_failed_rollback_and_unhealthy_previous(
        self,
    ) -> None:
        proc = self._run_rollback(1, 0)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Rollback failed", proc.stdout)
        self.assertNotIn("systemctl:restart alexandrie", proc.stdout)
        proc = self._run_rollback(0, 1)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Rollback version also failed the health probe", proc.stdout)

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
        self.assertIn('APP="Alexandrie"', self.ct)
        self.assertIn('NSAPP="alexandrie"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        for var in (
            "var_alexandrie_public_url",
            "var_alexandrie_host",
            "var_alexandrie_port",
        ):
            self.assertIn(f"export {var}=", self.ct)
        # NSAPP/var_install pins come after variables().
        self.assertLess(
            self.ct.index("variables()"), self.ct.index('NSAPP="alexandrie"')
        )

    def test_no_agent_ready_banner_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
            for line in text.splitlines():
                if line.lstrip().startswith("#"):
                    self.assertNotRegex(line, r"[█╔╗╚╝║═]{3,}", name)

    def test_no_wait_n_in_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotRegex(text, r"(?m)\bwait\s+-n\b", name)

    # --- structural: installer ---------------------------------------

    def test_install_bootstrap_contract(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for needle in (
            "color",
            "verb_ip6",
            "catch_errors",
            "setting_up_container",
            "network_check",
            "update_os",
            "motd_ssh",
            "customize",
            "cleanup_lxc",
        ):
            self.assertIn(needle, self.installer)
        self.assertNotIn("core/build.func", self.installer)

    def test_native_build_no_tap_dependency(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)

        self.assertIn('ALEXANDRIE_VERSION="${ALEXANDRIE_VERSION:-latest}"', self.installer)
        self.assertIn("Smaug6739/Alexandrie", self.installer)
        self.assertIn("Smaug6739/Alexandrie", self.ct)
        self.assertIn("CGO_ENABLED=0", self.installer)
        self.assertIn("CGO_ENABLED=0", self.ct)
        self.assertIn("bun install --frozen-lockfile", self.installer)
        self.assertIn("bun run build", self.installer)
        # HTTPS download preset with protocol restrictions.
        self.assertIn("--proto '=https'", self.installer)
        self.assertIn("--proto-redir '=https'", self.installer)
        for line in self.installer.splitlines():
            if "curl " in line and "http" in line and not line.lstrip().startswith("#"):
                self.assertTrue(
                    "--proto" in line or "${COMMUNITY_SCRIPTS_URL" in line,
                    line,
                )

    def test_mysql_and_toolchains_provisioning(self) -> None:
        self.assertIn('NODE_VERSION="26" setup_nodejs', self.installer)
        self.assertIn("setup_go", self.installer)
        self.assertIn("https://bun.sh/install", self.installer)
        self.assertIn(
            'MYSQL_VERSION="${MYSQL_VERSION:-8.0}" setup_mysql', self.installer
        )
        self.assertIn('MYSQL_DB_NAME="alexandrie"', self.installer)
        self.assertIn('MYSQL_DB_USER="alexandrie"', self.installer)
        self.assertIn('MYSQL_DB_PASS="$alexandrie_db_password"', self.installer)
        self.assertIn('MYSQL_DB_CREDS_FILE="$ALEXANDRIE_CREDS_FILE"', self.installer)
        self.assertIn("/root/alexandrie-credentials.txt", self.installer)
        # Update path refuses other Node majors and requires Go/Bun.
        self.assertIn('node_major="$(node -v 2>/dev/null | sed -n', self.ct)
        self.assertIn('if [[ "$node_major" != "26" ]]; then', self.ct)
        self.assertIn("command -v go", self.ct)
        self.assertIn("command -v bun", self.ct)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$ALEXANDRIE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$ALEXANDRIE_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn(
            "Existing ${ALEXANDRIE_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        secret_vars = (
            "alexandrie_db_password",
            "alexandrie_jwt_secret",
            "MYSQL_DB_PASS",
            "ops_database_password",
            "ops_jwt_secret",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_path_stable_outside_keg_and_env_content(self) -> None:
        self.assertIn(
            'ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"', self.installer
        )
        self.assertIn('ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"', self.ct)
        for needle in (
            "printf 'DATABASE_HOST=127.0.0.1\\n'",
            "printf 'DATABASE_NAME=alexandrie\\n'",
            "printf 'DATABASE_USER=alexandrie\\n'",
            "printf 'JWT_SECRET=%s\\n'",
            "printf 'FRONTEND_URL=%s\\n'",
            "printf 'NUXT_PUBLIC_BASE_URL=%s\\n'",
            "printf 'COOKIE_DOMAIN=\\n'",
            "printf 'ALLOW_UNSECURE=%s\\n'",
            "printf 'HOST=%s\\n'",
            "printf 'PORT=%s\\n'",
            "printf 'GIN_MODE=release\\n'",
            "printf 'NODE_ENV=production\\n'",
            "printf 'CONFIG_DISABLE_SIGNUP=false\\n'",
            "printf 'NUXT_PUBLIC_CONFIG_DISABLE_SIGNUP_PAGE=false\\n'",
            "#ADMIN_ACCOUNTS=",
            "#SMTP_HOST=",
            "#MINIO_ENDPOINT=",
            "#NUXT_PUBLIC_BASE_CDN=",
        ):
            self.assertIn(needle, self.installer)
        self.assertIn(
            "printf 'ALLOW_UNSECURE=%s\\n' \"$alexandrie_allow_unsecure\"",
            self.installer,
        )
        self.assertIn("alexandrie_allow_unsecure_for_url", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${ALEXANDRIE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/alexandrie", self.installer)
        self.assertIn(
            'ln -sf "${ALEXANDRIE_CURRENT_LINK}/bin/alexandrie" /usr/local/bin/alexandrie',
            self.installer,
        )
        self.assertIn("/etc/systemd/system/alexandrie.service", self.installer)
        self.assertIn("mysql.service mariadb.service", self.installer)
        self.assertIn("systemctl enable -q alexandrie", self.installer)
        self.assertIn("systemctl restart alexandrie", self.installer)
        # The Nuxt server listens on port 18123 by default, backend
        # internal port is fixed loopback-only 18201.
        self.assertIn(
            'ALEXANDRIE_PORT="${ALEXANDRIE_PORT:-${var_alexandrie_port:-18123}}"',
            self.installer,
        )
        self.assertIn('ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"', self.ct)
        self.assertIn("18201", self.installer)
        self.assertIn("18201", self.ct)

    def test_health_probe_route_and_deadline_in_both(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/auth/oidc/providers", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("alexandrie_wait_for_health", text, name)
            self.assertIn("--connect-timeout 2 --max-time 5", text, name)
            self.assertIn("alexandrie_health_once", text, name)

    def test_update_stages_before_swap_and_rolls_back_conditionally(self) -> None:
        self.assertIn("previous_target", self.ct)
        self.assertIn("alexandrie_build_staging", self.ct)
        self.assertIn("alexandrie_rollback_and_probe", self.ct)
        self.assertIn("already at v${target_version}", self.ct)
        # Staging and build happen before systemctl restart; version marker
        # is written only after health probe succeeds.
        update_start = self.ct.index("function update_script()")
        update_body = self.ct[update_start:]
        self.assertLess(
            update_body.index("alexandrie_build_staging"),
            update_body.index("systemctl restart alexandrie"),
        )
        self.assertLess(
            update_body.index("alexandrie_wait_for_health"),
            update_body.index('>"$ALEXANDRIE_VERSION_FILE"'),
        )
        self.assertGreaterEqual(self.ct.count("alexandrie_wait_for_health"), 3)
        self.assertIn("Failed to restart ${APP}", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "alexandrie")
        self.assertEqual(self.meta["name"], "Alexandrie")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["interface_port"], 18123)
        self.assertEqual(self.meta["config_path"], "/opt/alexandrie/alexandrie.env")
        self.assertEqual(
            self.meta["documentation"], "https://github.com/Smaug6739/Alexandrie"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/alexandrie.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        # Resources agree with ct defaults.
        for var, key in (("var_cpu", "cpu"), ("var_ram", "ram"), ("var_disk", "hdd")):
            match = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(int(match.group(1)), resources[key])
        self.assertIn("native", self.meta["description"].lower())
        self.assertIn("18123", self.meta["description"])
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        lowered = notes.lower()
        self.assertIn("no default application credentials", lowered)
        self.assertIn("signup", lowered)
        self.assertIn("admin_accounts", lowered)
        self.assertIn("jwt_secret", lowered)
        self.assertIn("database password", lowered)
        self.assertIn("never regenerate", lowered)
        self.assertIn("tls", lowered)
        self.assertIn("loopback", lowered)
        self.assertIn("rustfs", lowered)
        self.assertIn("does not bundle", lowered)
        self.assertIn("minio_", lowered)
        self.assertIn("probe", lowered)
        self.assertIn("mit", lowered)
        self.assertIn("mysql", lowered)
        self.assertIn("forward-only", lowered)


if __name__ == "__main__":
    unittest.main()
