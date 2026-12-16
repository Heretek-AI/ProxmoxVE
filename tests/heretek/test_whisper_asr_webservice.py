#!/usr/bin/env python3
"""Regression tests for the Whisper ASR Webservice LXC installer (issue #329).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install`` pinned to 2.0.1 from the per-package
    whisper-asr-webservice-latest release and fails closed until the
    artifact is published,
  * CPython 3.12 is provisioned via setup_uv and uv >= 0.13.7 is
    required before the package is installed or updated,
  * the editable env file and the launcher's API key file are created
    mode 0600 outside the versioned tap keg, the key is generated once
    and never printed, and an existing env/key file is preserved,
  * host/port validation accepts only loopback/wildcard/IPv4 binds and
    ports 1-65535,
  * install and update gate on a bounded ``GET /health`` probe and the
    update rolls back when restart or probe fails.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "whisper-asr-webservice-install.sh"
CT = REPO_ROOT / "ct" / "whisper-asr-webservice.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "whisper-asr-webservice.json"

FIRST_LINES = [
    "#!/usr/bin/env bash",
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
    '_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"',
]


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


class WhisperAsrWebserviceInstallerTests(unittest.TestCase):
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

    # --- structural: ct script header and overrides -------------------

    def test_ct_first_three_lines_and_slug(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[:3], FIRST_LINES)
        self.assertIn('NSAPP="whisper-asr-webservice"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('APP="Whisper ASR Webservice"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn("export var_whisper_asr_webservice_host=", self.ct)
        self.assertIn("export var_whisper_asr_webservice_port=", self.ct)

    def test_install_header_and_core_idiom(self) -> None:
        lines = self.installer.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        for token in (
            "color",
            "verb_ip6",
            "catch_errors",
            "setting_up_container",
            "network_check",
            "update_os",
        ):
            self.assertIn(f"\n{token}\n", self.installer)

    # --- structural: tap package pin and fail-closed ------------------

    def test_tap_package_pin_and_release_base(self) -> None:
        self.assertIn(
            'WHISPER_ASR_VERSION="${WHISPER_ASR_VERSION:-2.0.1}"', self.installer
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        release = (
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/"
            "whisper-asr-webservice-latest"
        )
        self.assertIn(release, self.installer)
        self.assertIn(release, self.ct)
        self.assertIn(
            'tap_pkg_install whisper-asr-webservice "$WHISPER_ASR_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertNotIn(
            "tap_pkg_install whisper-asr-webservice latest", self.installer
        )
        self.assertRegex(
            self.installer,
            r"if ! tap_pkg_install whisper-asr-webservice.*?then\s*\n\s*msg_error .*\n\s*exit 1",
        )
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func",
            self.installer,
        )

    def test_updater_pins_exact_version_and_rolls_back(self) -> None:
        self.assertRegex(
            self.ct,
            r'tap_pkg_update whisper-asr-webservice 2\.0\.1 "\$\{TAP_ARCH:-linux-x86_64\}"',
        )
        self.assertNotRegex(self.ct, r"tap_pkg_update whisper-asr-webservice latest")
        self.assertIn(
            "current_before=$(readlink /opt/whisper-asr-webservice/current", self.ct
        )
        self.assertIn(
            "current_after=$(readlink /opt/whisper-asr-webservice/current", self.ct
        )
        self.assertIn("whisper_asr_rollback_and_probe", self.ct)
        self.assertIn("tap_pkg_rollback whisper-asr-webservice", self.ct)
        self.assertRegex(
            self.ct,
            r"(?s)systemctl restart whisper-asr-webservice.*?whisper_asr_wait_for_health 180",
        )

    def test_runtime_tool_checks(self) -> None:
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn(
            'ln -sf "$whisper_asr_python_bin" /usr/local/bin/python3.12', self.installer
        )
        self.assertIn("whisper_asr_uv_version_supported", self.installer)
        self.assertIn("whisper_asr_uv_version_supported", self.ct)
        self.assertIn("python3.12", self.ct)
        self.assertIn("uv >= 0.13.7", self.installer)
        self.assertIn("uv >= 0.13.7", self.ct)

    def test_probe_is_bounded_and_uses_de_tainted_url(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                self.assertIn("--proto '=http'", text)
                self.assertIn("--proto-redir '=http'", text)
                self.assertIn("--connect-timeout 2 --max-time 5", text)
                self.assertIn("probe_authority=", text)
                self.assertIn('probe_url="${probe_scheme}://${probe_authority}"', text)
                self.assertIn("/health", text)
                self.assertIn("deadline=$((SECONDS + timeout))", text)

    def test_no_scheme_less_ip_port_banner(self) -> None:
        self.assertNotRegex(self.ct, r"\$\{IP\}:[0-9]+")

    # --- behavioral: validators --------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "whisper_asr_host_valid")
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
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if whisper_asr_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "whisper_asr_port_valid")
        script = (
            "msg_error() { :; }\n" + fn + "\nwhile IFS= read -r p; do\n"
            '  if whisper_asr_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        valid = ["1", "18046", "65535", "080"]
        invalid = ["0", "65536", "99999", "abc", "", "-1", "12.5", " 80"]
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

    def test_version_validation(self) -> None:
        fn = _extract_function(self.installer, "whisper_asr_version_valid")
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if whisper_asr_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            "done\n"
        )
        valid = ["2.0.1", "2.0.1-rc1", "0.1.0"]
        invalid = ["latest", "", "../2.0.1", "2.0/1", "-2.0.1", "2.0 1"]
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for v in valid:
            self.assertIn(f"OK {v}", lines)
        for v in invalid:
            self.assertIn(f"BAD {v}", lines)

    def test_uv_version_supported(self) -> None:
        for source in (self.installer, self.ct):
            fn = _extract_function(source, "whisper_asr_uv_version_supported")
            script = fn + (
                "\nwhile IFS= read -r v; do\n"
                '  if whisper_asr_uv_version_supported "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
                "done\n"
            )
            valid = ["0.13.7", "0.13.8", "0.14.0", "0.15.2", "1.0.0"]
            invalid = ["0.13.6", "0.12.9", "0.0.1", "", "garbage", "0.13", "v0.13.7"]
            proc = subprocess.run(
                ["bash", "-c", script],
                input="\n".join(valid + invalid) + "\n",
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            for v in valid:
                self.assertIn(f"OK {v}", lines)
            for v in invalid:
                self.assertIn(f"BAD {v}", lines)

    # --- behavioral: config parsing ----------------------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        names = (
            "whisper_asr_env_value",
            "whisper_asr_config_host",
            "whisper_asr_config_port",
            "whisper_asr_probe_host",
        )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whisper-asr-webservice.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nWHISPER_ASR_ENV_FILE="{env_file}"\n'
                + 'WHISPER_ASR_HOST="127.0.0.1"\n'
                + 'WHISPER_ASR_PORT="18046"\n'
                + 'printf "host=%s\\n" "$(whisper_asr_config_host)"\n'
                + 'printf "port=%s\\n" "$(whisper_asr_config_port)"\n'
                + 'printf "probe=%s\\n" "$(whisper_asr_probe_host "$(whisper_asr_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_custom_and_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "WHISPER_ASR_HOST=127.0.0.1\nWHISPER_ASR_PORT=18046\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18046", "probe": "127.0.0.1"}
                )
                out = self._run_config_helpers(
                    source, "WHISPER_ASR_HOST=192.168.31.10\nWHISPER_ASR_PORT=18446\n"
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["port"], "18446")
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_config_helpers(
                    source, "WHISPER_ASR_HOST=localhost\nWHISPER_ASR_PORT=18446\n"
                )
                self.assertEqual(out["host"], "localhost")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_config_helpers(
                    source, "WHISPER_ASR_HOST=0.0.0.0\nWHISPER_ASR_PORT=18446\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")

    def test_config_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                for content in (
                    "WHISPER_ASR_PORT=abc\n",
                    "WHISPER_ASR_PORT=99999\nWHISPER_ASR_HOST=not a host\n",
                    "WHISPER_ASR_PORT=0\n",
                    "",
                ):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["port"], "18046")
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["probe"], "127.0.0.1")

    # --- behavioral: env seeding -------------------------------------

    def test_seed_env_creates_0600_and_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "whisper_asr_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whisper-asr-webservice.env"
            script = (
                "msg_info() { :; }\nmsg_ok() { :; }\nmsg_error() { :; }\n"
                + fn
                + f'\nWHISPER_ASR_ENV_FILE="{env_file}"\n'
                + f'WHISPER_ASR_VAR_ROOT="{tmp}/var"\n'
                + f'WHISPER_ASR_API_KEY_FILE="{tmp}/var/api_key"\n'
                + 'WHISPER_ASR_HOST="127.0.0.1"\n'
                + 'WHISPER_ASR_PORT="18046"\n'
                + "whisper_asr_seed_env\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            content = env_file.read_text()
            self.assertIn("WHISPER_ASR_HOST=127.0.0.1", content)
            self.assertIn("WHISPER_ASR_PORT=18046", content)
            self.assertIn("ASR_ENGINE=faster_whisper", content)
            self.assertIn("ASR_MODEL=base", content)
            self.assertIn("ASR_DEVICE=cpu", content)
            self.assertIn(f"WHISPER_ASR_VAR={tmp}/var", content)
            self.assertNotIn("API_KEY=", content)

            env_file.write_text(content + "ASR_MODEL=small\n")
            os_chmod = subprocess.run(
                ["chmod", "644", str(env_file)], capture_output=True, text=True
            )
            self.assertEqual(os_chmod.returncode, 0)
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(), content + "ASR_MODEL=small\n")
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

    # --- behavioral: API key generation ------------------------------

    def test_api_key_generated_once_never_printed_and_preserved(self) -> None:
        fn = _extract_function(self.installer, "whisper_asr_ensure_api_key")
        with tempfile.TemporaryDirectory() as tmp:
            var_root = Path(tmp) / "var"
            key_file = var_root / "api_key"
            creds = Path(tmp) / "whisper-asr-webservice-credentials.txt"
            stub_key = "test-only-key-0123456789abcdef"
            script = (
                "msg_info() { :; }\nmsg_ok() { printf '%s\\n' \"$*\"; }\n"
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                f"openssl() {{ printf '%s\\n' '{stub_key}'; }}\n"
                + fn
                + f'\nWHISPER_ASR_VAR_ROOT="{var_root}"\n'
                + f'WHISPER_ASR_API_KEY_FILE="{key_file}"\n'
                + f'WHISPER_ASR_CREDS_FILE="{creds}"\n'
                + "whisper_asr_ensure_api_key\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(stub_key, result.stdout + result.stderr)
            self.assertEqual(key_file.read_text(), stub_key + "\n")
            self.assertEqual(stat.S_IMODE(key_file.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(var_root.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(creds.stat().st_mode), 0o600)
            self.assertIn(f"API_KEY={stub_key}", creds.read_text())

            # Existing key and credentials copy are preserved, never regenerated.
            key_file.write_text("operator-custom-key\n")
            first_creds = creds.read_text()
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(key_file.read_text(), "operator-custom-key\n")
            self.assertEqual(creds.read_text(), first_creds)
            self.assertEqual(stat.S_IMODE(key_file.stat().st_mode), 0o600)

            # An existing empty key file fails closed and is not overwritten.
            key_file.write_text("")
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(key_file.read_text(), "")

    # --- behavioral: health probe ------------------------------------

    def test_health_probe_behavior(self) -> None:
        names = (
            "whisper_asr_env_value",
            "whisper_asr_config_host",
            "whisper_asr_config_port",
            "whisper_asr_probe_host",
            "whisper_asr_health_once",
            "whisper_asr_wait_for_health",
        )
        helpers = "\n".join(_extract_function(self.installer, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whisper-asr-webservice.env"
            env_file.write_text("WHISPER_ASR_HOST=127.0.0.1\nWHISPER_ASR_PORT=18046\n")
            log = Path(tmp) / "curl.log"
            script = (
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                "curl() {\n"
                f'  printf "%s\\n" "$*" >> "{log}"\n'
                '  if [[ "${CURL_STUB_CODE:-200}" == "200" ]]; then\n'
                '    printf \'{"status":"ok"}\\n200\\n\'\n'
                "  else\n"
                '    printf \'{"status":"loading"}\\n503\\n\'\n'
                "  fi\n"
                "}\n"
                + helpers
                + f'\nWHISPER_ASR_ENV_FILE="{env_file}"\n'
                + 'WHISPER_ASR_HOST="127.0.0.1"\n'
                + 'WHISPER_ASR_PORT="18046"\n'
                + 'whisper_asr_wait_for_health 5 && printf "WAIT=ok\\n"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("WAIT=ok", result.stdout)
            logged = log.read_text()
            self.assertIn("--proto =http", logged)
            self.assertIn("--max-time 5", logged)
            self.assertIn("http://127.0.0.1:18046/health", logged)

            # 503 loading response must not pass the probe.
            script_fail = script.replace(
                'whisper_asr_wait_for_health 5 && printf "WAIT=ok\\n"',
                "CURL_STUB_CODE=503\n"
                'if whisper_asr_health_once "http://127.0.0.1:18046/health"; then '
                'printf "HEALTH=wrong\\n"; else printf "HEALTH=rejected\\n"; fi',
            )
            result = self.run_bash(script_fail)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("HEALTH=rejected", result.stdout)

            # Zero timeout is bounded and returns failure immediately.
            script_timeout = script.replace(
                'whisper_asr_wait_for_health 5 && printf "WAIT=ok\\n"',
                'if whisper_asr_wait_for_health 0; then printf "TIMEOUT=fail\\n"; '
                'else printf "TIMEOUT=bounded\\n"; fi',
            )
            result = self.run_bash(script_timeout)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("TIMEOUT=bounded", result.stdout)

    # --- structural: service unit and cron/secrets hygiene ------------

    def test_service_unit_and_setup_order(self) -> None:
        self.assertIn("EnvironmentFile=${WHISPER_ASR_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/whisper-asr-webservice", self.installer)
        self.assertIn("Environment=WHISPER_ASR_ALLOW_ROOT=1", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertNotIn("Environment=API_KEY=", self.installer)
        self.assertLess(
            self.installer.index("/usr/local/bin/whisper-asr-webservice-setup"),
            self.installer.index("systemctl enable -q whisper-asr-webservice"),
        )
        self.assertIn("whisper_asr_wait_for_health", self.installer)
        self.assertIn("/cpu/setup.log", self.installer)

    # --- metadata ----------------------------------------------------

    def test_metadata_fields(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "Whisper ASR Webservice")
        self.assertEqual(meta["slug"], "whisper-asr-webservice")
        self.assertEqual(meta["categories"], [13, 20])
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18046)
        self.assertEqual(
            meta["config_path"],
            "/opt/whisper-asr-webservice/whisper-asr-webservice.env",
        )
        self.assertEqual(
            meta["documentation"], "https://github.com/ahmetoner/whisper-asr-webservice"
        )
        self.assertIsNone(meta["logo"])
        self.assertIsInstance(meta["description"], str)
        self.assertGreater(len(meta["description"]), 100)
        methods = meta["install_methods"]
        self.assertEqual(len(methods), 1)
        method = methods[0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/whisper-asr-webservice.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 2, "ram": 4096, "hdd": 20, "os": "Debian", "version": "13"},
        )
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertEqual(len(meta["notes"]), 5)
        for note in meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})
            self.assertTrue(note["text"].strip())
        joined = "\n".join(note["text"] for note in meta["notes"])
        for needle in (
            "API key",
            "X-API-Key",
            "Authorization: Bearer",
            "mode 0600",
            "TLS",
            "loopback",
            "CPU",
            "ASR_DEVICE=cuda",
            "2.0.1",
            "tap_pkg_update",
            "MIT",
            "whisper-asr-webservice-latest",
        ):
            self.assertIn(needle, joined)
        self.assertNotIn("E2E waiver", joined)


if __name__ == "__main__":
    unittest.main()
