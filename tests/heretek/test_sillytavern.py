#!/usr/bin/env python3
"""Regression tests for the SillyTavern LXC installer (issue #417).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned, and
    the optional var_sillytavern_host/var_sillytavern_port overrides
    are exported,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install sillytavern with an exact pinned version (default
    1.19.1) and the per-package sillytavern-latest release base,
    failing closed until the artifact is published, on Node 24,
  * the editable config lives at /opt/sillytavern/config/config.yaml
    outside the versioned tap keg, is seeded once from the keg template
    with loopback listen (listen: true, listenAddress.ipv4 127.0.0.1,
    port 18134), basicAuthMode: true and a generated 64-hex password
    for admin, mode 0600; existing config/env/credentials files are
    preserved and secrets are never printed,
  * install and update gate on a bounded authenticated GET /version
    probe (curl stdin config, password never in argv) and the update
    rolls back with a re-probe when restart or probe fails,
  * host/port validation accepts loopback/wildcard/localhost/dotted-quad
    IPv4 and the config parser falls back to 127.0.0.1:18134 on
    malformed or out-of-range values.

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
INSTALLER = REPO_ROOT / "install" / "sillytavern-install.sh"
CT = REPO_ROOT / "ct" / "sillytavern.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "sillytavern.json"
TEMPLATE = """\
listen: true
listenAddress:
  ipv4: __SILLYTAVERN_BIND__
  ipv6: '[::]'
 protocol_ipv4: true
port: __SILLYTAVERN_PORT__
basicAuthMode: true
basicAuthUser:
  username: "admin"
  password: "__SILLYTAVERN_PASSWORD__"
