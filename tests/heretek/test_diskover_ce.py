#!/usr/bin/env python3
"""Regression tests for the Diskover CE LXC installer (issue #410).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone diskover-ce
    package through ``tap_pkg_install diskover-ce`` with the pinned
    version 2.3.5 and the per-package release base, failing closed
    until the artifact is published,
  * Elasticsearch 8.x is provisioned via the 8.x apt repository with a
    single-node loopback configuration, PHP 8 CLI (sqlite3/curl) and
    Python 3 are installed, and bounded probes gate install and update,
  * the per-service env file lives at /opt/diskover-ce/diskover-ce.env
    (mode 0600), carries only non-secret bind/state/ES settings, and
    is preserved untouched on reinstalls; SQLite state stays outside
    the versioned tap keg,
  * the launcher's relocated PHP runtime is validated fail-closed,
  * install and update gate on a bounded GET /login.php probe and the
    updater rolls back to the previous version when the probe fails,
  * host/port/version validation rejects malformed input, and the
    catalog metadata matches the scripts and documents the fixed
    default web login, loopback/TLS bind, Elasticsearch requirement,
    update pin limitation and license.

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
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import UpdaterSandbox, extract_update_function  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "diskover-ce-install.sh"
CT = REPO_ROOT / "ct" / "diskover-ce.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "diskover-ce.json"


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


class DiskoverCeInstallerTests(unittest.TestCase):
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

    def test_host_port_version_validation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "diskover_host_valid",
                "diskover_port_normalize",
                "diskover_port_valid",
                "diskover_version_valid",
            )
        )
        script = (
            helpers + '\nfor value in "$@"; do\n'
            '  if diskover_host_valid "$value"; then echo "HOST_OK $value"; else echo "HOST_BAD $value"; fi\n'
            '  if diskover_port_valid "$value"; then echo "PORT_OK $value"; else echo "PORT_BAD $value"; fi\n'
            '  if diskover_version_valid "$value"; then echo "VER_OK $value"; else echo "VER_BAD $value"; fi\n'
            "done\n"
        )
        valid_hosts = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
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
            "::1",
            "",
        ]
        valid_ports = ["1", "80", "18140", "65535", "080"]
        invalid_ports = [
            "0",
            "65536",
            "0100000",
            "00000",
            "abc",
            "18a",
            "-1",
            "",
        ]
        valid_versions = ["2.3.5", "2.3.4", "v2.0.0", "1.0"]
        invalid_versions = ["latest", "", "2.3.5/..", "a b", "../x"]
        # Pass every value (including empty strings) as a positional arg
        # so the bash loop sees them verbatim.
        all_values = (
            valid_hosts
            + invalid_hosts
            + valid_ports
            + invalid_ports
            + valid_versions
            + invalid_versions
        )
        proc = subprocess.run(
            ["bash", "-c", script, "bash"] + all_values,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid_hosts:
            self.assertIn(f"HOST_OK {host}", lines)
        for host in invalid_hosts:
            self.assertIn(f"HOST_BAD {host}", lines)
        for port in valid_ports:
            self.assertIn(f"PORT_OK {port}", lines)
        for port in invalid_ports:
            self.assertIn(f"PORT_BAD {port}", lines)
        for version in valid_versions:
            self.assertIn(f"VER_OK {version}", lines)
        for version in invalid_versions:
            self.assertIn(f"VER_BAD {version}", lines)

    def test_port_normalization_uses_bounded_decimal(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helper = _extract_function(source, "diskover_port_normalize")
                script = (
                    helper
                    + '\nfor value in "$@"; do\n'
                    + '  if out="$(diskover_port_normalize "$value")"; then\n'
                    + '    printf "OK %s %s\\n" "$value" "$out"\n'
                    + "  else\n"
                    + '    printf "BAD %s\\n" "$value"\n'
                    + "  fi\n"
                    + "done\n"
                )
                values = ["0100000", "080", "08", "1", "65535", "00000", "65536"]
                proc = subprocess.run(
                    ["bash", "-c", script, "bash"] + values,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                lines = proc.stdout.splitlines()
                self.assertIn("BAD 0100000", lines)
                self.assertIn("OK 080 80", lines)
                self.assertIn("OK 08 8", lines)
                self.assertIn("OK 1 1", lines)
                self.assertIn("OK 65535 65535", lines)
                self.assertIn("BAD 00000", lines)
                self.assertIn("BAD 65536", lines)
        self.assertIn(
            'DISKOVER_PORT="$(diskover_port_normalize "$DISKOVER_PORT")"',
            self.installer,
        )

    # --- behavioral: env parsing + probe host -------------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "diskover_ce_env_value",
                "diskover_port_normalize",
                "diskover_ce_config_host",
                "diskover_ce_config_port",
                "diskover_ce_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "diskover-ce.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nDISKOVER_CE_ENV_FILE="{env_file}"\n'
                + 'DISKOVER_CE_DEFAULT_HOST="127.0.0.1"\n'
                + 'DISKOVER_CE_DEFAULT_PORT="18140"\n'
                + 'printf "host=%s\\n" "$(diskover_ce_config_host)"\n'
                + 'printf "port=%s\\n" "$(diskover_ce_config_port)"\n'
                + 'printf "probe=%s\\n" "$(diskover_ce_probe_host "$(diskover_ce_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "DISKOVER_CE_HOST=127.0.0.1\nDISKOVER_CE_PORT=18140\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18140", "probe": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "DISKOVER_CE_HOST=0.0.0.0\nDISKOVER_CE_PORT=8000\n"
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "8000")
                out = self._run_config_helpers(
                    source, "DISKOVER_CE_HOST=192.168.31.10\nDISKOVER_CE_PORT=18140\n"
                )
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_config_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "DISKOVER_CE_PORT=abc\n",
                "DISKOVER_CE_PORT=99999\n",
                "DISKOVER_CE_PORT=0\n",
                "DISKOVER_CE_PORT=0100000\n",
                "DISKOVER_CE_HOST=not a host\nDISKOVER_CE_PORT=18140\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["port"], "18140")
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_config_parse_quoted_whitespace_and_leading_zero_port(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                'DISKOVER_CE_HOST="192.168.31.10"\nDISKOVER_CE_PORT="19999"\n',
                "DISKOVER_CE_HOST='192.168.31.10'\nDISKOVER_CE_PORT='19999'\n",
                '  DISKOVER_CE_HOST = "192.168.31.10"  \n'
                "\tDISKOVER_CE_PORT=  '19999'  \n",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(
                        out,
                        {
                            "host": "192.168.31.10",
                            "port": "19999",
                            "probe": "192.168.31.10",
                        },
                    )
            with self.subTest(source=name, content="leading-zero port"):
                out = self._run_config_helpers(
                    source, "DISKOVER_CE_HOST=127.0.0.1\nDISKOVER_CE_PORT=08080\n"
                )
                self.assertEqual(out["port"], "8080")

    def test_config_parse_does_not_execute_env_file(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                with tempfile.TemporaryDirectory() as tmp:
                    marker = Path(tmp) / "executed"
                    quoted = shlex.quote(str(marker))
                    content = (
                        f'DISKOVER_CE_HOST="$(touch {quoted})"\n'
                        f"DISKOVER_CE_PORT=`touch {quoted}`\n"
                    )
                    out = self._run_config_helpers(source, content)
                    self.assertFalse(marker.exists())
                    self.assertEqual(
                        out,
                        {"host": "127.0.0.1", "port": "18140", "probe": "127.0.0.1"},
                    )

    # --- behavioral: bounded login probe ------------------------------

    def test_probe_uses_bounded_curl_and_expected_url(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18140/login.php"),
            ("0.0.0.0", "http://127.0.0.1:18140/login.php"),
            ("localhost", "http://127.0.0.1:18140/login.php"),
            ("192.168.31.10", "192.168.31.10:18140/login.php"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "diskover_ce_env_value",
                    "diskover_port_normalize",
                    "diskover_ce_config_host",
                    "diskover_ce_config_port",
                    "diskover_ce_probe_host",
                    "diskover_ce_health_once",
                    "diskover_ce_wait_for_site",
                )
            )
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "diskover-ce.env"
                        env_file.write_text(
                            f"DISKOVER_CE_HOST={host}\nDISKOVER_CE_PORT=18140\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nDISKOVER_CE_ENV_FILE="{env_file}"\n'
                            + 'DISKOVER_CE_DEFAULT_HOST="127.0.0.1"\n'
                            + 'DISKOVER_CE_DEFAULT_PORT="18140"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf "%s\\n" "$@" >> "$curl_args_file";'
                            + " printf '<title>diskover ce</title>\\n200'; }\n"
                            + "diskover_ce_wait_for_site\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertTrue(any(a.startswith("--max-time") for a in args), args)
                    if "--max-time" in args:
                        idx = args.index("--max-time")
                        self.assertEqual(args[idx + 1], "5")
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    def test_health_once_checks_status_and_body_tokens(self) -> None:
        helpers = _extract_function(self.installer, "diskover_ce_health_once")
        for body, code, expected in (
            ("<title>diskover ce login</title>", "200", "yes"),
            ("<title>diskover ce login</title>", "500", "no"),
            ("<title>other</title>", "200", "no"),
        ):
            script = (
                helpers
                + "\ncurl() { printf '%s\\n%s' "
                + shlex.quote(body)
                + " "
                + shlex.quote(code)
                + "; }\n"
                + "if diskover_ce_health_once http://127.0.0.1:18140/login.php; "
                + "then echo yes; else echo no; fi\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                result.stdout.strip(), expected, (body, code, result.stdout)
            )

    # --- behavioral: env seeding --------------------------------------

    def _run_seed(
        self, *, existing: str | None, host: str = "127.0.0.1", port: str = "18140"
    ) -> tuple[str, int, int, int]:
        helper = _extract_function(self.installer, "diskover_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opt" / "diskover-ce" / "diskover-ce.env"
            var_dir = Path(tmp) / "opt" / "diskover-ce" / "var" / "diskover-ce"
            if existing is not None:
                env_file.parent.mkdir(parents=True)
                env_file.write_text(existing)
                env_file.chmod(0o644)
            script = (
                helper
                + f'\ndiskover_seed_env "{env_file}" "{host}" "{port}" "{var_dir}"\n'
                + 'cat "$1"\n'
            )
            proc = subprocess.run(
                ["bash", "-c", script, "bash", str(env_file)],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            content = proc.stdout
            env_mode = env_file.stat().st_mode & 0o777
            dir_mode = env_file.parent.stat().st_mode & 0o777
            var_mode = var_dir.stat().st_mode & 0o777
        return content, env_mode, dir_mode, var_mode

    def test_seed_env_creates_mode600_non_secret_file(self) -> None:
        content, env_mode, dir_mode, var_mode = self._run_seed(existing=None)
        self.assertEqual(env_mode, 0o600)
        self.assertEqual(dir_mode, 0o700)
        self.assertEqual(var_mode, 0o700)
        self.assertIn("DISKOVER_CE_HOST=127.0.0.1", content)
        self.assertIn("DISKOVER_CE_PORT=18140", content)
        self.assertIn("DISKOVER_CE_VAR=", content)
        self.assertIn("/var/diskover-ce", content)
        self.assertIn("DATABASE=", content)
        self.assertIn("/db/diskoverdb.sqlite3", content)
        self.assertIn("ES_HOST=127.0.0.1", content)
        self.assertIn("ES_PORT=9200", content)
        self.assertIn(
            "no generated application secret",
            content.replace("\n", " ").replace("# ", "").lower(),
        )
        for line in content.splitlines():
            if line.startswith("#") or "=" not in line:
                continue
            key = line.split("=", 1)[0]
            self.assertNotRegex(key, r"(SECRET|PASSWORD|PASSWD|TOKEN|API_KEY)")

    def test_seed_env_preserves_existing_file_and_enforces_mode(self) -> None:
        existing = (
            "DISKOVER_CE_HOST=192.168.1.5\nDISKOVER_CE_PORT=19999\n# operator edit\n"
        )
        content, env_mode, _, _ = self._run_seed(
            existing=existing, host="0.0.0.0", port="8000"
        )
        self.assertEqual(content, existing)
        self.assertEqual(env_mode, 0o600)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_bind_vars(self) -> None:
        self.assertIn('NSAPP="diskover-ce"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_diskover_ce_host=", self.ct)
        self.assertIn("export var_diskover_ce_port=", self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)

    def test_no_agent_ready_or_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotRegex(text, r"/(?:home|Users)/[A-Za-z0-9._-]+", name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('DISKOVER_VERSION="${DISKOVER_VERSION:-2.3.5}"', self.installer)
        self.assertIn(
            'tap_pkg_install diskover-ce "$DISKOVER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("diskover-ce-latest", self.installer)
        self.assertIn("diskover-ce-${DISKOVER_VERSION}", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=diskover-ce", self.installer)

    def test_ct_update_uses_per_package_latest_base_and_pinned_version(self) -> None:
        self.assertIn("diskover-ce-latest", self.ct)
        self.assertIn('DISKOVER_CE_DEFAULT_VERSION="2.3.5"', self.ct)
        self.assertIn('local version="$DISKOVER_CE_DEFAULT_VERSION"', self.ct)
        self.assertIn(
            'tap_pkg_update diskover-ce "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("releases-shaped", self.ct)

    def test_php_python_and_elasticsearch8_provisioned(self) -> None:
        deps = self.installer.split("$STD apt install -y")[1].split("msg_ok")[0]
        for package in (
            "php-cli",
            "php-curl",
            "php-mbstring",
            "php-sqlite3",
            "php-xml",
            "python3",
            "ca-certificates",
            "curl",
            "gnupg",
            "zstd",
        ):
            self.assertIn(package, deps)
        self.assertIn("for diskover_php_ext in sqlite3 curl; do", self.installer)
        self.assertIn("setup_deb822_repo", self.installer)
        self.assertIn(
            '"https://artifacts.elastic.co/GPG-KEY-elasticsearch"', self.installer
        )
        self.assertIn('"https://artifacts.elastic.co/packages/8.x/apt"', self.installer)
        self.assertIn("$STD apt install -y elasticsearch", self.installer)
        self.assertIn("network.host: 127.0.0.1", self.installer)
        self.assertIn("discovery.type: single-node", self.installer)
        self.assertIn("xpack.security.enabled: false", self.installer)
        self.assertIn('ES_HEAP="${ES_HEAP:-1g}"', self.installer)
        self.assertIn("-Xms${ES_HEAP}", self.installer)
        self.assertIn("127.0.0.1:9200/_cluster/health", self.installer)
        self.assertIn("--max-time 5", self.installer)

    def test_env_file_stable_outside_keg_and_no_generated_secrets(self) -> None:
        self.assertIn(
            'DISKOVER_CE_ENV_FILE="/opt/diskover-ce/diskover-ce.env"', self.installer
        )
        self.assertIn(
            'DISKOVER_CE_ENV_FILE="/opt/diskover-ce/diskover-ce.env"', self.ct
        )
        self.assertIn(
            'DISKOVER_CE_VAR_DIR="/opt/diskover-ce/var/diskover-ce"', self.installer
        )
        self.assertIn('chmod 600 "$env_file"', self.installer)
        self.assertIn("Existing ${DISKOVER_CE_ENV_FILE} preserved", self.installer)
        self.assertIn("no generated application secret", self.installer)
        # No generated secret exists for Diskover CE; the fixed upstream
        # default login is documented, not generated or printed.
        self.assertNotIn("openssl rand", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotRegex(
                    line,
                    r"\b(DISKOVER_DB_PASS|DB_PASSWORD|API_KEY|AUTH_SECRET|TOKEN)\b",
                )

    def test_launcher_php_relocation_check_fails_closed(self) -> None:
        self.assertIn("DISKOVER_CE_PHP", self.installer)
        self.assertIn("launcher points at nonexistent PHP runtime", self.installer)
        self.assertIn("launcher is missing DISKOVER_CE_PHP", self.installer)
        self.assertIn("refusing to enable a dead service", self.installer)
        self.assertIn(
            "ln -sf /opt/diskover-ce/current/bin/diskover-ce /usr/local/bin/diskover-ce",
            self.installer,
        )

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${DISKOVER_CE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/diskover-ce serve", self.installer)
        self.assertIn(
            "After=network-online.target elasticsearch.service", self.installer
        )
        self.assertIn(
            "Wants=network-online.target elasticsearch.service", self.installer
        )
        self.assertIn("systemctl enable -q diskover-ce", self.installer)
        self.assertIn("UMask=0077", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_login_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/login.php", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("diskover_ce_wait_for_site", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertNotIn('"http://${', text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback diskover-ce", self.ct)
        self.assertIn("diskover_ce_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("diskover_ce_wait_for_site"), 3)
        self.assertIn("tap_pkg_rollback diskover-ce", self.installer)
        self.assertIn("Rollback failed; check journalctl -u diskover-ce", self.ct)

    def test_update_rollback_gated_on_activation_by_this_attempt(self) -> None:
        scenarios = (
            # name, swap current, restart ok, probe ok, expect rollback
            ("restart_fail_no_swap", False, False, True, False),
            ("restart_fail_after_swap", True, False, True, True),
            ("probe_fail_no_swap", False, True, False, False),
            ("probe_fail_after_swap", True, True, False, True),
        )
        for name, swap, restart_ok, probe_ok, expect_rollback in scenarios:
            with self.subTest(scenario=name):
                with UpdaterSandbox("diskover-ce", app_display="Diskover CE") as sb:
                    current_link = sb.rootfs_path("opt/diskover-ce/current")
                    current_link.parent.mkdir(parents=True, exist_ok=True)
                    current_link.symlink_to("versions/2.3.4-linux-x86_64")
                    sb.write_rootfs(
                        "opt/diskover-ce/diskover-ce.env",
                        "DISKOVER_CE_HOST=127.0.0.1\nDISKOVER_CE_PORT=18140\n",
                    )
                    tap_func = sb.state_dir / "tap-pkg.func"
                    tap_func.write_text(
                        "tap_pkg_update() {\n"
                        '  if [[ "${UPDATE_FAIL:-0}" == "1" ]]; then return 1; fi\n'
                        '  if [[ "${UPDATE_SWAP:-1}" == "1" ]]; then\n'
                        '    ln -sfn "$NEW_TARGET" "$CURRENT_LINK"\n'
                        "  fi\n"
                        "  return 0\n"
                        "}\n"
                        "tap_pkg_rollback() { echo ROLLBACK_HELPER_CALLED; return 0; }\n",
                        encoding="utf-8",
                    )
                    if not restart_ok:
                        sb.set_rules("systemctl", [{"match": "restart", "exit": 1}])
                    update_body = sb.rewrite(
                        extract_update_function(self.ct),
                        extra={
                            "/usr/local/lib/heretek/tap-pkg.func": str(tap_func),
                            "/usr/local/bin/diskover-ce": str(
                                sb.rootfs_path("usr/local/bin/diskover-ce")
                            ),
                        },
                    )
                    stub_helpers = (
                        'diskover_ce_rollback_and_probe() { echo ROLLBACK_CALLED; }\n'
                        "diskover_ce_wait_for_site() {\n"
                        '  [[ "${PROBE_OK:-1}" == "1" ]]\n'
                        "}\n"
                        'DISKOVER_CE_DEFAULT_VERSION="2.3.5"\n'
                        'DISKOVER_CE_ENV_FILE="'
                        + str(sb.rootfs_path("opt/diskover-ce/diskover-ce.env"))
                        + '"\n'
                    )
                    driver = sb.write_driver(
                        update_body, preamble=sb.preamble(extra=stub_helpers)
                    )
                    result = sb.run(
                        driver,
                        env_extra={
                            "CURRENT_LINK": str(current_link),
                            "NEW_TARGET": "versions/2.3.5-linux-x86_64",
                            "UPDATE_SWAP": "1" if swap else "0",
                            "PROBE_OK": "1" if probe_ok else "0",
                            "TAP_ARCH": "linux-x86_64",
                        },
                    )
                    self.assertEqual(result.returncode, 1, result.stderr)
                    if expect_rollback:
                        self.assertIn("ROLLBACK_CALLED", result.stdout)
                        self.assertIn("rolling back", result.stderr)
                    else:
                        self.assertNotIn("ROLLBACK_CALLED", result.stdout)
                        self.assertIn(
                            "current version unchanged, not rolling back",
                            result.stderr,
                        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "diskover-ce")
        self.assertEqual(self.meta["name"], "Diskover CE")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18140)
        self.assertEqual(self.meta["config_path"], "/opt/diskover-ce/diskover-ce.env")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(
            self.meta["default_credentials"],
            {"username": "diskover", "password": "darkdata"},
        )
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/diskover-ce.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("diskover", notes)
        self.assertIn("darkdata", notes)
        self.assertIn("Settings -> Profile -> Change Password", notes)
        self.assertIn("Elasticsearch 8.x", notes)
        self.assertIn("127.0.0.1:18140", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("2.3.5", notes)
        self.assertIn("releases-shaped", notes)
        self.assertIn("fails closed", notes)
        self.assertIn("Apache-2.0", notes)
        self.assertIn("PHP built-in", notes)


if __name__ == "__main__":
    unittest.main()
