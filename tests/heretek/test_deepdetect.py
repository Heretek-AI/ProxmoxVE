#!/usr/bin/env python3
"""Regression tests for the DeepDetect LXC installer (Heretek-AI/ProxmoxVE#388).

Covers:
  * ct first lines / NSAPP pin and install/catalog pairing,
  * pinned tap install/update of deepdetect 0.30.2 through tap_pkg_install /
    tap_pkg_update with the per-package deepdetect-latest release base and
    fail-closed errors before activation,
  * Python 3.12 + uv provisioning, runtime bootstrap and /opt/deepdetect
    state/env/model paths outside the versioned tap keg,
  * env file seeding/preservation and mode 0600, host/port validation,
  * bounded /info health probe and rollback flow,
  * honest metadata (facade is not upstream C++ dede; Docker-only server).
"""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "deepdetect-install.sh"
CT = REPO_ROOT / "ct" / "deepdetect.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "deepdetect.json"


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


class DeepdetectInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(
        self, script: str, env_extra: dict | None = None
    ) -> subprocess.CompletedProcess:
        import os

        env = dict(os.environ)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60, env=env
        )

    # --- structural contracts ---------------------------------------

    def test_ct_header_and_slug_pin(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertTrue(lines[1].startswith("COMMUNITY_SCRIPTS_URL="))
        self.assertTrue(lines[2].startswith("_cs_boot="))
        self.assertIn('APP="DeepDetect"', self.ct)
        self.assertIn('NSAPP="deepdetect"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('export var_deepdetect_host="${var_deepdetect_host:-}"', self.ct)
        self.assertIn('export var_deepdetect_port="${var_deepdetect_port:-}"', self.ct)
        self.assertIn("function update_script()", self.ct)
        self.assertIn("start\nbuild_container\ndescription", self.ct)
        self.assertIn("motd_ssh\ncustomize\ncleanup_lxc", self.installer)

    def test_install_pins_tap_package_and_fails_closed(self) -> None:
        self.assertIn(
            'DEEPDETECT_VERSION="${DEEPDETECT_VERSION:-0.30.2}"', self.installer
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/deepdetect-latest"',
            self.installer,
        )
        self.assertIn(
            'if ! tap_pkg_install deepdetect "$DEEPDETECT_VERSION" "$TAP_ARCH"; then',
            self.installer,
        )
        self.assertIn("The standalone package must be published first", self.installer)
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn(
            'ln -sf "$deepdetect_python_bin" /usr/local/bin/python3.12', self.installer
        )
        self.assertIn(
            "for deepdetect_cmd in deepdetect deepdetect-serve deepdetect-setup; do",
            self.installer,
        )
        self.assertIn("/opt/deepdetect/current/bin/${deepdetect_cmd}", self.installer)
        self.assertIn(
            'ln -sf "/opt/deepdetect/current/bin/${deepdetect_cmd}" "/usr/local/bin/${deepdetect_cmd}"',
            self.installer,
        )
        self.assertIn(
            'DEEPDETECT_VAR_DIR="${DEEPDETECT_DIR}/var/deepdetect"', self.installer
        )

    def test_ct_update_pin_and_rollback_probe(self) -> None:
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/deepdetect-latest"',
            self.ct,
        )
        self.assertIn('local version="0.30.2"', self.ct)
        self.assertIn(
            'if ! tap_pkg_update deepdetect "$version" "${TAP_ARCH:-linux-x86_64}"; then',
            self.ct,
        )
        self.assertIn("if tap_pkg_rollback deepdetect; then", self.ct)
        self.assertIn("deepdetect_wait_for_health", self.ct)
        self.assertIn("/info", self.ct)
        self.assertIn("127.0.0.1:18144", self.ct)
        self.assertIn('DEEPDETECT_ENV_FILE="/opt/deepdetect/deepdetect.env"', self.ct)
        # The updater fails before touching current when python3.12/uv are missing.
        self.assertIn("command -v python3.12", self.ct)
        self.assertIn("command -v uv", self.ct)
        # Rollback relinks all three launchers.
        for cmd in ("deepdetect", "deepdetect-serve", "deepdetect-setup"):
            self.assertIn(
                f"ln -sf /opt/deepdetect/current/bin/{cmd} /usr/local/bin/{cmd}",
                self.ct,
            )

    def test_env_file_seeding_preservation_and_mode(self) -> None:
        self.assertIn(
            'DEEPDETECT_ENV_FILE="${DEEPDETECT_DIR}/deepdetect.env"', self.installer
        )
        self.assertIn('if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then', self.installer)
        self.assertIn("Existing ${DEEPDETECT_ENV_FILE} preserved", self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$DEEPDETECT_ENV_FILE"', self.installer)
        self.assertIn("DEEPDETECT_VAR=%s\\n", self.installer)
        self.assertIn("DEEPDETECT_HOST=%s\\n", self.installer)
        self.assertIn("DEEPDETECT_PORT=%s\\n", self.installer)
        self.assertIn(
            'mkdir -p "$DEEPDETECT_VAR_DIR" "$DEEPDETECT_MODELS_DIR"', self.installer
        )
        self.assertIn(
            'chmod 700 "$DEEPDETECT_VAR_DIR" "$DEEPDETECT_MODELS_DIR"', self.installer
        )
        # There are no generated secrets/auth credentials in this installer.
        self.assertNotIn("openssl rand", self.installer)
        self.assertNotIn("PASSWORD=", self.installer)
        # Stable var tree is passed to the launcher and to the unit.
        self.assertIn("EnvironmentFile=${DEEPDETECT_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/deepdetect-serve", self.installer)
        self.assertIn('DEEPDETECT_VAR="$DEEPDETECT_VAR_DIR"', self.installer)

    def test_install_provisions_runtime_and_probes(self) -> None:
        self.assertIn("deepdetect-setup --status --json", self.installer)
        self.assertIn('"ready":true', self.installer)
        self.assertIn("systemctl enable -q deepdetect", self.installer)
        self.assertIn("systemctl restart deepdetect", self.installer)
        self.assertIn("deepdetect_wait_for_health", self.installer)
        self.assertIn('probe_url="http://${probe_host}:${port}/info"', self.installer)
        self.assertIn(
            "--proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5",
            self.installer,
        )
        self.assertIn("deadline=$((SECONDS + 180))", self.installer)

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "deepdetect_host_valid")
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
            "http://127.0.0.1",
            "",
        ]
        script = (
            fn
            + "\nwhile IFS= read -r h; do\n"
            + '  if deepdetect_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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

    def test_port_validation(self) -> None:
        prefix = 'msg_error() { printf "%s\\n" "$*" >&2; }\n'
        fn = _extract_function(self.installer, "deepdetect_port_valid")
        script = (
            prefix
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if deepdetect_port_valid TEST_PORT "$p" 2>/dev/null; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        valid = ["1", "18144", "65535"]
        invalid = ["0", "65536", "-1", "abc", "", "18144x"]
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

    # --- behavioral: env parsing + probe host ------------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        host_fn = (
            "deepdetect_env_host"
            if source is self.installer
            else "deepdetect_config_host"
        )
        port_fn = (
            "deepdetect_env_port"
            if source is self.installer
            else "deepdetect_config_port"
        )
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "deepdetect_env_value",
                host_fn,
                port_fn,
                "deepdetect_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "deepdetect.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nDEEPDETECT_ENV_FILE="{env_file}"\n'
                + 'DEEPDETECT_HOST="127.0.0.1"\n'
                + 'DEEPDETECT_PORT="18144"\n'
                + f'printf "host=%s\\n" "$({host_fn})"\n'
                + f'printf "port=%s\\n" "$({port_fn})"\n'
                + f'printf "probe=%s\\n" "$(deepdetect_probe_host "$({host_fn})")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_defaults_and_overrides(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "DEEPDETECT_HOST=127.0.0.1\nDEEPDETECT_PORT=18144\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18144", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(
            self.installer, "DEEPDETECT_HOST=0.0.0.0\nDEEPDETECT_PORT=9999\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "9999")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_config_helpers(
            self.ct, "DEEPDETECT_HOST=192.168.31.10\nDEEPDETECT_PORT=18145\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["port"], "18145")
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        out = self._run_config_helpers(
            self.installer, "DEEPDETECT_HOST=bad host\nDEEPDETECT_PORT=99999\n"
        )
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "18144")
        self.assertEqual(out["probe"], "127.0.0.1")

    # --- behavioral: bounded /info probe -----------------------------

    def _run_health_once(self, probe_output: str) -> int:
        fn = _extract_function(self.installer, "deepdetect_health_once")
        script = (
            fn
            + "\ncurl() { printf '%s' \"$FAKE_CURL_OUTPUT\"; }\n"
            + 'deepdetect_health_once "http://127.0.0.1:18144/info"\n'
        )
        proc = self.run_bash(script, env_extra={"FAKE_CURL_OUTPUT": probe_output})
        return proc.returncode

    def test_health_once_checks_status_and_body(self) -> None:
        ok = '{"status":{"code":200,"msg":"OK"},"head":{"method":"/info","services":[]}}\n200'
        self.assertEqual(self._run_health_once(ok), 0)
        # Wrong HTTP status, malformed JSON, wrong method or error code all fail.
        for bad in (
            ok.replace("\n200", "\n500"),
            '{"status":{"code":200},"head":{"method":"/info"}}\n404',
            '{"status":{"code":200},"head":{"method":"/health"}}\n200',
            '{"status":{"code":400},"head":{"method":"/info"}}\n200',
            "not json\n200",
        ):
            with self.subTest(output=bad):
                self.assertNotEqual(self._run_health_once(bad), 0)

    # --- metadata + honesty ------------------------------------------

    def test_catalog_metadata(self) -> None:
        data = self.meta
        self.assertEqual(data["name"], "DeepDetect")
        self.assertEqual(data["slug"], "deepdetect")
        self.assertEqual(data["type"], "ct")
        self.assertTrue(data["updateable"])
        self.assertFalse(data["privileged"])
        self.assertEqual(data["interface_port"], 18144)
        self.assertEqual(data["config_path"], "/opt/deepdetect/deepdetect.env")
        self.assertEqual(
            data["documentation"], "https://github.com/jolibrain/deepdetect"
        )
        self.assertEqual(data["date_created"], "2026-12-16")
        self.assertEqual(data["categories"], [20])
        methods = data["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["type"], "default")
        self.assertEqual(methods[0]["script"], "ct/deepdetect.sh")
        self.assertEqual(
            methods[0]["resources"],
            {"cpu": 4, "ram": 8192, "hdd": 20, "os": "Debian", "version": "13"},
        )
        self.assertEqual(
            data["default_credentials"], {"username": None, "password": None}
        )
        notes = "\n".join(note["text"] for note in data["notes"])
        self.assertIn("no default credentials", notes)
        self.assertIn("TLS and authentication warning", notes)
        self.assertIn("loopback 127.0.0.1:18144", notes)
        self.assertIn("not the upstream C++ dede", notes)
        self.assertIn("Docker image", notes)
        self.assertIn("0.30.2", notes)
        self.assertIn("tap_pkg_update", notes)
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("Models, weights and datasets are not bundled", notes)
        self.assertIn("/opt/deepdetect/deepdetect.env", notes)
        self.assertIn("mode 0600", notes)

    def test_honest_scope_in_scripts(self) -> None:
        self.assertIn("Docker-only", self.installer)
        self.assertIn("Docker-only", self.ct)
        self.assertIn("deepdetect-cpu 0.30.2", self.installer)
        self.assertIn(
            "Upstream's C++ dede REST server is Docker-only and is not packaged",
            self.installer,
        )
        self.assertIn("no authentication", self.installer)


if __name__ == "__main__":
    unittest.main()
