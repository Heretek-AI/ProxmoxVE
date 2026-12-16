#!/usr/bin/env python3
"""Regression tests for the Gerbera LXC installer (issue #553).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install gerbera`` with a pin variable (default 3.3.0,
    the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * the editable config lives at the stable path /opt/gerbera/config.xml
    outside the tap keg, is seeded from the packaged sample only when
    absent with tokens replaced and mode 0600, enables UI accounts with
    a generated admin password that is never printed and never
    regenerated over an existing config,
  * host/port validation accepts loopback/LAN IPv4 (and localhost) and
    refuses 0.0.0.0 because Gerbera cannot bind all interfaces,
  * install and update gate on a bounded GET / web UI probe and the
    update rolls back when restart or the probe fails after a swap,
  * metadata fields match the ct defaults.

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
INSTALLER = REPO_ROOT / "install" / "gerbera-install.sh"
CT = REPO_ROOT / "ct" / "gerbera.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "gerbera.json"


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


class GerberaInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators ---------------------------

    def test_host_validation_accepts_loopback_and_lan_rejects_wildcard(self) -> None:
        fn = _extract_function(self.installer, "gerbera_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "192.168.31.10", "10.0.0.1", "localhost"]
        invalid = [
            "0.0.0.0",
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "::1",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if gerbera_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "gerbera_port_valid")
        script = (
            "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
            + fn
            + '\nfor p in 1 18107 49152 65535 0 65536 abc ""; do\n'
            + '  if gerbera_port_valid TESTPORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18107", "49152", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", ""):
            self.assertIn(f"BAD {port}", lines)

    def test_normalize_localhost_to_loopback_ip(self) -> None:
        fn = _extract_function(self.installer, "gerbera_normalize_host")
        script = (
            fn
            + '\nprintf \'%s|%s\\n\' "$(gerbera_normalize_host localhost)" "$(gerbera_normalize_host 192.168.31.10)"\n'
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), "127.0.0.1|192.168.31.10")

    # --- behavioral: config parsing + probe ---------------------------

    def _run_config_helpers(
        self, source: str, config_content: str, *, default_host: str = "127.0.0.1"
    ) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "gerbera_config_value",
                "gerbera_config_host",
                "gerbera_config_port",
                "gerbera_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "config.xml"
            config.write_text(config_content)
            script = (
                helpers
                + f'\nGERBERA_CONFIG_FILE="{config}"\n'
                + f'GERBERA_HOST="{default_host}"\n'
                + 'GERBERA_PORT="18107"\n'
                + 'printf "host=%s\\n" "$(gerbera_config_host)"\n'
                + 'printf "port=%s\\n" "$(gerbera_config_port)"\n'
                + 'printf "probe=%s\\n" "$(gerbera_probe_host "$(gerbera_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_loopback_and_lan_hosts(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "<server><ip>127.0.0.1</ip><port>18107</port></server>\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18107", "probe": "127.0.0.1"}
                )
                out = self._run_config_helpers(
                    source, "<server><ip>192.168.31.10</ip><port>8536</port></server>\n"
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["port"], "8536")
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_config_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "<server><port>abc</port><ip>not a host</ip></server>\n",
                "<server><port>99999</port><ip>0.0.0.0</ip></server>\n",
                "<server><port>0</port><ip>10.0.0.256</ip></server>\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(
                        source, content, default_host="127.0.0.1"
                    )
                    self.assertEqual(out["port"], "18107")
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_bounded_probe_url_and_curl_options(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in (
                        "gerbera_config_value",
                        "gerbera_config_host",
                        "gerbera_config_port",
                        "gerbera_probe_host",
                        "gerbera_wait_for_health",
                    )
                )
                with tempfile.TemporaryDirectory() as tmp:
                    config = Path(tmp) / "config.xml"
                    config.write_text(
                        "<server><ip>127.0.0.1</ip><port>18107</port></server>\n"
                    )
                    args_file = Path(tmp) / "curl_args"
                    script = (
                        helpers
                        + f'\nGERBERA_CONFIG_FILE="{config}"\n'
                        + 'GERBERA_HOST="127.0.0.1"\n'
                        + 'GERBERA_PORT="18107"\n'
                        + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "200"; }}\n'
                        + "gerbera_wait_for_health\n"
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    args = args_file.read_text().splitlines()
                self.assertIn("http://127.0.0.1:18107/", args)
                self.assertIn("--max-time", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("--proto", args)

    # --- behavioral: config seeding -----------------------------------

    _SAMPLE = """<?xml version="1.0" encoding="UTF-8"?>
<config version="2" xmlns="http://gerbera.io/config/2">
  <server>
    <ui enabled="yes" show-tooltips="yes">
      <accounts enabled="yes" session-timeout="30">
        <account user="admin" password="__GERBERA_GENERATE_admin__" />
      </accounts>
    </ui>
    <home override="no">__GERBERA_VAR_DIR__</home>
    <webroot>__GERBERA_PKG_ROOT__/share/gerbera/web</webroot>
    <port>18107</port>
    <ip>127.0.0.1</ip>
  </server>
