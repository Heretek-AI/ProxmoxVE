#!/usr/bin/env python3
"""Regression tests for the Icecast LXC installer (issue #257).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install icecast`` with an exact version pin (default
    2.5.0, the formula-pinned version) and the per-package release
    base, failing closed until the artifact is published,
  * host runtime libraries are installed via apt and the service runs
    as an unprivileged icecast system user (upstream refuses root),
  * the editable config lives at /opt/icecast/etc/icecast.xml outside
    the versioned tap keg, is seeded once from the packaged sample (or
    the builtin fallback) with generated 64-hex source/relay/admin
    passwords, mode 0600, never overwrites an existing config, and
    never prints secrets,
  * install and update gate on a bounded ``GET /status-json.xsl``
    probe and the update rolls back (conditionally) when the probe
    fails after a swap,
  * host and port validation accepts only loopback/wildcard/localhost
    IPv4 binds and 1-65535 ports.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3, openssl.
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
INSTALLER = REPO_ROOT / "install" / "icecast-install.sh"
CT = REPO_ROOT / "ct" / "icecast.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "icecast.json"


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


class IcecastInstallerTests(unittest.TestCase):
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
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "icecast_host_valid")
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
            '  if icecast_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = "msg_error() { :; }\n" + _extract_function(
            self.installer, "icecast_port_valid"
        )
        valid = ["1", "80", "18034", "65535"]
        invalid = ["0", "65536", "99999", "abc", "", "18 034", "-1"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if icecast_port_valid ICECAST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: config parsing + probe host (installer & ct) ----

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "icecast_config_bind",
                "icecast_config_port",
                "icecast_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "icecast.xml"
            config.write_text(config_content)
            script = (
                helpers
                + f'\nICECAST_CONFIG_FILE="{config}"\n'
                + 'printf "bind=%s\\n" "$(icecast_config_bind)"\n'
                + 'printf "port=%s\\n" "$(icecast_config_port)"\n'
                + 'printf "host=%s\\n" "$(icecast_probe_host "$(icecast_config_bind)")"\n'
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
                    "<listen-socket>\n<port>18034</port>\n"
                    "<bind-address>127.0.0.1</bind-address>\n</listen-socket>\n",
                )
                self.assertEqual(
                    out, {"bind": "127.0.0.1", "port": "18034", "host": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(
            self.installer,
            "<bind-address>0.0.0.0</bind-address>\n<port>8000</port>\n",
        )
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "8000")
        out = self._run_config_helpers(
            self.installer,
            "<bind-address>192.168.31.10</bind-address>\n<port>18034</port>\n",
        )
        self.assertEqual(out["host"], "192.168.31.10")
        out = self._run_config_helpers(
            self.installer,
            "<bind-address>localhost</bind-address>\n<port>18034</port>\n",
        )
        self.assertEqual(out["host"], "127.0.0.1")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "<port>abc</port>\n",
            "<port>99999</port>\n",
            "<port>0</port>\n",
            "<bind-address>not a host</bind-address>\n<port>18034</port>\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18034")
                if "not a host" in content or content == "":
                    self.assertEqual(out["bind"], "127.0.0.1")

    # --- behavioral: config seeding -----------------------------------

    _SAMPLE = """<?xml version="1.0"?>
<icecast>
    <authentication>
        <source-password>__ICECAST_GENERATE_source__</source-password>
        <relay-password>__ICECAST_GENERATE_relay__</relay-password>
        <admin-user>admin</admin-user>
        <admin-password>__ICECAST_GENERATE_admin__</admin-password>
    </authentication>
    <listen-socket>
        <port>18034</port>
        <bind-address>127.0.0.1</bind-address>
    </listen-socket>
    <paths>
        <basedir>__ICECAST_PKG_ROOT__/share/icecast</basedir>
        <logdir>__ICECAST_PKG_ROOT__/var/log/icecast</logdir>
        <webroot>__ICECAST_PKG_ROOT__/share/icecast/web</webroot>
        <adminroot>__ICECAST_PKG_ROOT__/share/icecast/admin</adminroot>
        <reportxmldb>__ICECAST_PKG_ROOT__/share/icecast/report-db.xml</reportxmldb>
    </paths>
    <security><chroot>false</chroot></security>
