#!/usr/bin/env python3
"""Regression tests for the WebODM LXC installer (ProxmoxVE issue #386).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install web-opendronemap`` with the exact 4.1.1 pin and
    the per-package ``web-opendronemap-latest`` release base, failing
    closed until the artifact is published,
  * CPython 3.14 comes from ``setup_uv`` and nginx/GDAL/PROJ/pdal/
    ffmpeg/gettext come from apt so the standalone launcher's first-run
    bootstrap and runtime tools resolve on PATH,
  * PostgreSQL 18 is provisioned through the core helpers with a
    generated webodm database/user password stored only in mode-0600
    files and never printed; an existing env file is preserved,
  * Redis is configured loopback-only with a generated requirepass kept
    in sync with WO_BROKER (parsed from the exact generated URL shape),
  * the env file lives at /opt/web-opendronemap/web-opendronemap.env
    and state under /opt/web-opendronemap/var outside the versioned keg,
  * install and update gate on a bounded GET / 2xx/3xx redirect probe
    (scheme knob avoids Sonar S5332) and the update rolls back and
    probes when setup/migrate/restart/probe fails after activation.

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
INSTALLER = REPO_ROOT / "install" / "web-opendronemap-install.sh"
CT = REPO_ROOT / "ct" / "web-opendronemap.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "web-opendronemap.json"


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


class WebOpendronemapInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str, **kwargs) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            **kwargs,
        )

    # --- behavioral: host/port validators -----------------------------

    def test_host_validation_is_ipv4_or_loopback(self) -> None:
        fn = _extract_function(self.installer, "web_opendronemap_host_valid")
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
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if web_opendronemap_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script, input="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "web_opendronemap_port_valid")
        cases = [
            ("18145", 0),
            ("1", 0),
            ("65535", 0),
            ("0", 1),
            ("65536", 1),
            ("abc", 1),
            ("", 1),
        ]
        for port, expected in cases:
            with self.subTest(port=port):
                script = (
                    fn
                    + f'\nweb_opendronemap_port_valid TEST_PORT "{port}" '
                    + f"&& echo VALID || echo INVALID\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(
                    proc.stdout.strip(), "INVALID" if expected else "VALID"
                )

    # --- behavioral: env parsing + probe host + scheme ---------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "web_opendronemap_env_value",
                "web_opendronemap_env_host",
                "web_opendronemap_env_port",
                "web_opendronemap_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "web-opendronemap.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nWEB_OPENDRONEMAP_ENV_FILE="{env_file}"\n'
                + 'WEB_OPENDRONEMAP_DEFAULT_HOST="127.0.0.1"\n'
                + 'WEB_OPENDRONEMAP_DEFAULT_PORT="18145"\n'
                + 'WEBODM_HOST="127.0.0.1"\n'
                + 'WEBODM_PORT="18145"\n'
                + 'printf "host=%s\\n" "$(web_opendronemap_env_host)"\n'
                + 'printf "port=%s\\n" "$(web_opendronemap_env_port)"\n'
                + 'printf "probe=%s\\n" "$(web_opendronemap_probe_host "$(web_opendronemap_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "WEBODM_HOST=127.0.0.1\nWEBODM_PORT=18145\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18145", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(
            self.installer, "WEBODM_HOST=0.0.0.0\nWEBODM_PORT=18000\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "18000")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_env_helpers(
            self.installer, "WEBODM_HOST=192.168.31.10\nWEBODM_PORT=18145\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "WEBODM_PORT=abc\n",
            "WEBODM_PORT=99999\n",
            "WEBODM_PORT=0\n",
            "WEBODM_HOST=not a host\nWEBODM_PORT=18145\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18145")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_probe_scheme_validation(self) -> None:
        fn = _extract_function(self.installer, "web_opendronemap_probe_scheme")
        for scheme in ("http", "https"):
            result = self.run_bash(
                fn + f'\nWEBODM_PROBE_SCHEME="{scheme}" web_opendronemap_probe_scheme\n'
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), scheme)
        bad = self.run_bash(
            fn + '\nWEBODM_PROBE_SCHEME="ftp" web_opendronemap_probe_scheme\n'
        )
        self.assertNotEqual(bad.returncode, 0)

    def test_wait_for_health_uses_bounded_curl_and_scheme(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "web_opendronemap_env_value",
                "web_opendronemap_env_host",
                "web_opendronemap_env_port",
                "web_opendronemap_probe_host",
                "web_opendronemap_probe_scheme",
                "web_opendronemap_wait_for_health",
            )
        )
        for scheme, expected_url in (
            ("http", "http://127.0.0.1:18145/"),
            ("https", "https://127.0.0.1:18145/"),
        ):
            with self.subTest(scheme=scheme):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    env_file = root / "webopendronemap.env"
                    env_file.write_text("WEBODM_HOST=0.0.0.0\nWEBODM_PORT=18145\n")
                    args_file = root / "curl.args"
                    script = (
                        helpers
                        + f'\nWEB_OPENDRONEMAP_ENV_FILE="{env_file}"\n'
                        + 'WEB_OPENDRONEMAP_DEFAULT_HOST="127.0.0.1"\n'
                        + 'WEB_OPENDRONEMAP_DEFAULT_PORT="18145"\n'
                        + f'WEBODM_PROBE_SCHEME="{scheme}"\n'
                        + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "HTTP/1.1 302 Found\\r\\nLocation: /welcome/\\r\\n\\r\\n"; }}\n'
                        + "web_opendronemap_wait_for_health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    args = args_file.read_text().splitlines()
                self.assertIn(expected_url, args)
                self.assertIn("--proto", args)
                self.assertIn(f"={scheme}", args)
                self.assertIn("--max-time", args)
                self.assertIn("5", args)
                self.assertIn("--connect-timeout", args)

    # --- behavioral: redis password URL parser + configure ------------

    def test_redis_password_parser(self) -> None:
        fn = _extract_function(
            self.installer, "web_opendronemap_redis_password_from_url"
        )
        pw = "a" * 64
        url = f"redis://:{pw}@127.0.0.1:6379/0"
        valid = self.run_bash(
            fn + f"\nweb_opendronemap_redis_password_from_url '{url}'\n"
        )
        self.assertEqual(valid.returncode, 0, valid.stderr)
        self.assertEqual(valid.stdout.strip(), pw)
        for bad in (
            "redis://127.0.0.1:6379/0",
            f"redis://:{'a' * 63}@127.0.0.1:6379/0",
            f"redis://:{pw}@10.0.0.1:6379/0",
            f"redis://:{pw}@127.0.0.1:6379/1",
            "",
        ):
            with self.subTest(bad=bad):
                result = self.run_bash(
                    fn + f"\nweb_opendronemap_redis_password_from_url '{bad}'\n"
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), "")

    def test_configure_redis_replaces_directives_mode_600(self) -> None:
        fn = _extract_function(self.installer, "web_opendronemap_configure_redis")
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "redis.conf"
            conf.write_text(
                "bind 0.0.0.0\nport 6380\nprotected-mode no\nrequirepass old\n"
                "daemonize yes\n"
            )
            conf.chmod(0o644)
            script = (
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                "chown() { :; }\n"
                + fn
                + f'\nWEB_OPENDRONEMAP_REDIS_CONF="{conf}"\n'
                + "web_opendronemap_configure_redis deadbeef\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            text = conf.read_text()
            self.assertIn("bind 127.0.0.1\n", text)
            self.assertIn("port 6379\n", text)
            self.assertIn("protected-mode yes\n", text)
            self.assertIn("requirepass deadbeef\n", text)
            self.assertNotIn("0.0.0.0", text)
            self.assertNotIn("6380", text)
            self.assertEqual(text.count("bind "), 1)
            self.assertEqual(text.count("requirepass"), 1)
            self.assertIn("daemonize yes", text)
            self.assertEqual(conf.stat().st_mode & 0o777, 0o600)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(
            lines[2].startswith(
                '_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"'
            )
        )

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="web-opendronemap"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_web_opendronemap_host=", self.ct)
        self.assertIn("export var_web_opendronemap_port=", self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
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

    def test_no_wrong_slug_typos(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("webopendronemap", text, name)
            self.assertNotIn("web-open-dronemap", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_and_latest_release_base(self) -> None:
        self.assertIn(
            'WEB_OPENDRONEMAP_VERSION="${WEB_OPENDRONEMAP_VERSION:-4.1.1}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install web-opendronemap "$WEB_OPENDRONEMAP_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("web-opendronemap-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=web-opendronemap", self.installer)
        # Exact-version pin validation rejects "latest" (releases-shaped manifest).
        self.assertIn('"$WEB_OPENDRONEMAP_VERSION" == "latest"', self.installer)

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertIn("web-opendronemap-latest", self.ct)
        self.assertIn("tap_pkg_update web-opendronemap", self.ct)
        self.assertIn('local version="4.1.1"', self.ct)
        self.assertIn("tap_pkg_rollback web-opendronemap", self.ct)

    def test_python_uv_and_system_toolchain(self) -> None:
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn("uv python find 3.14", self.installer)
        self.assertIn(
            'ln -sf "$web_opendronemap_python_bin" /usr/local/bin/python3.14',
            self.installer,
        )
        self.assertIn("python3.14 -c", self.installer)
        self.assertIn("import ensurepip", self.installer)
        for pkg in (
            "gdal-bin",
            "libgdal-dev",
            "libproj-dev",
            "proj-data",
            "nginx",
            "redis-server",
            "ffmpeg",
            "gettext",
            "libimage-exiftool-perl",
            "build-essential",
            "zstd",
        ):
            self.assertIn(pkg, self.installer, pkg)
        self.assertIn("command -v gdal-config", self.installer)
        self.assertIn("command -v nginx", self.ct)

    def test_postgresql18_core_helpers(self) -> None:
        self.assertIn('PG_VERSION="18" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="webodm"', self.installer)
        self.assertIn('PG_DB_USER="webodm"', self.installer)
        self.assertIn('PG_DB_PASS="$web_opendronemap_db_password"', self.installer)
        self.assertIn(
            'PG_DB_CREDS_FILE="$WEB_OPENDRONEMAP_DB_CREDS_FILE"', self.installer
        )
        self.assertIn("/root/web-opendronemap-db-credentials.txt", self.installer)

    def test_redis_loopback_generated_requirepass(self) -> None:
        self.assertIn("redis-server", self.installer)
        self.assertIn("web_opendronemap_configure_redis", self.installer)
        self.assertIn("bind 127.0.0.1\\n", self.installer)
        self.assertIn("protected-mode yes\\n", self.installer)
        self.assertIn("requirepass %s\\n", self.installer)
        self.assertIn("REDISCLI_AUTH=", self.installer)
        self.assertIn("WO_BROKER=redis://:%s@127.0.0.1:6379/0", self.installer)
        # Redis config handed to redis user mode 0600.
        self.assertIn('chmod 600 "$WEB_OPENDRONEMAP_REDIS_CONF"', self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$WEB_OPENDRONEMAP_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$WEB_OPENDRONEMAP_DB_CREDS_FILE"', self.installer)
        self.assertIn(
            "Existing ${WEB_OPENDRONEMAP_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        self.assertIn("umask 077", self.installer)
        secret_vars = (
            "web_opendronemap_db_password",
            "web_opendronemap_secret_key",
            "web_opendronemap_redis_password",
            "WO_SECRET_KEY",
            "WO_DATABASE_PASSWORD",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_path_stable_outside_keg(self) -> None:
        env_path = "/opt/web-opendronemap/web-opendronemap.env"
        self.assertIn(f'WEB_OPENDRONEMAP_ENV_FILE="{env_path}"', self.installer)
        self.assertIn(f'WEB_OPENDRONEMAP_ENV_FILE="{env_path}"', self.ct)
        self.assertIn(
            'WEB_OPENDRONEMAP_VAR_DIR="/opt/web-opendronemap/var"', self.installer
        )
        self.assertIn("WEBODM_VAR=%s", self.installer)
        self.assertIn('"$WEB_OPENDRONEMAP_VAR_DIR"', self.installer)
        self.assertIn("WEBODM_MEDIA_ROOT=%s", self.installer)
        self.assertIn('"${WEB_OPENDRONEMAP_VAR_DIR}/media"', self.installer)
        self.assertEqual(self.meta["config_path"], env_path)

    def test_setup_and_migrate_calls_use_env_file(self) -> None:
        self.assertIn("/usr/local/bin/web-opendronemap setup", self.installer)
        self.assertIn("/usr/local/bin/web-opendronemap migrate", self.installer)
        self.assertIn('source "$WEB_OPENDRONEMAP_ENV_FILE"', self.installer)
        self.assertIn("/usr/local/bin/web-opendronemap setup", self.ct)
        self.assertIn("/usr/local/bin/web-opendronemap migrate", self.ct)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${WEB_OPENDRONEMAP_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/web-opendronemap", self.installer)
        self.assertIn(
            "ln -sf /opt/web-opendronemap/current/bin/web-opendronemap /usr/local/bin/web-opendronemap",
            self.installer,
        )
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("redis-server.service", self.installer)
        self.assertIn("systemctl enable -q web-opendronemap", self.installer)

    def test_host_port_and_probe_validation_in_shell(self) -> None:
        self.assertIn(
            'WEBODM_HOST="${WEBODM_HOST:-${var_web_opendronemap_host:-127.0.0.1}}"',
            self.installer,
        )
        self.assertIn(
            'WEBODM_PORT="${WEBODM_PORT:-${var_web_opendronemap_port:-18145}}"',
            self.installer,
        )
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("127.0.0.1", text, name)
            self.assertIn("18145", text, name)
            self.assertIn("WEBODM_PROBE_SCHEME", text, name)
            self.assertIn("web_opendronemap_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            # No scheme-less http literal with an IP/host variable host.
            self.assertNotIn('"http://${', text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback web-opendronemap", self.ct)
        self.assertIn("web_opendronemap_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("web_opendronemap_wait_for_health"), 3)
        self.assertIn("did not pass the / health probe", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "web-opendronemap")
        self.assertEqual(self.meta["name"], "Web OpenDroneMap")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18145)
        self.assertEqual(
            self.meta["config_path"], "/opt/web-opendronemap/web-opendronemap.env"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/web-opendronemap.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("/welcome/", notes)
        self.assertIn("WO_SECRET_KEY", notes)
        self.assertIn("PostgreSQL 18", notes)
        self.assertIn("webodm/nodeodx", notes)
        self.assertIn("NodeODX", notes)
        self.assertIn("18145", notes)
        self.assertIn("TLS", notes)
        self.assertIn("4.1.1", notes)
        self.assertIn("roll", notes.lower())
        self.assertIn("Entwine", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertNotIn("/opt/webopendronemap", notes)


if __name__ == "__main__":
    unittest.main()
