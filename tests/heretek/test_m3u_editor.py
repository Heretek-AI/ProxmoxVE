#!/usr/bin/env python3
"""Regression tests for the M3U Editor LXC installer (issue #338).

Covers the contract the installer/ct scripts must keep:
  * ct first three lines match the fixed core bootstrap; NSAPP is pinned
    so variables() cannot derive a slug that misses the install script;
    host/port/mode overrides are exported;
  * install consumes the homebrew-tap standalone m3u-editor text-keg
    package through tap_pkg_install with pin 0.14.9, per-package
    m3u-editor-latest release base, HTTPS-only curl and fail-closed
    messaging until the artifact is published;
  * Docker Engine + Compose v2 are provisioned via core setup_docker
    (not Linuxbrew); the compose wrapper requires no PHP/Python/Node/
    PostgreSQL packages in the guest;
  * env seeding renders the packaged sample once into mode-0600
    /opt/m3u-editor/m3u-editor.env with generated secrets, prints no
    secret values, preserves an existing file verbatim, and fails closed
    on malformed host/port/mode/version or missing sample;
  * the bounded /up probe targets the env-file bind/port, uses the scheme
    knob and --max-time/--connect-timeout;
  * updates in ct/m3u-editor.sh download/verify (tap_pkg_update) before
    the first stop/restart, pull pinned images, probe /up and roll back
    via tap_pkg_rollback on failure;
  * catalog JSON and e2e waiver registry agree and reflect defaults.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions. Requires bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "m3u-editor-install.sh"
CT = REPO_ROOT / "ct" / "m3u-editor.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "m3u-editor.json"
WAIVERS = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"
ZTNET = REPO_ROOT / "ct" / "ztnet.sh"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` or ``function name() { ... }`` by depth."""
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