</config>
"""

    def _run_seed(
        self,
        sample_content: str | None,
        *,
        host: str = "192.168.31.10",
        port: str = "18109",
    ) -> tuple[subprocess.CompletedProcess, str, str]:
        fn = _extract_function(self.installer, "gerbera_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "gerbera" / "config.xml"
            data_dir = Path(tmp) / "data"
            sample = Path(tmp) / "sample.xml"
            if sample_content is not None:
                sample.write_text(sample_content)
            script = (
                "set -uo pipefail\n"
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                + fn
                + f'\nGERBERA_CONFIG_FILE="{config}"\n'
                + f'GERBERA_DATA_DIR="{data_dir}"\n'
                + f'GERBERA_SAMPLE_CONFIG="{sample}"\n'
                + f'GERBERA_HOST="{host}"\n'
                + f'GERBERA_PORT="{port}"\n'
                + 'gerbera_seed_config "deadbeefcafe1234"\n'
                + "rc=$?\n"
                + 'printf "RC=%s\\n" "$rc"\n'
                + 'if [[ -f "$GERBERA_CONFIG_FILE" ]]; then cat "$GERBERA_CONFIG_FILE"; fi\n'
                + 'if [[ -f "$GERBERA_CONFIG_FILE" ]]; then printf "\\nMODE=%s\\n" "$(stat -c %a "$GERBERA_CONFIG_FILE")"; fi\n'
            )
            result = self.run_bash(script)
            content = ""
            mode = 0
            if config.exists():
                content = config.read_text()
                mode = config.stat().st_mode & 0o777
            return result, content, mode

    def test_seed_replaces_tokens_host_port_and_password_mode600(self) -> None:
        result, content, mode = self._run_seed(self._SAMPLE)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("RC=0", result.stdout)
        self.assertNotIn("__GERBERA_PKG_ROOT__", content)
        self.assertNotIn("__GERBERA_VAR_DIR__", content)
        self.assertNotIn("__GERBERA_GENERATE_admin__", content)
        self.assertIn("/opt/gerbera/current/share/gerbera/web", content)
        self.assertIn('password="deadbeefcafe1234"', content)
        self.assertIn('<accounts enabled="yes"', content)
        self.assertIn("<port>18109</port>", content)
        self.assertIn("<ip>192.168.31.10</ip>", content)
        self.assertNotIn('<home override="no">__GERBERA_VAR_DIR__</home>', content)
        self.assertIn("/data</home>", content)
        self.assertEqual(mode, 0o600)

    def test_seed_missing_sample_fails_closed(self) -> None:
        result, content, _mode = self._run_seed(None)
        self.assertIn("RC=1", result.stdout)
        self.assertIn("config sample missing", result.stderr)
        self.assertEqual(content, "")

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text().splitlines()[:3]
        self.assertEqual(lines[:3], ztnet)

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="Gerbera"', self.ct)
        self.assertIn('NSAPP="gerbera"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_gerbera_host=", self.ct)
        self.assertIn("export var_gerbera_port=", self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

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

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('GERBERA_VERSION="${GERBERA_VERSION:-3.3.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install gerbera "$GERBERA_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("gerbera-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/gerbera-latest",
            self.installer,
        )
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=gerbera", self.installer)
        self.assertIn(
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
            self.installer,
        )

    def test_ct_update_pins_exact_version_and_rolls_back_conditionally(self) -> None:
        self.assertIn("gerbera-latest", self.ct)
        self.assertIn('local version="3.3.0"', self.ct)
        self.assertIn('tap_pkg_update gerbera "$version"', self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback gerbera", self.ct)
        self.assertIn("gerbera_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("gerbera_wait_for_health"), 3)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$GERBERA_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$GERBERA_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$GERBERA_ENV_FILE"', self.installer)
        self.assertIn("admin password not regenerated", self.installer)
        self.assertIn('GERBERA_CONFIG_FILE="/opt/gerbera/config.xml"', self.installer)
        self.assertIn('GERBERA_CONFIG_FILE="/opt/gerbera/config.xml"', self.ct)
        self.assertIn("/opt/gerbera/current/share/gerbera/config.xml", self.installer)
        secret_vars = ("gerbera_admin_password", "admin_password")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        for line in self.ct.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(f"${{{var}", line, line)
                    self.assertNotIn(f"${var}", line, line)

    def test_service_wiring_and_probe(self) -> None:
        self.assertIn("EnvironmentFile=${GERBERA_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/gerbera", self.installer)
        self.assertIn(
            "ln -sf /opt/gerbera/current/bin/gerbera /usr/local/bin/gerbera",
            self.installer,
        )
        self.assertIn("systemctl enable -q gerbera", self.installer)
        self.assertIn("gerbera_wait_for_health", self.installer)
        self.assertIn("SECONDS + 180", self.installer)
        self.assertIn("SECONDS + 120", self.ct)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertNotIn("http://${host}:18107", text, name)

    def test_apt_runtime_libs_for_standalone_binary(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "libcurl4",
            "libsqlite3-0",
            "libuuid1",
            "zlib1g",
            "zstd",
            "openssl",
        ):
            self.assertIn(pkg, deps)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "gerbera")
        self.assertEqual(self.meta["name"], "Gerbera")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18107)
        self.assertEqual(self.meta["config_path"], "/opt/gerbera/config.xml")
        self.assertEqual(self.meta["categories"], [13])
        self.assertEqual(self.meta["documentation"], "https://docs.gerbera.io/")
        self.assertEqual(self.meta["website"], "https://gerbera.io/")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/gerbera.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for needle in (
            "admin",
            "password",
            "generated",
            "mode 0600",
            "TLS reverse proxy",
            "0.0.0.0",
            "18107",
            "UDP 1900",
            "SQLite",
            "3.3.0",
            "GPL-2.0-only",
            "not compiled",
        ):
            self.assertIn(needle, notes)


if __name__ == "__main__":
    unittest.main()
