#!/usr/bin/env python3
"""Regression tests for the ISC Kea DHCP + Stork LXC installer (#334).

Covers the contracts for this native-package combined installer:

- ct first three lines match the fixed Heretek template and NSAPP is pinned
  after variables() for the spaced APP name;
- installer uses ISC's official Cloudsmith apt repositories (kea-3-2 and
  stork) with fingerprint-verified signing keys, exact candidate pins, and
  no homebrew-tap standalone claim (tap PR #236 documented Kea/Stork as
  BLOCKER);
- host/port validation, env-file parsing defaults, secret generation and
  preservation (mode 0600, never printed), idempotent env patching;
- Kea DHCPv4/DHCPv6 configs are seeded only when absent, parse as valid JSON,
  load Stork host_cmds/subnet_cmds hooks, expose loopback direct APIs, and
  define no active subnet;
- update_script fetches and validates before stopping anything, stops only
  previously active services, upgrades with --force-confold, restarts active
  services, and re-probes the loopback APIs and Stork HTTP endpoint;
- catalog metadata shape/resources/port/notes and no unbounded loopback
  probes or remote pipes to a shell.

Behavioral tests extract functions and run them under bash; stdlib only.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "isc-kea-dhcp-stork.sh"
INSTALL_PATH = REPO_ROOT / "install" / "isc-kea-dhcp-stork-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "isc-kea-dhcp-stork.json"

KEA_FPR = "360D0B03DFE219DB0F9FEA4C720DD962343B440F"
STORK_FPR = "7AB5064B08F069A1A5CC500C77F64EC28053D1FB"


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        if len(out) > 1 and line == "}":
            break
    return "\n".join(out)


def _extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + 3
    return text[start:end]


def _extract_seed_config(text: str, path: str) -> str:
    marker = f"cat <<'EOF' >{path}\n"
    start = text.index(marker) + len(marker)
    end = text.index("\nEOF\n", start)
    return text[start:end] + "\n"


def _strip_json_comments(seed: str) -> str:
    return "\n".join(
        line for line in seed.splitlines() if not line.lstrip().startswith("//")
    )


class CtTemplateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = _read(CT_PATH)
        cls.install = _read(INSTALL_PATH)
        cls.lines = cls.ct.splitlines()

    def test_first_three_lines_match_ztnet_template(self) -> None:
        ztnet = _read(REPO_ROOT / "ct" / "ztnet.sh").splitlines()[:3]
        self.assertEqual(self.lines[:3], ztnet)
        self.assertIn("--proto '=https'", self.lines[4])
        self.assertIn("--proto-redir '=https'", self.lines[4])
        self.assertIn("--tlsv1.2", self.lines[4])

    def test_nsapp_pinned_after_variables(self) -> None:
        variables_at = self.ct.index("\nvariables\n")
        nsapp_at = self.ct.index('NSAPP="isc-kea-dhcp-stork"')
        self.assertGreater(nsapp_at, variables_at)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)

    def test_ct_defaults_and_exported_overrides(self) -> None:
        for needle in (
            'var_os="${var_os:-debian}"',
            'var_version="${var_version:-13}"',
            'var_unprivileged="${var_unprivileged:-1}"',
            'var_cpu="${var_cpu:-2}"',
            'var_ram="${var_ram:-2048}"',
            'var_disk="${var_disk:-12}"',
            'export var_isc_kea_dhcp_stork_host="${var_isc_kea_dhcp_stork_host:-}"',
            'export var_isc_kea_dhcp_stork_port="${var_isc_kea_dhcp_stork_port:-}"',
        ):
            self.assertIn(needle, self.ct)
            self.assertNotIn(needle, self.install)

    def test_no_ascii_banner_art(self) -> None:
        for ch in ("█", "▄", "╭", "╰", "╔"):
            self.assertNotIn(ch, self.ct)
            self.assertNotIn(ch, self.install)

    def test_bash_syntax_and_json(self) -> None:
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        json.loads(_read(JSON_PATH))


class ValidationBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = _read(INSTALL_PATH)
        cls.helpers = "\n".join(
            _extract_function(cls.install, name)
            for name in ("kea_stork_host_valid", "kea_stork_port_valid")
        )

    def _run(self, script: str, lines: list[str]) -> list[str]:
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(lines) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.splitlines()

    def test_host_validation(self) -> None:
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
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
        script = (
            "msg_error() { :; }\n" + self.helpers + "\nwhile IFS= read -r h; do\n"
            '  if kea_stork_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        out = self._run(script, valid + invalid)
        for host in valid:
            self.assertIn(f"OK {host}", out)
        for host in invalid:
            self.assertIn(f"BAD {host}", out)

    def test_port_validation(self) -> None:
        valid = ["1", "18155", "65535"]
        invalid = ["0", "65536", "abc", "", "-1", "18155 "]
        script = (
            "msg_error() { :; }\n" + self.helpers + "\nwhile IFS= read -r p; do\n"
            '  if kea_stork_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        out = self._run(script, valid + invalid)
        for port in valid:
            self.assertIn(f"OK {port}", out)
        for port in invalid:
            self.assertIn(f"BAD {port}", out)

    def test_port_collision_guard(self) -> None:
        self.assertIn("STORK_AGENT_PORT", self.install)
        self.assertIn("KEA4_API_PORT", self.install)
        self.assertIn("KEA6_API_PORT", self.install)
        self.assertIn("conflicts with a co-located listener", self.install)


class EnvParsingBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.sources = {
            "install": _read(INSTALL_PATH),
            "ct": _read(CT_PATH),
        }

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "kea_stork_env_value",
                "kea_stork_config_host",
                "kea_stork_config_port",
                "kea_stork_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "server.env"
            config.write_text(config_content, encoding="utf-8")
            script = (
                helpers
                + f'\nSTORK_SERVER_ENV="{config}"\n'
                + 'printf "host=%s\\n" "$(kea_stork_config_host)"\n'
                + 'printf "port=%s\\n" "$(kea_stork_config_port)"\n'
                + 'printf "probe=%s\\n" "$(kea_stork_probe_host "$(kea_stork_config_host)")"\n'
            )
            proc = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=60
            )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return dict(
            line.split("=", 1) for line in proc.stdout.splitlines() if "=" in line
        )

    def test_defaults_and_parsed_values(self) -> None:
        for name, source in self.sources.items():
            with self.subTest(source=name):
                default = self._run_config_helpers(source, "")
                self.assertEqual(
                    default,
                    {"host": "127.0.0.1", "port": "18155", "probe": "127.0.0.1"},
                )
                parsed = self._run_config_helpers(
                    source,
                    "STORK_REST_HOST=192.168.31.10\nSTORK_REST_PORT=18155\n",
                )
                self.assertEqual(
                    parsed,
                    {
                        "host": "192.168.31.10",
                        "port": "18155",
                        "probe": "192.168.31.10",
                    },
                )
                wildcard = self._run_config_helpers(
                    source,
                    "STORK_REST_HOST=0.0.0.0\nSTORK_REST_PORT=19000\n",
                )
                self.assertEqual(wildcard["host"], "0.0.0.0")
                self.assertEqual(wildcard["probe"], "127.0.0.1")

    def test_malformed_values_fall_back(self) -> None:
        for name, source in self.sources.items():
            with self.subTest(source=name):
                for content in (
                    "STORK_REST_HOST=not a host\nSTORK_REST_PORT=abc\n",
                    "STORK_REST_PORT=99999\n",
                    "STORK_REST_PORT=0\n",
                ):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["port"], "18155")
                    self.assertEqual(out["probe"], "127.0.0.1")


class EnvSetBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        install = _read(INSTALL_PATH)
        cls.helpers = "\n".join(
            _extract_function(install, name)
            for name in ("kea_stork_env_set", "kea_stork_env_set_default")
        )

    def test_env_set_updates_and_appends_preserving_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "server.env"
            env_file.write_text(
                "# STORK_REST_HOST=\n# STORK_REST_PORT=\nSTORK_DATABASE_PASSWORD=\n",
                encoding="utf-8",
            )
            env_file.chmod(0o600)
            script = (
                self.helpers
                + f'\nFILE="{env_file}"\n'
                + 'kea_stork_env_set "$FILE" STORK_DATABASE_PASSWORD s3cret\n'
                + 'kea_stork_env_set "$FILE" STORK_DATABASE_NAME stork\n'
                + 'kea_stork_env_set_default "$FILE" STORK_REST_HOST 127.0.0.1\n'
                + 'kea_stork_env_set_default "$FILE" STORK_REST_PORT 18155\n'
                + 'kea_stork_env_set_default "$FILE" STORK_REST_PORT 19999\n'
            )
            proc = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=60
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            text = env_file.read_text(encoding="utf-8")
            self.assertIn("STORK_DATABASE_PASSWORD=s3cret", text)
            self.assertIn("STORK_DATABASE_NAME=stork", text)
            self.assertIn("STORK_REST_HOST=127.0.0.1", text)
            self.assertIn("STORK_REST_PORT=18155", text)
            self.assertNotIn("STORK_REST_PORT=19999", text)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("s3cret", proc.stdout + proc.stderr)

    def test_defaults_replace_commented_examples_without_duplicating(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "agent.env"
            env_file.write_text(
                "# STORK_AGENT_SERVER_URL=\n# STORK_AGENT_HOST=\n",
                encoding="utf-8",
            )
            script = (
                self.helpers
                + f'\nFILE="{env_file}"\n'
                + 'kea_stork_env_set_default "$FILE" STORK_AGENT_HOST 127.0.0.1\n'
                + 'kea_stork_env_set_default "$FILE" STORK_AGENT_SERVER_URL http://127.0.0.1:18155\n'
            )
            proc = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=60
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            text = env_file.read_text(encoding="utf-8")
            self.assertEqual(text.count("STORK_AGENT_HOST="), 1)
            self.assertIn("STORK_AGENT_HOST=127.0.0.1", text)
            self.assertIn("STORK_AGENT_SERVER_URL=http://127.0.0.1:18155", text)


class SecretHandlingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = _read(INSTALL_PATH)
        cls.ct = _read(CT_PATH)

    def test_database_password_generated_once_and_preserved(self) -> None:
        self.assertIn(
            'STORK_CRED_FILE="/root/.isc-kea-dhcp-stork-credentials"', self.install
        )
        self.assertIn('if [[ ! -e "${STORK_CRED_FILE}" ]]; then', self.install)
        self.assertIn("openssl rand -hex 32", self.install)
        self.assertIn('chmod 600 "${STORK_CRED_FILE}"', self.install)
        self.assertIn('chmod 600 "${STORK_SERVER_ENV}"', self.install)
        # The password is read back from the preserved file, never
        # regenerated unconditionally, and never echoed/printed.
        self.assertIn(
            'STORK_DB_PASSWORD="$(sed -n \'s/^STORK_DATABASE_PASSWORD=//p\' "${STORK_CRED_FILE}" | head -n 1)"',
            self.install,
        )
        self.assertNotRegex(
            self.install, r"(?:echo|printf)[^\n]*\$\{?STORK_DB_PASSWORD"
        )
        self.assertNotIn('STORK_DB_PASSWORD")', self.install)

    def test_server_env_password_guard_and_agent_loopback_defaults(self) -> None:
        self.assertIn(
            'grep -q "^STORK_DATABASE_PASSWORD=${STORK_DB_PASSWORD}$"', self.install
        )
        self.assertIn(
            "STORK_AGENT_SERVER_URL=http://${STORK_AGENT_URL_HOST}:${ISC_KEA_DHCP_STORK_PORT}",
            self.install,
        )
        self.assertIn('"STORK_AGENT_HOST=127.0.0.1"', self.install)
        self.assertIn('"STORK_AGENT_PORT=${STORK_AGENT_PORT}"', self.install)
        self.assertIn(
            '"STORK_AGENT_PROMETHEUS_KEA_EXPORTER_ADDRESS=127.0.0.1"',
            self.install,
        )
        self.assertIn(
            '"STORK_AGENT_PROMETHEUS_BIND9_EXPORTER_ADDRESS=127.0.0.1"',
            self.install,
        )


class RepoAndPinTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = _read(INSTALL_PATH)
        cls.ct = _read(CT_PATH)

    def test_key_fingerprints_and_urls(self) -> None:
        self.assertIn(KEA_FPR, self.install)
        self.assertIn(STORK_FPR, self.install)
        self.assertIn(
            "https://dl.cloudsmith.io/public/isc/kea-3-2/gpg.720DD962343B440F.key",
            self.install,
        )
        self.assertIn(
            "https://dl.cloudsmith.io/public/isc/stork/gpg.77F64EC28053D1FB.key",
            self.install,
        )
        self.assertIn("gpg --batch", self.install)
        self.assertIn("--show-keys --with-colons", self.install)
        self.assertIn("--dearmor", self.install)
        self.assertIn(
            "/usr/share/keyrings/isc-kea-3-2-archive-keyring.gpg", self.install
        )
        self.assertIn("/usr/share/keyrings/isc-stork-archive-keyring.gpg", self.install)

    def test_cloudsmith_repos_and_candidate_pinning(self) -> None:
        self.assertIn(
            "https://dl.cloudsmith.io/public/isc/kea-3-2/deb/debian", self.install
        )
        self.assertIn(
            "https://dl.cloudsmith.io/public/isc/stork/deb/${STORK_DISTRO}",
            self.install,
        )
        self.assertIn("kea_stork_apt_candidate", self.install)
        for pkg in (
            "isc-kea-dhcp4",
            "isc-kea-dhcp6",
            "isc-kea-hooks",
            "isc-stork-server",
            "isc-stork-agent",
        ):
            self.assertIn(pkg, self.install)
        self.assertIn('kea_install_pkgs+=("${pkg}=${pkg_candidate}")', self.install)
        self.assertIn('stork_install_pkgs+=("${pkg}=${pkg_candidate}")', self.install)
        self.assertIn("apt-cache policy", self.install)
        # Native ISC apt path, not a fabricated homebrew-tap standalone.
        self.assertNotIn("tap_pkg_install", self.install)
        self.assertNotIn("tap_pkg_update", self.ct)
        self.assertIn("tap PR #236", self.install)

    def test_install_source_contract(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertLess(
            self.install.index("COMMUNITY_SCRIPTS_URL="),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for line in self.install.splitlines():
            if line.startswith("source ") and "/dev/stdin" not in line:
                self.fail(f"unexpected direct source in installer: {line}")
        self.assertNotRegex(self.install, r"core/(build|vm-core)\.func")

    def test_external_curls_are_strict_https_and_bounded(self) -> None:
        for path in (CT_PATH, INSTALL_PATH):
            for line in _read(path).splitlines():
                if "curl -" in line and "127.0.0.1" not in line:
                    if "--proto '=http'" in line:
                        continue  # loopback direct-API/UI probe
                    self.assertIn("--proto '=https'", line, f"{path}: {line}")
                    self.assertIn("--proto-redir '=https'", line, f"{path}: {line}")
                    self.assertIn("--tlsv1.2", line, f"{path}: {line}")
                    if "_cs_boot" in line or "core/build.func" in line:
                        continue  # mandated three-line bootstrap template
                    self.assertIn("--max-time", line, f"{path}: {line}")

    def test_no_remote_pipe_to_shell_and_no_plain_public_http(self) -> None:
        for path in (CT_PATH, INSTALL_PATH):
            text = _read(path)
            self.assertNotRegex(text, r"\|\s*(bash|sh)\b")
            for line in text.splitlines():
                if "http://" in line and not line.lstrip().startswith("#"):
                    self.assertTrue(
                        "127.0.0.1" in line
                        or "${" in line
                        or line.lstrip().startswith("printf -v"),
                        f"{path}: non-loopback plain http: {line}",
                    )

    def test_package_versions_and_services_documented(self) -> None:
        for needle in (
            "for pkg in isc-kea-dhcp4 isc-kea-dhcp6 isc-kea-hooks; do",
            "for pkg in isc-stork-server isc-stork-agent; do",
            'KEA4_SERVICE="isc-kea-dhcp4-server"',
            'KEA6_SERVICE="isc-kea-dhcp6-server"',
            'STORK_SERVER_SERVICE="isc-stork-server"',
            'STORK_AGENT_SERVICE="isc-stork-agent"',
        ):
            self.assertIn(needle, self.install)


class ConfigSeedingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = _read(INSTALL_PATH)
        cls.dhcp4 = _strip_json_comments(
            _extract_seed_config(cls.install, "/etc/kea/kea-dhcp4.conf")
        )
        cls.dhcp6 = _strip_json_comments(
            _extract_seed_config(cls.install, "/etc/kea/kea-dhcp6.conf")
        )
        cls.parsed4 = json.loads(cls.dhcp4)
        cls.parsed6 = json.loads(cls.dhcp6)

    def test_dhcp4_seed_shape(self) -> None:
        dhcp4 = self.parsed4["Dhcp4"]
        self.assertNotIn("subnet4", dhcp4)
        self.assertEqual(dhcp4["interfaces-config"]["interfaces"], ["*"])
        self.assertEqual(dhcp4["lease-database"]["type"], "memfile")
        self.assertTrue(dhcp4["lease-database"]["persist"])
        self.assertEqual(dhcp4["lease-database"]["name"], "kea-leases4.csv")
        socket_types = {s["socket-type"] for s in dhcp4["control-sockets"]}
        self.assertEqual(socket_types, {"unix", "http"})
        http = next(s for s in dhcp4["control-sockets"] if s["socket-type"] == "http")
        self.assertEqual(http["socket-address"], "127.0.0.1")
        self.assertEqual(http["socket-port"], 8004)
        hooks = [h["library"] for h in dhcp4["hooks-libraries"]]
        self.assertTrue(hooks[0].endswith("/libdhcp_host_cmds.so"))
        self.assertTrue(hooks[1].endswith("/libdhcp_subnet_cmds.so"))
        self.assertIn('// "subnet4": [', self.install)

    def test_dhcp6_seed_shape(self) -> None:
        dhcp6 = self.parsed6["Dhcp6"]
        self.assertNotIn("subnet6", dhcp6)
        self.assertEqual(dhcp6["interfaces-config"]["interfaces"], ["*"])
        self.assertEqual(dhcp6["lease-database"]["type"], "memfile")
        self.assertTrue(dhcp6["lease-database"]["persist"])
        self.assertEqual(dhcp6["lease-database"]["name"], "kea-leases6.csv")
        http = next(s for s in dhcp6["control-sockets"] if s["socket-type"] == "http")
        self.assertEqual(http["socket-address"], "127.0.0.1")
        self.assertEqual(http["socket-port"], 8006)
        hooks = [h["library"] for h in dhcp6["hooks-libraries"]]
        self.assertTrue(hooks[0].endswith("/libdhcp_host_cmds.so"))
        self.assertTrue(hooks[1].endswith("/libdhcp_subnet_cmds.so"))
        self.assertIn('// "subnet6": [', self.install)

    def test_preexisting_configs_preserved(self) -> None:
        pre4 = self.install.index("KEA4_CONFIG_PREEXISTED")
        pre6 = self.install.index("KEA6_CONFIG_PREEXISTED")
        apt_install = self.install.index('apt-get install -y "${kea_install_pkgs[@]}"')
        self.assertLess(pre4, apt_install)
        self.assertLess(pre6, apt_install)
        self.assertIn('if [[ "${KEA4_CONFIG_PREEXISTED}" != "1" ]]', self.install)
        self.assertIn('if [[ "${KEA6_CONFIG_PREEXISTED}" != "1" ]]', self.install)

    def test_validation_before_restart_and_probe(self) -> None:
        validate4 = self.install.index('kea-dhcp4 -t "$KEA4_CONFIG" >/dev/null 2>&1')
        validate6 = self.install.index('kea-dhcp6 -t "$KEA6_CONFIG" >/dev/null 2>&1')
        restart_at = self.install.index('systemctl restart "$KEA4_SERVICE"')
        probe_at = self.install.index('kea_stork_wait_for_kea_api "$KEA4_API_PORT"')
        self.assertLess(validate4, restart_at)
        self.assertLess(validate6, restart_at)
        self.assertLess(restart_at, probe_at)
        self.assertIn('kea_stork_wait_for_kea_api "$KEA6_API_PORT"', self.install)
        self.assertIn("kea_stork_wait_for_stork_http", self.install)


class ProbeBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = _read(INSTALL_PATH)
        cls.helpers = "\n".join(
            _extract_function(cls.install, name)
            for name in (
                "kea_stork_kea_api_once",
                "kea_stork_stork_http_once",
                "kea_stork_wait_for_kea_api",
            )
        )

    def _run_with_curl(
        self, body: str, curl_script: str
    ) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            curl = bindir / "curl"
            curl.write_text(curl_script, encoding="utf-8")
            curl.chmod(0o755)
            script = self.helpers + "\n" + body
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            return subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
            )

    def test_kea_api_probe_accepts_result_zero_and_rejects_error(self) -> None:
        ok = self._run_with_curl(
            "kea_stork_kea_api_once 8004 && echo OK || echo BAD",
            '#!/usr/bin/env bash\nprintf \'%s\\n\' \'{"result": 0, "text": "3.2.1"}\'\n',
        )
        self.assertIn("OK", ok.stdout)
        bad = self._run_with_curl(
            "kea_stork_kea_api_once 8004 && echo OK || echo BAD",
            "#!/usr/bin/env bash\nprintf '%s\\n' '{\"result\": 1}'\n",
        )
        self.assertIn("BAD", bad.stdout)

    def test_stork_http_probe_uses_curl_exit_status(self) -> None:
        ok = self._run_with_curl(
            "kea_stork_stork_http_once http://127.0.0.1:18155/ && echo OK || echo BAD",
            "#!/usr/bin/env bash\nexit 0\n",
        )
        self.assertIn("OK", ok.stdout)
        bad = self._run_with_curl(
            "kea_stork_stork_http_once http://127.0.0.1:18155/ && echo OK || echo BAD",
            "#!/usr/bin/env bash\nexit 7\n",
        )
        self.assertIn("BAD", bad.stdout)

    def test_probes_are_bounded(self) -> None:
        for line in self.helpers.splitlines():
            if "curl " in line:
                self.assertIn("--max-time", line, line)
                self.assertIn("--connect-timeout", line, line)


class UpdateScriptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = _read(CT_PATH)
        cls.update = _extract_update_script(cls.ct)

    def test_update_order_and_keyring_gate(self) -> None:
        update = self.update
        keyring_gate = update.index(
            'if [[ ! -f "$KEA_KEYRING" || ! -f "$STORK_KEYRING" ]]'
        )
        apt_update = update.index("apt-get update")
        download = update.index("--download-only")
        validate4 = update.index('kea-dhcp4 -t "$KEA4_CONFIG"')
        validate6 = update.index('kea-dhcp6 -t "$KEA6_CONFIG"')
        stop = update.index("systemctl stop")
        upgrade = update.index("--force-confold")
        self.assertLess(keyring_gate, apt_update)
        self.assertLess(apt_update, download)
        self.assertLess(download, validate4)
        self.assertLess(validate4, stop)
        self.assertLess(validate6, stop)
        self.assertLess(stop, upgrade)
        self.assertIn("was_active_kea4", update)
        self.assertIn("was_active_kea6", update)
        self.assertIn("was_active_stork_server", update)
        self.assertIn("was_active_stork_agent", update)
        self.assertIn("--only-upgrade", update)

    def test_update_restarts_and_reprobes_after_upgrade(self) -> None:
        update = self.update
        upgrade = update.index("--force-confold")
        restart4 = update.index('systemctl start "$KEA4_SERVICE"')
        restart6 = update.index('systemctl start "$KEA6_SERVICE"')
        restart_server = update.index('systemctl start "$STORK_SERVER_SERVICE"')
        restart_agent = update.index('systemctl start "$STORK_AGENT_SERVICE"')
        probe4 = update.index("kea_stork_wait_for_kea_api 8004")
        probe6 = update.index("kea_stork_wait_for_kea_api 8006")
        probe_server = update.index("kea_stork_wait_for_stork_http")
        for idx in (restart4, restart6, restart_server, restart_agent):
            self.assertGreater(idx, upgrade)
        self.assertGreater(probe4, restart4)
        self.assertGreater(probe6, restart6)
        self.assertGreater(probe_server, restart_server)
        self.assertIn("Updated successfully!", update)

    def test_no_tap_package_update_flow(self) -> None:
        self.assertNotIn("tap_pkg_update", self.update)
        self.assertNotIn("tap_pkg_rollback", self.update)

    def _run_update(
        self,
        *,
        active: bool = True,
        download_fails: bool = False,
        remove_keyring: bool = False,
    ) -> tuple[int, list[str]]:
        function_src = self.update
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp)
            bindir = sandbox / "bin"
            bindir.mkdir(parents=True)
            etc = sandbox / "etc"
            (etc / "kea").mkdir(parents=True)
            (etc / "stork").mkdir(parents=True)
            (etc / "apt" / "sources.list.d").mkdir(parents=True)
            (etc / "kea" / "kea-dhcp4.conf").write_text("{}", encoding="utf-8")
            (etc / "kea" / "kea-dhcp6.conf").write_text("{}", encoding="utf-8")
            (etc / "stork" / "server.env").write_text(
                "STORK_REST_HOST=127.0.0.1\nSTORK_REST_PORT=18155\n",
                encoding="utf-8",
            )
            (etc / "stork" / "agent.env").write_text(
                "STORK_AGENT_HOST=127.0.0.1\n", encoding="utf-8"
            )
            (etc / "os-release").write_text(
                "ID=debian\nVERSION_CODENAME=trixie\n", encoding="utf-8"
            )
            keyrings = sandbox / "keyrings"
            keyrings.mkdir()
            kea_keyring = keyrings / "isc-kea-3-2-archive-keyring.gpg"
            stork_keyring = keyrings / "isc-stork-archive-keyring.gpg"
            if not remove_keyring:
                kea_keyring.write_bytes(b"fake-kea-keyring")
                stork_keyring.write_bytes(b"fake-stork-keyring")

            replacements = {
                "/usr/share/keyrings/isc-kea-3-2-archive-keyring.gpg": str(kea_keyring),
                "/usr/share/keyrings/isc-stork-archive-keyring.gpg": str(stork_keyring),
                "/etc/kea/kea-dhcp4.conf": str(etc / "kea" / "kea-dhcp4.conf"),
                "/etc/kea/kea-dhcp6.conf": str(etc / "kea" / "kea-dhcp6.conf"),
                "/etc/stork/server.env": str(etc / "stork" / "server.env"),
                "/etc/stork/agent.env": str(etc / "stork" / "agent.env"),
                "/etc/apt/sources.list.d/isc-kea-3-2.list": str(
                    etc / "apt" / "sources.list.d" / "isc-kea-3-2.list"
                ),
                "/etc/apt/sources.list.d/isc-stork.sources": str(
                    etc / "apt" / "sources.list.d" / "isc-stork.sources"
                ),
                "/etc/os-release": str(etc / "os-release"),
            }
            for old in sorted(replacements, key=len, reverse=True):
                function_src = function_src.replace(old, replacements[old])

            stubs = {
                "systemctl": (
                    "#!/usr/bin/env bash\n"
                    'printf "systemctl %s\\n" "$*" >> "$CALL_LOG"\n'
                    'if [[ " $* " == *" is-active "* ]]; then\n'
                    '  [[ "${FAKE_ACTIVE:-0}" == "1" ]]\n'
                    "  exit $?\n"
                    "fi\n"
                    "exit 0\n"
                ),
                "apt-get": (
                    "#!/usr/bin/env bash\n"
                    'printf "apt-get %s\\n" "$*" >> "$CALL_LOG"\n'
                    'if [[ " $* " == *" --download-only "* && "${FAKE_DL_FAIL:-0}" == "1" ]]; then\n'
                    "  exit 1\n"
                    "fi\n"
                    "exit 0\n"
                ),
                "dpkg-query": (
                    "#!/usr/bin/env bash\n"
                    'if [[ " $* " == *"Status"* ]]; then\n'
                    "  printf 'install ok installed\\n'\n"
                    "else\n"
                    "  printf '3.2.1-test\\n'\n"
                    "fi\n"
                ),
                "kea-dhcp4": (
                    "#!/usr/bin/env bash\n"
                    'printf "kea-dhcp4 %s\\n" "$*" >> "$CALL_LOG"\n'
                    "exit 0\n"
                ),
                "kea-dhcp6": (
                    "#!/usr/bin/env bash\n"
                    'printf "kea-dhcp6 %s\\n" "$*" >> "$CALL_LOG"\n'
                    "exit 0\n"
                ),
            }
            for name, body in stubs.items():
                stub = bindir / name
                stub.write_text(body, encoding="utf-8")
                stub.chmod(0o755)

            log = sandbox / "calls.log"
            harness = sandbox / "harness.sh"
            harness.write_text(
                "#!/usr/bin/env bash\n"
                "set -Ee\n"
                "trap 'exit 1' ERR\n"
                f'export CALL_LOG="{log}"\n'
                'APP="ISC Kea DHCP + Stork"\n'
                'STD=""\n'
                "YW=''\n"
                f'STORK_SERVER_ENV="{etc / "stork" / "server.env"}"\n'
                f'STORK_AGENT_ENV="{etc / "stork" / "agent.env"}"\n'
                f'KEA4_CONFIG="{etc / "kea" / "kea-dhcp4.conf"}"\n'
                f'KEA6_CONFIG="{etc / "kea" / "kea-dhcp6.conf"}"\n'
                f'KEA_KEYRING="{kea_keyring}"\n'
                f'STORK_KEYRING="{stork_keyring}"\n'
                'KEA4_SERVICE="isc-kea-dhcp4-server"\n'
                'KEA6_SERVICE="isc-kea-dhcp6-server"\n'
                'STORK_SERVER_SERVICE="isc-stork-server"\n'
                'STORK_AGENT_SERVICE="isc-stork-agent"\n'
                "header_info() { :; }\n"
                "check_container_storage() { :; }\n"
                "check_container_resources() { :; }\n"
                'msg_info() { printf "INFO %s\\n" "$*"; }\n'
                'msg_ok() { printf "OK %s\\n" "$*"; }\n'
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                "msg_custom() { :; }\n"
                "kea_stork_config_port() { printf '18155\\n'; }\n"
                'kea_stork_wait_for_kea_api() { printf "PROBE_KEA %s\\n" "$1" >> "$CALL_LOG"; return "${FAKE_PROBE_FAIL:-0}"; }\n'
                'kea_stork_wait_for_stork_http() { printf "PROBE_STORK\\n" >> "$CALL_LOG"; return "${FAKE_PROBE_FAIL:-0}"; }\n'
                + function_src
                + "update_script\n",
                encoding="utf-8",
            )
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_ACTIVE"] = "1" if active else "0"
            env["FAKE_DL_FAIL"] = "1" if download_fails else "0"
            result = subprocess.run(
                ["bash", str(harness)],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
                check=False,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            self._last_stderr = result.stderr
            return result.returncode, calls

    def test_active_update_downloads_validates_before_stop(self) -> None:
        rc, calls = self._run_update(active=True)
        self.assertEqual(rc, 0, (calls, getattr(self, "_last_stderr", "")))
        download_at = next(i for i, c in enumerate(calls) if "--download-only" in c)
        stop_at = next(i for i, c in enumerate(calls) if "systemctl stop" in c)
        validate_at = next(
            i for i, c in enumerate(calls) if c.startswith("kea-dhcp4 -t")
        )
        self.assertLess(download_at, stop_at)
        self.assertLess(validate_at, stop_at)
        self.assertTrue(any("--force-confold" in c for c in calls))
        self.assertTrue(any("systemctl start isc-kea-dhcp4-server" in c for c in calls))
        self.assertTrue(any("systemctl start isc-kea-dhcp6-server" in c for c in calls))
        self.assertTrue(any("systemctl start isc-stork-server" in c for c in calls))
        self.assertTrue(any("systemctl start isc-stork-agent" in c for c in calls))
        self.assertIn("PROBE_KEA 8004", calls)
        self.assertIn("PROBE_KEA 8006", calls)
        self.assertIn("PROBE_STORK", calls)

    def test_failed_download_leaves_services_running(self) -> None:
        rc, calls = self._run_update(active=True, download_fails=True)
        self.assertNotEqual(rc, 0)
        self.assertFalse(any("systemctl stop" in c for c in calls), calls)
        self.assertFalse(any("systemctl start" in c for c in calls), calls)

    def test_stopped_services_not_restarted_or_probed(self) -> None:
        rc, calls = self._run_update(active=False)
        self.assertEqual(rc, 0, (calls, getattr(self, "_last_stderr", "")))
        self.assertFalse(any("systemctl stop" in c for c in calls), calls)
        self.assertFalse(any("systemctl start" in c for c in calls), calls)
        self.assertFalse(any(c.startswith("PROBE_") for c in calls), calls)

    def test_missing_keyring_aborts_before_apt(self) -> None:
        rc, calls = self._run_update(active=True, remove_keyring=True)
        self.assertNotEqual(rc, 0)
        self.assertFalse(any(c.startswith("apt-get") for c in calls), calls)


class CatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.catalog = json.loads(_read(JSON_PATH))
        cls.ct = _read(CT_PATH)

    def test_catalog_shape_and_resources(self) -> None:
        self.assertEqual(self.catalog["slug"], "isc-kea-dhcp-stork")
        self.assertEqual(self.catalog["type"], "ct")
        self.assertFalse(self.catalog["privileged"])
        self.assertTrue(self.catalog["updateable"])
        self.assertEqual(self.catalog["interface_port"], 18155)
        self.assertEqual(self.catalog["config_path"], "/etc/stork/server.env")
        self.assertEqual(
            self.catalog["default_credentials"],
            {"username": "admin", "password": "admin"},
        )
        self.assertIn(4, self.catalog["categories"])
        self.assertIn(9, self.catalog["categories"])
        resources = self.catalog["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        for key, var in (("cpu", "var_cpu"), ("ram", "var_ram"), ("hdd", "var_disk")):
            match = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(resources[key], int(match.group(1)), key)
        script = self.catalog["install_methods"][0]["script"]
        self.assertEqual(script, "ct/isc-kea-dhcp-stork.sh")
        self.assertTrue((REPO_ROOT / script).is_file())
        app_vars = {v["name"] for v in self.catalog.get("app_vars", [])}
        self.assertIn("var_isc_kea_dhcp_stork_host", app_vars)
        self.assertIn("var_isc_kea_dhcp_stork_port", app_vars)

    def test_notes_cover_required_operator_guidance(self) -> None:
        text = "\n".join(note["text"] for note in self.catalog["notes"])
        for needle in (
            "admin / admin",
            "TLS",
            "loopback",
            "18155",
            "vmbr",
            "subnet4",
            "subnet6",
            "pgcrypto",
            "mode 0600",
            "/root/.isc-kea-dhcp-stork-credentials",
            "force-confold",
            "tap PR #236",
            "MPL-2.0",
            "E2E waiver",
            "Cloudsmith",
        ):
            self.assertIn(needle, text)
        self.assertIn("Cloudsmith", self.catalog["description"])
        self.assertIn("127.0.0.1:18155", self.catalog["description"])

    def test_e2e_waiver_registry_matches_catalog(self) -> None:
        registry = json.loads(
            _read(REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json")
        )
        waiver = next(
            (w for w in registry["waivers"] if w["app"] == "isc-kea-dhcp-stork"),
            None,
        )
        self.assertIsNotNone(waiver)
        note = next(
            note["text"]
            for note in self.catalog["notes"]
            if "E2E waiver" in note["text"]
        )
        self.assertEqual(waiver["waiver_note"], note)
        self.assertEqual(waiver["script"], "ct/isc-kea-dhcp-stork.sh")
        self.assertEqual(
            waiver["catalog_note"], "frontend/public/json/isc-kea-dhcp-stork.json"
        )


if __name__ == "__main__":
    unittest.main()