class M3uEditorInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, **kwargs) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
            **kwargs,
        )

    # --- behavioral: validators --------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "m3u_editor_host_valid")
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
            '  if m3u_editor_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "m3u_editor_port_valid")
        valid = ["1", "18154", "65535"]
        invalid = ["0", "65536", "-1", "abc", "", "18 154"]
        script = (
            'msg_error() { echo "ERR $*" >&2; }\n'
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if m3u_editor_port_valid APP_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script, input="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_mode_validation(self) -> None:
        fn = _extract_function(self.installer, "m3u_editor_mode_valid")
        script = fn + (
            "\nwhile IFS= read -r m; do\n"
            '  if m3u_editor_mode_valid "$m"; then echo "OK $m"; else echo "BAD $m"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script, input="proxy\naio\nbogus\n\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        self.assertIn("OK proxy", lines)
        self.assertIn("OK aio", lines)
        self.assertIn("BAD bogus", lines)
        self.assertIn("BAD ", lines)

    # --- behavioral: env file seeding/preservation --------------------

    _SAMPLE = (
        "# sample\n"
        "M3U_EDITOR_MODE=__M3U_EDITOR_MODE__\n"
        "M3U_EDITOR_BIND_HOST=__M3U_EDITOR_BIND_HOST__\n"
        "APP_PORT=__APP_PORT__\n"
        "APP_URL=__APP_URL__\n"
        "TZ=Etc/UTC\n"
        "PG_DATABASE=m3ue\n"
        "PG_USER=m3ue\n"
        "PG_PASSWORD=__PG_PASSWORD__\n"
        "REDIS_PASSWORD=__REDIS_PASSWORD__\n"
        "M3U_PROXY_TOKEN=__M3U_PROXY_TOKEN__\n"
    )

    def _seed_helpers(self) -> str:
        return "\n".join(
            _extract_function(self.installer, name)
            for name in ("m3u_editor_render_env", "m3u_editor_seed_env_file")
        )

    def test_seed_env_file_renders_mode600_without_printing_secrets(self) -> None:
        helpers = self._seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample = root / "sample.env"
            sample.write_text(self._SAMPLE, encoding="utf-8")
            env_file = root / "opt" / "m3u-editor" / "m3u-editor.env"
            env_file.parent.mkdir(parents=True)
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nm3u_editor_seed_env_file "{env_file}" "{sample}" '
                '"127.0.0.1" "18154" "proxy" "http://localhost:18154"\n'
                f'stat -c %a "{env_file}"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text(encoding="utf-8")
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            self.assertEqual(result.stdout.splitlines()[-1], "600")
            self.assertIn("M3U_EDITOR_MODE=proxy", content)
            self.assertIn("M3U_EDITOR_BIND_HOST=127.0.0.1", content)
            self.assertIn("APP_PORT=18154", content)
            self.assertIn("APP_URL=http://localhost:18154", content)
            self.assertNotRegex(content, r"__[A-Z_]+__")
            secrets: list[str] = []
            for key in ("PG_PASSWORD", "REDIS_PASSWORD", "M3U_PROXY_TOKEN"):
                match = re.search(rf"^{key}=([0-9a-f]{{64}})$", content, re.MULTILINE)
                self.assertIsNotNone(match, key)
                secrets.append(match.group(1))
            for secret in secrets:
                self.assertNotIn(secret, result.stdout)
                self.assertNotIn(secret, result.stderr)
            self.assertIn("mode 0600, never printed", result.stdout)
            self.assertIn("Generated M3U Editor secrets", result.stdout)

    def test_seed_env_file_honors_mode_host_port_overrides(self) -> None:
        helpers = self._seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample = root / "sample.env"
            sample.write_text(self._SAMPLE, encoding="utf-8")
            env_file = root / "m3u-editor.env"
            script = (
                "msg_info() { :; }\n"
                "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nm3u_editor_seed_env_file "{env_file}" "{sample}" '
                '"192.168.31.10" "18160" "aio" "https://iptv.example.com"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn("M3U_EDITOR_MODE=aio", content)
            self.assertIn("M3U_EDITOR_BIND_HOST=192.168.31.10", content)
            self.assertIn("APP_PORT=18160", content)
            self.assertIn("APP_URL=https://iptv.example.com", content)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

    def test_seed_env_file_preserves_existing_file_verbatim(self) -> None:
        helpers = self._seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample = root / "sample.env"
            sample.write_text(self._SAMPLE, encoding="utf-8")
            env_file = root / "m3u-editor.env"
            existing = "M3U_EDITOR_MODE=proxy\nPG_PASSWORD=preserved-value\n"
            env_file.write_text(existing, encoding="utf-8")
            env_file.chmod(0o644)
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nm3u_editor_seed_env_file "{env_file}" "{sample}" '
                '"127.0.0.1" "18154" "proxy" "http://localhost:18154"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(existing, env_file.read_text(encoding="utf-8"))
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            self.assertIn("preserved; secrets not regenerated", result.stdout)
            self.assertNotIn("Generated M3U Editor secrets", result.stdout)

    def test_seed_env_file_fails_closed_without_sample(self) -> None:
        helpers = self._seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "m3u-editor.env"
            missing = root / "missing.env"
            script = (
                "msg_info() { :; }\n"
                "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nm3u_editor_seed_env_file "{env_file}" "{missing}" '
                '"127.0.0.1" "18154" "proxy" "http://localhost:18154"\n'
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Packaged env sample not found", result.stderr)
            self.assertFalse(env_file.exists())

    # --- behavioral: env parsing + health probe ----------------------

    def _probe_helpers(self) -> str:
        return "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "m3u_editor_env_value",
                "m3u_editor_env_host",
                "m3u_editor_env_port",
                "m3u_editor_probe_host",
                "m3u_editor_wait_for_health",
            )
        )

    def _run_probe(self, bind_host: str, port: str) -> tuple[int, str]:
        helpers = self._probe_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "m3u-editor.env"
            env_file.write_text(
                f"M3U_EDITOR_BIND_HOST={bind_host}\nAPP_PORT={port}\n",
                encoding="utf-8",
            )
            fake_bin = root / "bin"
            fake_bin.mkdir()
            log = root / "curl.log"
            fake_curl = fake_bin / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                'printf "%s\\n" "$*" >> "$CURL_LOG"\n'
                "printf '200'\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            script = (
                "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nM3U_EDITOR_ENV_FILE="{env_file}"\n'
                + 'M3U_EDITOR_HOST="127.0.0.1"\n'
                + 'M3U_EDITOR_PORT="18154"\n'
                + "m3u_editor_wait_for_health\n"
            )
            env = dict(os.environ)
            env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"
            env["CURL_LOG"] = str(log)
            result = subprocess.run(
                ["bash", "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            return result.returncode, (
                log.read_text(encoding="utf-8") if log.exists() else ""
            )

    def test_health_probe_hits_up_with_bounded_loopback_curl(self) -> None:
        code, log = self._run_probe("127.0.0.1", "18154")
        self.assertEqual(code, 0)
        self.assertIn("/up", log)
        self.assertIn("127.0.0.1:18154/up", log)
        self.assertIn("--proto =http", log)
        self.assertIn("--connect-timeout 2", log)
        self.assertIn("--max-time 5", log)
        self.assertIn("--proto-redir =http", log)

    def test_health_probe_maps_wildcard_and_lan_binds(self) -> None:
        code, log = self._run_probe("0.0.0.0", "18154")
        self.assertEqual(code, 0)
        self.assertIn("127.0.0.1:18154/up", log)
        code, log = self._run_probe("192.168.31.10", "18160")
        self.assertEqual(code, 0)
        self.assertIn("192.168.31.10:18160/up", log)
        code, log = self._run_probe("localhost", "18154")
        self.assertEqual(code, 0)
        self.assertIn("127.0.0.1:18154/up", log)

    def test_env_host_port_parse_fallbacks(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "m3u_editor_env_value",
                "m3u_editor_env_host",
                "m3u_editor_env_port",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "m3u-editor.env"
            env_file.write_text(
                "M3U_EDITOR_BIND_HOST=0.0.0.0\nAPP_PORT=18170\n", encoding="utf-8"
            )
            script = (
                helpers
                + f'\nM3U_EDITOR_ENV_FILE="{env_file}"\n'
                + 'M3U_EDITOR_HOST="127.0.0.1"\n'
                + 'M3U_EDITOR_PORT="18154"\n'
                + 'printf "host=%s\\nport=%s\\n" "$(m3u_editor_env_host)" "$(m3u_editor_env_port)"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("host=0.0.0.0", result.stdout)
            self.assertIn("port=18170", result.stdout)
            env_file.write_text(
                "M3U_EDITOR_BIND_HOST=bad host\nAPP_PORT=99999\n", encoding="utf-8"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("host=127.0.0.1", result.stdout)
            self.assertIn("port=18154", result.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        expected = ZTNET.read_text(encoding="utf-8").splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], expected)

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="m3u-editor"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_m3u_editor_host=", self.ct)
        self.assertIn("export var_m3u_editor_port=", self.ct)
        self.assertIn("export var_m3u_editor_mode=", self.ct)
        variables = self.ct.index("\nvariables\n")
        pin = self.ct.index('NSAPP="m3u-editor"')
        self.assertLess(variables, pin)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    def test_scripts_are_valid_bash(self) -> None:
        for path in (CT, INSTALLER):
            result = subprocess.run(
                ["bash", "-n", str(path)],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        updater = _extract_function(self.ct, "update_script")
        result = subprocess.run(
            ["bash", "-n"],
            input=updater,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    # --- structural: installer ---------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'M3U_EDITOR_VERSION="${M3U_EDITOR_VERSION:-0.14.9}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install m3u-editor "$M3U_EDITOR_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("m3u-editor-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=m3u-editor", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )

    def test_docker_provisioned_and_no_bundled_runtime_packages(self) -> None:
        self.assertIn("setup_docker", self.installer)
        self.assertIn("docker compose version", self.installer)
        self.assertIn("zstd", self.installer)
        self.assertIn("ca-certificates", self.installer)
        self.assertNotIn("Linuxbrew", self.installer.replace("no Linuxbrew", ""))
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn(
            'M3U_EDITOR_ENV_FILE="/opt/m3u-editor/m3u-editor.env"', self.installer
        )
        self.assertIn('chmod 600 "$M3U_EDITOR_ENV_FILE"', self.installer)
        self.assertIn("preserved; secrets not regenerated", self.installer)
        self.assertIn("mode 0600, never printed", self.installer)
        secret_vars = (
            "token",
            "pg_password",
            "redis_password",
            "M3U_PROXY_TOKEN",
            "PG_PASSWORD",
            "REDIS_PASSWORD",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        self.assertIn("umask 077", self.installer)
        self.assertIn(
            'M3U_EDITOR_SAMPLE_ENV="/opt/m3u-editor/current/share/m3u-editor/m3u-editor.env.example"',
            self.installer,
        )

    def test_service_wiring_and_bounded_probe(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/up", text, name)
            self.assertIn("SECONDS + 300", text, name)
            self.assertIn("m3u_editor_wait_for_health", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--max-time 5", text, name)
        self.assertIn("Type=oneshot", self.installer)
        self.assertIn("RemainAfterExit=yes", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/m3u-editor up", self.installer)
        self.assertIn("ExecStop=/usr/local/bin/m3u-editor down", self.installer)
        self.assertIn("Requires=docker.service", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn(
            "ln -sfn /opt/m3u-editor/current/bin/m3u-editor /usr/local/bin/m3u-editor",
            self.installer,
        )
        self.assertIn("systemctl enable -q m3u-editor", self.installer)
        self.assertIn("systemctl restart m3u-editor", self.installer)
        self.assertIn("/usr/local/bin/m3u-editor pull", self.installer)
        self.assertNotIn("wait -n", self.installer)
        self.assertNotIn("wait -n", self.ct)
        # Systemd heredoc delimiter must stay at column 0.
        self.assertIn("\nEOF\n", self.installer)

    # --- structural: updater -----------------------------------------

    def test_ct_update_pin_pull_probe_rollback_order(self) -> None:
        updater = _extract_function(self.ct, "update_script")
        self.assertIn("m3u-editor-latest", updater)
        self.assertIn('local version="0.14.9"', updater)
        self.assertIn(
            'tap_pkg_update m3u-editor "$version" "${TAP_ARCH:-linux-x86_64}"',
            updater,
        )
        update_pos = updater.index("tap_pkg_update m3u-editor")
        pull_pos = updater.index("/usr/local/bin/m3u-editor pull")
        restart_pos = updater.index("systemctl restart m3u-editor")
        probe_pos = updater.index("if m3u_editor_wait_for_health; then")
        rollback_pos = updater.index("m3u_editor_rollback_and_probe", probe_pos)
        self.assertLess(update_pos, pull_pos)
        self.assertLess(pull_pos, restart_pos)
        self.assertLess(restart_pos, probe_pos)
        self.assertLess(probe_pos, rollback_pos)
        self.assertIn("tap_pkg_rollback m3u-editor", self.ct)
        self.assertIn("rolling the tap package back before any restart", updater)
        self.assertIn("rollback", updater.lower())
        self.assertIn("per-package releases schema", updater)
        # Rollback helper is defined before update_script and restarts/probes.
        helper = _extract_function(self.ct, "m3u_editor_rollback_and_probe")
        self.assertIn("tap_pkg_rollback m3u-editor", helper)
        self.assertIn("systemctl restart m3u-editor", helper)
        self.assertIn("m3u_editor_wait_for_health", helper)

    # --- structural: metadata + waiver registry ----------------------

    def test_catalog_metadata(self) -> None:
        self.assertEqual(self.meta["name"], "M3U Editor")
        self.assertEqual(self.meta["slug"], "m3u-editor")
        self.assertEqual(self.meta["type"], "ct")
        self.assertIs(self.meta["updateable"], True)
        self.assertIs(self.meta["privileged"], False)
        self.assertEqual(self.meta["interface_port"], 18154)
        self.assertEqual(self.meta["config_path"], "/opt/m3u-editor/m3u-editor.env")
        self.assertEqual(
            self.meta["documentation"], "https://github.com/m3ue/m3u-editor"
        )
        self.assertEqual(self.meta["website"], "https://m3ue.sparkison.dev")
        self.assertIn(13, self.meta["categories"])
        self.assertIn(3, self.meta["categories"])
        self.assertEqual(
            self.meta["default_credentials"], {"username": "admin", "password": "admin"}
        )
        methods = self.meta["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["script"], "ct/m3u-editor.sh")
        resources = methods[0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for token in (
            "admin / admin",
            "/opt/m3u-editor/m3u-editor.env",
            "mode 0600",
            "127.0.0.1:18154",
            "0.0.0.0:36400",
            "TLS reverse proxy",
            "CC BY-NC-SA 4.0",
            "Docker",
            "0.14.9",
            "5.3",
            "sparkison/m3u-editor:0.14.9",
            "releases-shaped manifest",
            "E2E waiver",
        ):
            self.assertIn(token, notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning", "error", "success"})

    def test_e2e_waiver_registry_matches_catalog(self) -> None:
        registry = json.loads(WAIVERS.read_text(encoding="utf-8"))
        entries = [w for w in registry["waivers"] if w["app"] == "m3u-editor"]
        self.assertEqual(len(entries), 1)
        entry = entries[0]
        notes = [n["text"] for n in self.meta["notes"] if "E2E waiver" in n["text"]]
        self.assertEqual(len(notes), 1)
        self.assertEqual(entry["waiver_note"], notes[0])
        self.assertEqual(entry["script"], "ct/m3u-editor.sh")
        self.assertEqual(entry["type"], "ct")
        self.assertEqual(entry["reason_class"], "docker-nesting")
        self.assertEqual(entry["catalog_note"], "frontend/public/json/m3u-editor.json")
        self.assertEqual(entry["owner"], "BillyOutlast")
        self.assertEqual(entry["expires_at"], "2027-06-14")


if __name__ == "__main__":
    unittest.main()