"""


def _extract_function(text: str, name: str) -> str:
    """Extract a name() { ... } function using brace depth."""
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


class SillytavernInstallerTests(unittest.TestCase):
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

    # --- behavioral: host/port validators ----------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "sillytavern_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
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
            '  if sillytavern_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "sillytavern_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + fn
            + "\nfor p in 18134 1 65535 abc 0 70000 ''; do\n"
            + '  if sillytavern_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("18134", "1", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("abc", "0", "70000", ""):
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: config parsing + probe host (ct + installer) ----

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "sillytavern_config_bind",
                "sillytavern_config_port",
                "sillytavern_config_username",
                "sillytavern_config_password",
                "sillytavern_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "config.yaml"
            config.write_text(config_content)
            script = (
                'SILLYTAVERN_DEFAULT_HOST="127.0.0.1"\n'
                'SILLYTAVERN_DEFAULT_PORT="18134"\n'
                + helpers
                + f'\nSILLYTAVERN_CONFIG_FILE="{config}"\n'
                + 'printf "bind=%s\\n" "$(sillytavern_config_bind)"\n'
                + 'printf "port=%s\\n" "$(sillytavern_config_port)"\n'
                + 'printf "user=%s\\n" "$(sillytavern_config_username)"\n'
                + 'printf "host=%s\\n" "$(sillytavern_probe_host "$(sillytavern_config_bind)")"\n'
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
                    TEMPLATE.replace("__SILLYTAVERN_BIND__", "127.0.0.1")
                    .replace("__SILLYTAVERN_PORT__", "18134")
                    .replace("__SILLYTAVERN_PASSWORD__", "abc123"),
                )
                self.assertEqual(
                    out,
                    {
                        "bind": "127.0.0.1",
                        "port": "18134",
                        "user": "admin",
                        "host": "127.0.0.1",
                    },
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        base = (
            "  ipv4: {bind}\nport: {port}\n"
            '  username: "operator"\n  password: "secret"\n'
        )
        out = self._run_config_helpers(
            self.installer, base.format(bind="0.0.0.0", port=8000)
        )
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "8000")
        self.assertEqual(out["bind"], "0.0.0.0")
        self.assertEqual(out["user"], "operator")
        out = self._run_config_helpers(
            self.installer, base.format(bind="192.168.31.10", port=18134)
        )
        self.assertEqual(out["host"], "192.168.31.10")
        out = self._run_config_helpers(
            self.installer, base.format(bind='"localhost"', port=18134)
        )
        self.assertEqual(out["bind"], "localhost")
        self.assertEqual(out["host"], "127.0.0.1")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "port: abc\n",
            "port: 99999\n",
            "port: 0\n",
            '  ipv4: "not a host"\nport: 18134\n',
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18134")
                self.assertEqual(out["bind"], "127.0.0.1")
                self.assertEqual(out["user"], "admin")

    # --- behavioral: config rendering + preservation -----------------

    def _run_render(self, bind: str = "localhost") -> tuple[str, int]:
        fn = _extract_function(self.installer, "sillytavern_render_config")
        with tempfile.TemporaryDirectory() as tmp:
            template = Path(tmp) / "template.yaml"
            out = Path(tmp) / "config.yaml"
            template.write_text(TEMPLATE)
            script = (
                'SILLYTAVERN_DEFAULT_HOST="127.0.0.1"\n'
                + fn
                + f'\nsillytavern_render_config "{template}" "{out}" "{bind}" 18134 deadbeef\n'
                + f'cat "{out}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            mode = out.stat().st_mode & 0o777
        return proc.stdout, mode

    def test_render_config_substitutes_markers_and_sets_mode_600(self) -> None:
        text, mode = self._run_render()
        self.assertEqual(mode, 0o600)
        self.assertNotIn("__SILLYTAVERN_", text)
        self.assertIn("  ipv4: 127.0.0.1\n", text)
        self.assertIn("port: 18134\n", text)
        self.assertIn('  password: "deadbeef"\n', text)

    def test_render_config_rejects_surviving_marker(self) -> None:
        fn = _extract_function(self.installer, "sillytavern_render_config")
        with tempfile.TemporaryDirectory() as tmp:
            template = Path(tmp) / "template.yaml"
            out = Path(tmp) / "config.yaml"
            template.write_text(
                "port: __SILLYTAVERN_PORT__\nunknown: __SILLYTAVERN_UNKNOWN__\n"
            )
            script = (
                'SILLYTAVERN_DEFAULT_HOST="127.0.0.1"\n'
                + fn
                + f'\nif sillytavern_render_config "{template}" "{out}" 127.0.0.1 18134 pw; then echo OUT; else echo FAIL; fi\n'
                + f'test ! -e "{out}" && echo NO_OUTPUT\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAIL", proc.stdout)
            self.assertIn("NO_OUTPUT", proc.stdout)

    def _run_seed_config(
        self,
        existing: str | None = None,
        *,
        host: str = "127.0.0.1",
        port: str = "18134",
    ) -> tuple[str, str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "sillytavern_config_username",
                "sillytavern_config_password",
                "sillytavern_render_config",
                "sillytavern_seed_config",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample = root / "current" / "share" / "sillytavern" / "config.yaml"
            sample.parent.mkdir(parents=True)
            sample.write_text(TEMPLATE)
            config = root / "config" / "config.yaml"
            if existing is not None:
                config.parent.mkdir(parents=True)
                config.write_text(existing)
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
                "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
                'readonly SILLYTAVERN_DEFAULT_HOST="127.0.0.1"\n'
                'readonly SILLYTAVERN_DEFAULT_PORT="18134"\n'
                + helpers
                + f'\nSILLYTAVERN_ROOT="{root}"\n'
                + f'SILLYTAVERN_CONFIG_FILE="{config}"\n'
                + f'SILLYTAVERN_HOST="{host}"\n'
                + f'SILLYTAVERN_PORT="{port}"\n'
                + "sillytavern_seed_config\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            content = config.read_text()
            mode = config.stat().st_mode & 0o777
        return content, proc.stdout + proc.stderr, mode

    def test_seed_config_generates_password_and_preserves_existing(self) -> None:
        content, output, mode = self._run_seed_config()
        self.assertEqual(mode, 0o600)
        self.assertNotIn("__SILLYTAVERN_", content)
        self.assertIn("  ipv4: 127.0.0.1\n", content)
        self.assertIn("port: 18134\n", content)
        self.assertIn("basicAuthMode: true\n", content)
        match = re.search(r'(?m)^  password: "([0-9a-f]{64})"$', content)
        self.assertIsNotNone(match, content)
        self.assertNotIn(match.group(1), output)
        self.assertIn("Seeded", output)
        # Existing operator-edited config is preserved verbatim, including
        # the operator-chosen password (never regenerated).
        custom = (
            "listen: true\nlistenAddress:\n  ipv4: 127.0.0.2\nport: 19999\n"
            'basicAuthMode: true\nbasicAuthUser:\n  username: "op"\n'
            '  password: "operator-secret"\n'
        )
        preserved, output, _ = self._run_seed_config(existing=custom)
        self.assertEqual(preserved, custom)
        self.assertIn("preserved; basic-auth password not regenerated", output)
        self.assertNotIn("operator-secret", output)

    def test_seed_env_file_preserved_and_mode_600(self) -> None:
        fn = _extract_function(self.installer, "sillytavern_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / "sillytavern.env"
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
                + fn
                + f'\nSILLYTAVERN_ENV_FILE="{env}"\n'
                + 'SILLYTAVERN_VAR_DIR="/opt/sillytavern/var"\n'
                + 'SILLYTAVERN_CONFIG_FILE="/opt/sillytavern/config/config.yaml"\n'
                + 'SILLYTAVERN_DATA_DIR="/opt/sillytavern/var/data"\n'
                + 'sillytavern_seed_env_file\ncat "$SILLYTAVERN_ENV_FILE"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(env.stat().st_mode & 0o777, 0o600)
            self.assertIn("SILLYTAVERN_VAR=/opt/sillytavern/var\n", proc.stdout)
            self.assertIn(
                "SILLYTAVERN_CONFIG=/opt/sillytavern/config/config.yaml\n",
                proc.stdout,
            )
            self.assertIn("SILLYTAVERN_DATA=/opt/sillytavern/var/data\n", proc.stdout)
            env.write_text("# operator edit\n")
            proc2 = self.run_bash(script)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(env.read_text(), "# operator edit\n")
            self.assertIn("preserved", proc2.stdout)

    def test_credentials_copy_written_once_without_printing(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "sillytavern_config_username",
                "sillytavern_config_password",
                "sillytavern_write_credentials",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "config.yaml"
            creds = Path(tmp) / "creds.txt"
            config.write_text(
                'basicAuthUser:\n  username: "admin"\n  password: "supersecretvalue"\n'
            )
            script = (
                "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
                + helpers
                + f'\nSILLYTAVERN_CONFIG_FILE="{config}"\n'
                + f'SILLYTAVERN_CREDS_FILE="{creds}"\n'
                + 'sillytavern_write_credentials\ncat "$SILLYTAVERN_CREDS_FILE"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            prefix = proc.stdout.split("username=", 1)[0]
            self.assertNotIn("supersecretvalue", prefix)
            self.assertEqual(creds.stat().st_mode & 0o777, 0o600)
            self.assertIn("username=admin\n", proc.stdout)
            self.assertIn("password=supersecretvalue\n", proc.stdout)
            config.write_text(
                'basicAuthUser:\n  username: "admin"\n  password: "rotatedvalue"\n'
            )
            proc2 = self.run_bash(script)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(
                creds.read_text(),
                "# SillyTavern operator credentials (generated at install time, mode 0600).\n"
                "# Keep this file private: anyone who can read it can access this instance.\n"
                f"# The same values live in {config} (mode 0600).\n"
                "username=admin\npassword=supersecretvalue\n",
            )

    def test_health_probe_uses_password_via_stdin_not_argv(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in (
                        "sillytavern_config_username",
                        "sillytavern_config_password",
                        "sillytavern_health_once",
                    )
                )
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    config = root / "config.yaml"
                    config.write_text(
                        'basicAuthUser:\n  username: "admin"\n'
                        '  password: "probepass123"\n'
                    )
                    args_file = root / "curl.args"
                    stdin_file = root / "curl.stdin"
                    script = (
                        helpers
                        + f'\nSILLYTAVERN_CONFIG_FILE="{config}"\n'
                        + "curl() {\n"
                        + f'  printf "%s\\n" "$@" >"{args_file}"\n'
                        + f'  cat >"{stdin_file}"\n'
                        + '  printf \'{"pkgVersion":"1.19.1"}\\n200\'\n'
                        + "}\n"
                        + 'if sillytavern_health_once "http://127.0.0.1:18134/version"; then echo OK; else echo FAIL; fi\n'
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertIn("OK", proc.stdout)
                    args = args_file.read_text()
                    stdin = stdin_file.read_text()
                self.assertIn("--proto", args)
                self.assertIn("--max-time", args)
                self.assertIn("-K", args)
                self.assertIn('user = "admin:probepass123"', stdin)
                self.assertNotIn("probepass123", args)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_bind_overrides(self) -> None:
        self.assertIn('NSAPP="sillytavern"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_sillytavern_host=", self.ct)
        self.assertIn("export var_sillytavern_port=", self.ct)
        self.assertIn('APP="SillyTavern"', self.ct)

    def test_no_agent_ready_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'SILLYTAVERN_VERSION="${SILLYTAVERN_VERSION:-1.19.1}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install sillytavern "$SILLYTAVERN_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("sillytavern-latest", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn("tap-pkg.func", self.installer)

    def test_node24_required(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('[[ "$node_major" != "24" ]]', self.installer)
        self.assertIn("SILLYTAVERN_NODE=", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$SILLYTAVERN_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$SILLYTAVERN_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$SILLYTAVERN_CREDS_FILE"', self.installer)
        self.assertIn("/root/sillytavern-credentials.txt", self.installer)
        self.assertIn("never printed", self.installer)
        self.assertIn("preserved; basic-auth password not regenerated", self.installer)
        self.assertIn("umask 077", self.installer)
        # No msg_* line may interpolate a secret value.
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotRegex(line, r"\$\{?(password|pass|user)\b", line)

    def test_stable_config_env_and_state_outside_versioned_keg(self) -> None:
        self.assertIn('readonly SILLYTAVERN_ROOT="/opt/sillytavern"', self.installer)
        self.assertIn(
            'SILLYTAVERN_CONFIG_FILE="${SILLYTAVERN_ROOT}/config/config.yaml"',
            self.installer,
        )
        self.assertIn(
            'SILLYTAVERN_ENV_FILE="${SILLYTAVERN_ROOT}/sillytavern.env"',
            self.installer,
        )
        self.assertIn('SILLYTAVERN_VAR_DIR="${SILLYTAVERN_ROOT}/var"', self.installer)
        self.assertIn('readonly SILLYTAVERN_DEFAULT_PORT="18134"', self.installer)

    def test_service_unit_uses_stable_symlink_and_env_file(self) -> None:
        self.assertIn(
            'ln -sf "${SILLYTAVERN_ROOT}/current/bin/sillytavern" /usr/local/bin/sillytavern',
            self.installer,
        )
        self.assertIn("EnvironmentFile=${SILLYTAVERN_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/sillytavern", self.installer)
        self.assertIn("WorkingDirectory=${SILLYTAVERN_VAR_DIR}", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("systemctl enable -q sillytavern", self.installer)

    def test_health_probe_bounded_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/version", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("sillytavern_wait_for_health", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("-K -", text, name)

    # --- structural: update path --------------------------------------

    def test_update_tap_upgrade_probe_and_rollback(self) -> None:
        self.assertIn('local version="1.19.1"', self.ct)
        self.assertIn(
            'tap_pkg_update sillytavern "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("tap_pkg_rollback sillytavern", self.ct)
        self.assertIn("releases-shaped manifest", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("sillytavern_rollback_and_probe", self.ct)
        update_body = self.ct.split("function update_script()", 1)[1]
        self.assertLess(
            update_body.index("sillytavern_wait_for_health"),
            update_body.index("Updated successfully!"),
        )
        install_body = self.installer.split(
            'msg_info "Waiting for SillyTavern health probe"', 1
        )[1]
        self.assertIn("if ! sillytavern_wait_for_health", install_body)

    # --- structural: metadata ------------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "sillytavern")
        self.assertEqual(self.meta["name"], "SillyTavern")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["interface_port"], 18134)
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["categories"], [20])
        self.assertEqual(
            self.meta["config_path"], "/opt/sillytavern/config/config.yaml"
        )
        self.assertEqual(self.meta["documentation"], "https://docs.sillytavern.app/")
        self.assertEqual(
            self.meta["website"], "https://github.com/SillyTavern/SillyTavern"
        )
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/sillytavern.sh")
        self.assertEqual(
            self.meta["install_methods"][0]["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 8, "os": "Debian", "version": "13"},
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        notes = " ".join(note["text"] for note in self.meta["notes"])
        self.assertIn("basic-auth password", notes)
        self.assertIn("/root/sillytavern-credentials.txt", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("basicAuthMode", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("Node 24", notes)
        self.assertIn("never regenerate", notes)


if __name__ == "__main__":
    unittest.main()
