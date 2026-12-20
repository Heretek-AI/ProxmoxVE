#!/usr/bin/env python3
"""Regression tests for the OpenHands LXC installer (issue #365).

Covers the contract the native installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes @openhands/agent-canvas directly via npm
    (no tap-pkg.func / homebrew-tap),
  * Node.js 24 and uv/uvx (+ CPython 3.12) are provisioned through the
    core helpers,
  * generated secrets are written once into a mode-0600 env file and
    never regenerated over an existing file or printed,
  * install and update gate on a bounded ``GET /alive`` probe and the
    update queries npm, backs up /opt/openhands/app, and rolls back
    when restart or the probe fails,
  * host/port/version validation accepts only valid inputs.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions. Requires: bash, python3, openssl.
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
INSTALLER = REPO_ROOT / "install" / "openhands-install.sh"
CT = REPO_ROOT / "ct" / "openhands.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "openhands.json"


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


class OpenHandsInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if (
            shutil.which("bash") is None
            or shutil.which("python3") is None
            or shutil.which("openssl") is None
        ):
            raise unittest.SkipTest("requires bash, python3 and openssl")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
        )

    # --- behavioral: host / port / version validators ----------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "openhands_host_valid")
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
            fn
            + "\nwhile IFS= read -r h; do\n"
            + '  if openhands_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "openhands_port_valid")
        cases = {
            "18148": True,
            "1": True,
            "65535": True,
            "0": False,
            "65536": False,
            "99999": False,
            "abc": False,
            "": False,
            "18148x": False,
        }
        for value, expected in cases.items():
            with self.subTest(port=value):
                script = (
                    "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                    + fn
                    + f'\nif openhands_port_valid PORT "{value}"; then exit 0; else exit 1; fi\n'
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode == 0, expected, proc.stderr)

    def test_version_validation(self) -> None:
        fn = _extract_function(self.installer, "openhands_version_valid")
        valid = ["latest", "1.57.0", "1.54.0-rc.1"]
        invalid = ["", "../1.57.0", "1..57", "1.57;id", "bad ver", "-1.0"]
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if openhands_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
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
        for ver in valid:
            self.assertIn(f"OK {ver}", lines)
        for ver in invalid:
            self.assertIn(f"BAD {ver}", lines)

    # --- behavioral: env parsing and probe ---------------------------

    def _run_env_helpers(
        self, source: str, env_content: str, *, fallback: str = "127.0.0.1"
    ) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "openhands_env_value",
                "openhands_env_host",
                "openhands_env_port",
                "openhands_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "openhands.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nOPENHANDS_ENV_FILE="{env_file}"\n'
                + f'OPENHANDS_HOST="{fallback}"\n'
                + 'OPENHANDS_PORT="18148"\n'
                + 'OPENHANDS_HOST_DEFAULT="127.0.0.1"\n'
                + 'OPENHANDS_PORT_DEFAULT="18148"\n'
                + 'printf "host=%s\\n" "$(openhands_env_host)"\n'
                + 'printf "port=%s\\n" "$(openhands_env_port)"\n'
                + 'printf "probe=%s\\n" "$(openhands_probe_host "$(openhands_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_last_value_wins(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PORT=18099\nPORT=18148\nOH_BIND_HOST=127.0.0.1\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18148", "probe": "127.0.0.1"}
                )

    def test_env_parse_loopback_wildcard_and_lan(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "OH_BIND_HOST=0.0.0.0\nPORT=18148\n"
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(
                    source, "OH_BIND_HOST=192.168.31.10\nPORT=18148\n"
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "PORT=abc\n",
                "PORT=99999\n",
                "PORT=0\n",
                "OH_BIND_HOST=not a host\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18148")
                    if "not a host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    def test_probe_url_bounded_and_mapped(self) -> None:
        cases = (
            ("0.0.0.0", "http://127.0.0.1:18148/alive"),
            ("127.0.0.1", "http://127.0.0.1:18148/alive"),
            ("192.168.31.10", "http://192.168.31.10:18148/alive"),
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "openhands_env_value",
                    "openhands_env_host",
                    "openhands_env_port",
                    "openhands_probe_host",
                    "openhands_probe_once",
                    "openhands_wait_for_alive",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "openhands.env"
                        env_file.write_text(f"OH_BIND_HOST={bind}\nPORT=18148\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nOPENHANDS_ENV_FILE="{env_file}"\n'
                            + 'OPENHANDS_HOST="127.0.0.1"\n'
                            + 'OPENHANDS_PORT="18148"\n'
                            + 'OPENHANDS_HOST_DEFAULT="127.0.0.1"\n'
                            + 'OPENHANDS_PORT_DEFAULT="18148"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + "curl() { printf '%s\\n' \"$@\" >> \"$curl_args_file\"; printf '200'; }\n"
                            + "openhands_wait_for_alive\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("5", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("2", args)
                    self.assertIn("=http", args)
                    self.assertIn("--proto", args)

    def test_seed_env_generates_once_mode600_and_preserves(self) -> None:
        fn = _extract_function(self.installer, "openhands_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "opt" / "openhands"
            env_file = root / "openhands.env"
            var_root = root / "var" / "openhands"
            script = (
                "msg_info() { printf 'INFO:%s\\n' \"$*\"; }\n"
                "msg_ok() { printf 'OK:%s\\n' \"$*\"; }\n"
                + fn
                + f'\nOPENHANDS_ENV_FILE="{env_file}"\n'
                + f'OPENHANDS_VAR_ROOT="{var_root}"\n'
                + 'OPENHANDS_HOST="127.0.0.1"\n'
                + 'OPENHANDS_PORT="18148"\n'
                + "openhands_seed_env\n"
                + 'printf "MODE=%s\\n" "$(stat -c %a "$OPENHANDS_ENV_FILE")"\n'
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertIn("MODE=600", first.stdout)
            content = env_file.read_text()
            self.assertIn("OPENHANDS_VAR=", content)
            self.assertIn("LOCAL_BACKEND_API_KEY=", content)
            self.assertIn("OH_SECRET_KEY=", content)
            self.assertIn("OH_BIND_HOST=127.0.0.1", content)
            self.assertIn("PORT=18148", content)
            api_key = re.search(r"^LOCAL_BACKEND_API_KEY=(\S+)$", content, re.M)
            secret_key = re.search(r"^OH_SECRET_KEY=(\S+)$", content, re.M)
            self.assertIsNotNone(api_key)
            self.assertIsNotNone(secret_key)
            self.assertEqual(len(api_key.group(1)), 64)
            self.assertEqual(len(secret_key.group(1)), 64)
            self.assertNotIn(api_key.group(1), first.stdout)
            self.assertNotIn(secret_key.group(1), first.stdout)
            self.assertEqual(
                (root / "var" / "openhands" / "state").stat().st_mode & 0o777, 0o700
            )

            env_file.chmod(0o644)
            second = self.run_bash(script)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertIn("MODE=600", second.stdout)
            self.assertIn("secrets not regenerated", second.stdout)
            self.assertEqual(env_file.read_text(), content)

    # --- behavioral: rollback helper --------------------------------

    def test_rollback_restores_app_dir_and_restarts(self) -> None:
        fn = _extract_function(self.ct, "openhands_rollback_and_probe")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app_dir = tmp / "app"
            app_dir.mkdir()
            (app_dir / "marker").write_text("new-app")
            backup = tmp / "backup"
            (backup / "app").mkdir(parents=True)
            (backup / "app" / "marker").write_text("old-app")
            script = (
                f'OPENHANDS_APP_DIR="{app_dir}"\n'
                'APP="OpenHands"\n'
                'systemctl() { echo "systemctl:$*"; return 0; }\n'
                'openhands_wait_for_alive() { return 0; }\n'
                'msg_error() { echo "error:$*"; }\n'
                + fn
                + f'\nopenhands_rollback_and_probe "{backup}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual((app_dir / "marker").read_text(), "old-app")
            self.assertIn("Rolled back to the previous", proc.stdout)

    def test_rollback_probe_failure_returns_nonzero(self) -> None:
        fn = _extract_function(self.ct, "openhands_rollback_and_probe")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app_dir = tmp / "app"
            app_dir.mkdir()
            (app_dir / "marker").write_text("new-app")
            backup = tmp / "backup"
            (backup / "app").mkdir(parents=True)
            (backup / "app" / "marker").write_text("old-app")
            script = (
                f'OPENHANDS_APP_DIR="{app_dir}"\n'
                'APP="OpenHands"\n'
                'systemctl() { return 0; }\n'
                'openhands_wait_for_alive() { return 1; }\n'
                'msg_error() { echo "error:$*"; }\n'
                + fn
                + f'\nopenhands_rollback_and_probe "{backup}"\n'
            )
            proc = self.run_bash(script)
            self.assertNotEqual(proc.returncode, 0)
            self.assertEqual((app_dir / "marker").read_text(), "old-app")
            self.assertIn("Rollback version also failed", proc.stdout)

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
        self.assertIn('NSAPP="openhands"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_openhands_host=", self.ct)
        self.assertIn("export var_openhands_port=", self.ct)

    def test_no_tap_pkg_references(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg.func", text, name)
            self.assertNotIn("tap_pkg_install", text, name)
            self.assertNotIn("tap_pkg_update", text, name)
            self.assertNotIn("tap_pkg_rollback", text, name)
            self.assertNotIn("homebrew-tap", text, name)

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

    # --- structural: installer ---------------------------------------

    def test_native_npm_install(self) -> None:
        self.assertIn('OPENHANDS_VERSION="${OPENHANDS_VERSION:-latest}"', self.installer)
        self.assertIn(
            'npm install --prefix "$OPENHANDS_APP_DIR" --omit=dev --no-audit --no-fund',
            self.installer,
        )
        self.assertIn("@openhands/agent-canvas", self.installer)
        self.assertIn("cat <<'LAUNCHER' >/usr/local/bin/openhands", self.installer)
        self.assertLess(
            self.installer.index('done <"$OPENHANDS_ENV_FILE"'),
            self.installer.index('OPENHANDS_VAR_ROOT="${OPENHANDS_VAR:-/opt/openhands/var/openhands}"'),
        )

    def test_runtime_dependencies_provisioned(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('[[ "$node_major" != "24" ]]', self.installer)
        self.assertIn('PYTHON_VERSION="3.12" USE_UVX="YES" setup_uv', self.installer)
        self.assertIn("command -v uvx", self.installer)
        self.assertIn("uv python find 3.12", self.installer)
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        self.assertIn("tmux", deps)
        self.assertIn("curl", deps)
        self.assertIn("openssl", deps)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 2)
        self.assertIn('chmod 600 "$OPENHANDS_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$OPENHANDS_CREDS_FILE"', self.installer)
        self.assertIn("/root/openhands-credentials.txt", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        secret_vars = ("api_key", "secret_key", "ops_api_key", "ops_secret_key")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        self.assertNotIn(
            "$LOCAL_BACKEND_API_KEY",
            self.installer.replace("${OPENHANDS_ENV_FILE}", ""),
        )

    def test_state_and_env_paths(self) -> None:
        self.assertIn(
            'OPENHANDS_ENV_FILE="/opt/openhands/openhands.env"', self.installer
        )
        self.assertIn('OPENHANDS_ENV_FILE="/opt/openhands/openhands.env"', self.ct)
        self.assertIn(
            'OPENHANDS_VAR_ROOT="/opt/openhands/var/openhands"', self.installer
        )
        self.assertIn("OPENHANDS_VAR=%s", self.installer)

    def test_service_unit_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${OPENHANDS_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/openhands", self.installer)
        self.assertIn("systemctl enable -q openhands", self.installer)
        self.assertIn("systemctl restart openhands", self.installer)
        self.assertIn("UMask=0077", self.installer)

    def test_health_probe_bounded_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn('probe_url="http://${probe_host}:${port}/alive"', text, name)
            self.assertIn("SECONDS + 600", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--proto '=http' --proto-redir '=http'", text, name)
            self.assertIn("openhands_wait_for_alive", text, name)

    def test_update_uses_native_npm_and_rollback(self) -> None:
        self.assertIn(
            "https://registry.npmjs.org/@openhands/agent-canvas/latest", self.ct
        )
        self.assertIn(
            'npm install --prefix "$stage_dir" --omit=dev --no-audit --no-fund "@openhands/agent-canvas@${target_ver}"',
            self.ct,
        )
        self.assertIn("openhands_rollback_and_probe", self.ct)
        update_body = self.ct.split("function update_script()", 1)[1]
        self.assertLess(
            update_body.index("openhands_wait_for_alive"),
            update_body.index("Updated successfully!"),
        )
        self.assertIn("rollback", update_body.lower())

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "openhands")
        self.assertEqual(self.meta["name"], "OpenHands")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18148)
        self.assertEqual(self.meta["config_path"], "/opt/openhands/openhands.env")
        self.assertEqual(self.meta["categories"], [20])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/openhands.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 24)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("LOCAL_BACKEND_API_KEY", notes)
        self.assertIn("OH_SECRET_KEY", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("/alive", notes)
        self.assertIn("uvx", notes)
        self.assertIn("600 seconds", notes)
        self.assertIn("MIT", notes)
        self.assertIn("@openhands/agent-canvas", notes)


if __name__ == "__main__":
    unittest.main()