</icecast>
"""

    def _run_seed(
        self,
        sample_content: str | None,
        host: str = "127.0.0.1",
        port: str = "18034",
        preexisting: str | None = None,
    ) -> tuple[str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("icecast_patch_config", "icecast_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "etc" / "icecast.xml"
            if preexisting is not None:
                config.parent.mkdir(parents=True, exist_ok=True)
                config.write_text(preexisting)
            state_dir = Path(tmp) / "var" / "icecast"
            log_dir = Path(tmp) / "var" / "log" / "icecast"
            sample_arg = "()"
            if sample_content is not None:
                sample = Path(tmp) / "sample.xml"
                sample.write_text(sample_content)
                sample_arg = f'("{sample}")'
            script = 'msg_error() { echo "ERROR $*" >&2; }\n' + (
                helpers
                + f'\nICECAST_CONFIG_FILE="{config}"\n'
                + f'ICECAST_STATE_DIR="{state_dir}"\n'
                + f'ICECAST_LOG_DIR="{log_dir}"\n'
                + f"ICECAST_SAMPLE_CONFIGS={sample_arg}\n"
                + f'ICECAST_HOST="{host}"\n'
                + f'ICECAST_PORT="{port}"\n'
                + "icecast_seed_config\n"
                + 'cat "$ICECAST_CONFIG_FILE"\n'
                + 'stat -c %a "$ICECAST_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            mode = int(lines[-1], 8)
            return "\n".join(lines[:-1]), mode

    def test_seed_from_sample_patches_values_and_generates_passwords(self) -> None:
        content, mode = self._run_seed(self._SAMPLE)
        self.assertIn("<bind-address>127.0.0.1</bind-address>", content)
        self.assertIn("<port>18034</port>", content)
        self.assertNotIn("__ICECAST_PKG_ROOT__", content)
        self.assertIn("/opt/icecast/current/share/icecast/web", content)
        self.assertRegex(content, r"<logdir>[^<]+/var/log/icecast</logdir>")
        self.assertRegex(
            content, r"<reportxmldb>[^<]+/var/icecast/report-db\.xml</reportxmldb>"
        )
        self.assertNotIn("__ICECAST_GENERATE_", content)
        self.assertNotIn("hackme", content)
        secrets = {}
        for role in ("source", "relay", "admin"):
            match = re.search(
                rf"<{role}-password>([0-9a-f]{{64}})</{role}-password>", content
            )
            self.assertIsNotNone(match, f"seeded {role}-password is not 64-hex")
            secrets[role] = match.group(1)
        self.assertEqual(3, len(set(secrets.values())))
        self.assertEqual(mode, 0o600)

    def test_seed_without_sample_uses_builtin_template(self) -> None:
        content, mode = self._run_seed(None)
        self.assertIn("<bind-address>127.0.0.1</bind-address>", content)
        self.assertIn("<port>18034</port>", content)
        self.assertNotIn("__ICECAST_GENERATE_", content)
        self.assertNotIn("__ICECAST_PKG_ROOT__", content)
        self.assertIn(
            "<webroot>/opt/icecast/current/share/icecast/web</webroot>", content
        )
        self.assertRegex(content, r"<source-password>[0-9a-f]{64}</source-password>")
        self.assertEqual(mode, 0o600)

    def test_seed_honours_wildcard_and_lan_bind(self) -> None:
        content, _ = self._run_seed(self._SAMPLE, host="0.0.0.0", port="8536")
        self.assertIn("<bind-address>0.0.0.0</bind-address>", content)
        self.assertIn("<port>8536</port>", content)
        content, _ = self._run_seed(self._SAMPLE, host="192.168.31.10", port="18034")
        self.assertIn("<bind-address>192.168.31.10</bind-address>", content)

    def test_seed_never_overwrites_existing_config(self) -> None:
        existing = "<icecast><custom>operator-edit</custom></icecast>\n"
        content, _ = self._run_seed(self._SAMPLE, preexisting=existing)
        self.assertEqual(content + "\n", existing)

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
        self.assertIn('NSAPP="icecast"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_icecast_host=", self.ct)
        self.assertIn("export var_icecast_port=", self.ct)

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

    def test_no_schemeless_footer_banner(self) -> None:
        self.assertNotIn("${IP}:18034", self.ct)
        self.assertIn("http://127.0.0.1:18034/status-json.xsl", self.ct)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('ICECAST_VERSION="${ICECAST_VERSION:-2.5.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install icecast "$ICECAST_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("icecast-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # HTTPS-only fetch of the helper.
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=icecast", self.installer)

    def test_ct_update_uses_pinned_tap_update_and_rollback(self) -> None:
        self.assertIn("icecast-latest", self.ct)
        self.assertIn('local version="2.5.0"', self.ct)
        self.assertIn(
            'tap_pkg_update icecast "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback icecast", self.ct)
        self.assertIn("releases-shaped", self.ct)

    def test_host_runtime_dependencies_and_unprivileged_user(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "libxml2",
            "libxslt1.1",
            "libvorbis0a",
            "libogg0",
            "libtheora0",
            "libcurl4t64",
            "curl",
            "jq",
            "openssl",
            "zstd",
        ):
            self.assertIn(pkg, deps)
        # Upstream refuses root (unless PID 1): create and use a system user.
        self.assertIn(
            "useradd --system --no-create-home --user-group --shell /usr/sbin/nologin icecast",
            self.installer,
        )
        self.assertIn("User=icecast", self.installer)
        self.assertIn("Group=icecast", self.installer)
        self.assertIn("chown -R icecast:icecast", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$ICECAST_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$tmp"', self.installer)
        # Existing config preserved, passwords never regenerated over it.
        self.assertIn("passwords not regenerated", self.installer)
        self.assertIn(
            'if [[ -s "$ICECAST_CONFIG_FILE" ]]; then\n    return 0\n  fi',
            self.installer,
        )
        # No msg_* line may interpolate a password value.
        secret_vars = ("source_pw", "relay_pw", "admin_pw")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_path_stable_outside_keg(self) -> None:
        self.assertIn(
            'ICECAST_CONFIG_FILE="/opt/icecast/etc/icecast.xml"', self.installer
        )
        self.assertIn('ICECAST_CONFIG_FILE="/opt/icecast/etc/icecast.xml"', self.ct)
        self.assertIn("/opt/icecast/current/share/icecast/icecast.xml", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn(
            "Environment=ICECAST_CONFIG=${ICECAST_CONFIG_FILE}", self.installer
        )
        self.assertIn("ExecStart=/usr/local/bin/icecast", self.installer)
        self.assertIn(
            "ln -sf /opt/icecast/current/bin/icecast /usr/local/bin/icecast",
            self.installer,
        )
        self.assertIn("systemctl enable -q icecast", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertNotIn("ExecStart=/opt/icecast/current/bin/icecast", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_status_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/status-json.xsl", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("icecast_wait_for_health", text, name)
            self.assertIn("--proto '=http' --proto-redir '=http'", text, name)
            self.assertIn("--max-time 5", text, name)

    def test_status_probe_uses_loopback_or_schemeless_url(self) -> None:
        # Sonar S5332: a variable host interpolated into an 'http://'
        # literal reads as clear-text to a remote host. Loopback binds
        # probe the literal loopback URL (Icecast speaks plain HTTP on
        # its bind; there is no TLS listener), a specific LAN bind is
        # probed scheme-less (curl defaults to plain HTTP).
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18034/status-json.xsl"),
            ("0.0.0.0", "http://127.0.0.1:18034/status-json.xsl"),
            ("localhost", "http://127.0.0.1:18034/status-json.xsl"),
            ("192.168.31.10", "192.168.31.10:18034/status-json.xsl"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${host}', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "icecast_config_bind",
                    "icecast_config_port",
                    "icecast_probe_host",
                    "icecast_health_once",
                    "icecast_wait_for_health",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        config = Path(tmp) / "icecast.xml"
                        config.write_text(
                            f"<bind-address>{bind}</bind-address>\n<port>18034</port>\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nICECAST_CONFIG_FILE="{config}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '{\"icestats\":{}}\\n200'; }\n"
                            + "icecast_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback icecast", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("icecast_wait_for_health"), 3)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "icecast")
        self.assertEqual(self.meta["name"], "Icecast")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18034)
        self.assertEqual(self.meta["categories"], [13])
        self.assertEqual(self.meta["config_path"], "/opt/icecast/etc/icecast.xml")
        self.assertEqual(self.meta["website"], "https://icecast.org/")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/icecast.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 512)
        self.assertEqual(resources["hdd"], 4)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("source", notes.lower())
        self.assertIn("TLS", notes)
        self.assertIn("0600", notes)
        self.assertIn("18034", notes)
        self.assertIn("2.5.0", notes)
        self.assertIn("status-json.xsl", notes)
        self.assertIn("root", notes.lower())


if __name__ == "__main__":
    unittest.main()
