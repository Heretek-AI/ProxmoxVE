#!/usr/bin/env python3
"""Regression tests for the Lemmy LXC installer (issue #100).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install lemmy`` with a pin variable (default 0.19.22,
    the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * PostgreSQL 16 is provisioned through the core helpers with a
    generated ``lemmy`` database/user password stored only in
    mode-0600 files and never printed; an existing config is
    preserved, never regenerated over,
  * the editable config lives at the stable formula path
    ``etc/lemmy/config.hjson`` outside the tap keg, is seeded from
    the packaged sample (or the builtin fallback), enforces
    pict-rs ``image_mode: "None"`` (not bundled) and
    ``tls_enabled: true``, and never overwrites operator edits,
  * install and update gate on a bounded ``GET /api/v3/site`` probe
    and the update rolls back (once) when the probe fails after a
    swap,
  * hostname validation is per-label and bind validation accepts
    only loopback/wildcard/IPv4 addresses.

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
INSTALLER = REPO_ROOT / "install" / "lemmy-install.sh"
CT = REPO_ROOT / "ct" / "lemmy.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "lemmy.json"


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


class LemmyInstallerTests(unittest.TestCase):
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

    # --- behavioral: hostname / bind validators ----------------------

    def test_hostname_validation_is_per_label(self) -> None:
        fn = _extract_function(self.installer, "lemmy_hostname_valid")
        valid = ["lemmy.local", "lemmy.example.com", "lemmy", "a", "ab", "a.b"]
        invalid = [
            "-bad.com",
            "bad-.com",
            "bad.-com",
            "bad..com",
            "bad_host",
            "https://x.com",
            "x.com/p",
            "x .com",
            "a-",
            "-a",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if lemmy_hostname_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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

    def test_bind_validation(self) -> None:
        fn = _extract_function(self.installer, "lemmy_bind_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "::1",
            "localhost",
            "192.168.31.10",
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
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r b; do\n"
            '  if lemmy_bind_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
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
        for bind in valid:
            self.assertIn(f"OK {bind}", lines)
        for bind in invalid:
            self.assertIn(f"BAD {bind}", lines)

    # --- behavioral: config parsing + probe host (installer & ct) ----

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "lemmy_config_value",
                "lemmy_config_bind",
                "lemmy_config_port",
                "lemmy_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "config.hjson"
            config.write_text(config_content)
            script = (
                helpers
                + f'\nLEMMY_CONFIG_FILE="{config}"\n'
                + 'printf "bind=%s\\n" "$(lemmy_config_bind)"\n'
                + 'printf "port=%s\\n" "$(lemmy_config_port)"\n'
                + 'printf "host=%s\\n" "$(lemmy_probe_host "$(lemmy_config_bind)")"\n'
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
                    'hostname: "lemmy.example.com"\nbind: "127.0.0.1"\nport: 18036\n',
                )
                self.assertEqual(
                    out, {"bind": "127.0.0.1", "port": "18036", "host": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(self.installer, 'bind: "0.0.0.0"\nport: 8536\n')
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "8536")
        out = self._run_config_helpers(
            self.installer, 'bind: "192.168.31.10"\nport: 18036\n'
        )
        self.assertEqual(out["host"], "192.168.31.10")
        out = self._run_config_helpers(self.installer, 'bind: "::1"\nport: 18036\n')
        self.assertEqual(out["host"], "[::1]")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "port: abc\n",
            "port: 99999\n",
            "port: 0\n",
            'bind: "not a host"\nport: 18036\n',
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18036")
                if "not a host" in content or content == "":
                    self.assertEqual(out["bind"], "127.0.0.1")

    # --- behavioral: config seeding -----------------------------------

    _SAMPLE = """{
  hostname: "example.com"
  bind: "127.0.0.1"
  port: 18036
  tls_enabled: true
  database: {
    uri: "postgres://lemmy:change-me@127.0.0.1:5432/lemmy"
  }
  pictrs: {
    url: "http://127.0.0.1:8080"
    image_mode: "StoreLinkPreviews"
  }
}
"""

    def _run_seed(self, sample_content: str | None) -> tuple[str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("lemmy_patch_config", "lemmy_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "etc" / "lemmy" / "config.hjson"
            var_dir = Path(tmp) / "var" / "lemmy"
            sample_arg = "()"
            if sample_content is not None:
                sample = Path(tmp) / "sample.hjson"
                sample.write_text(sample_content)
                sample_arg = f'("{sample}")'
            script = (
                helpers
                + f'\nLEMMY_CONFIG_FILE="{config}"\n'
                + f'LEMMY_VAR_DIR="{var_dir}"\n'
                + f"LEMMY_SAMPLE_CONFIGS={sample_arg}\n"
                + 'LEMMY_HOSTNAME="lemmy.example.com"\n'
                + 'LEMMY_BIND="127.0.0.1"\n'
                + 'LEMMY_PORT="18036"\n'
                + 'lemmy_seed_config "deadbeefcafe1234"\n'
                + 'cat "$LEMMY_CONFIG_FILE"\n'
                + 'stat -c %a "$LEMMY_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            mode = int(lines[-1], 8)
            return "\n".join(lines[:-1]), mode

    def test_seed_from_sample_patches_values_and_disables_pictrs(self) -> None:
        content, mode = self._run_seed(self._SAMPLE)
        self.assertIn('hostname: "lemmy.example.com"', content)
        self.assertIn('bind: "127.0.0.1"', content)
        self.assertIn("port: 18036", content)
        self.assertIn("tls_enabled: true", content)
        self.assertIn(
            'uri: "postgres://lemmy:deadbeefcafe1234@127.0.0.1:5432/lemmy"', content
        )
        self.assertNotIn("change-me", content)
        self.assertIn('image_mode: "None"', content)
        self.assertNotIn('StoreLinkPreviews"', content)
        # The packaged sample body outside the patched keys survives.
        self.assertIn('url: "http://127.0.0.1:8080"', content)
        self.assertEqual(mode, 0o600)

    def test_seed_without_sample_uses_builtin_template(self) -> None:
        content, mode = self._run_seed(None)
        self.assertIn('hostname: "lemmy.example.com"', content)
        self.assertIn('bind: "127.0.0.1"', content)
        self.assertIn("port: 18036", content)
        self.assertIn("tls_enabled: true", content)
        self.assertIn('image_mode: "None"', content)
        self.assertIn("deadbeefcafe1234@127.0.0.1:5432/lemmy", content)
        self.assertEqual(mode, 0o600)

    def test_seed_honours_wildcard_bind(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("lemmy_patch_config", "lemmy_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "config.hjson"
            sample = Path(tmp) / "sample.hjson"
            sample.write_text(self._SAMPLE)
            script = (
                helpers
                + f'\nLEMMY_CONFIG_FILE="{config}"\n'
                + f'LEMMY_VAR_DIR="{tmp}/var"\n'
                + f'LEMMY_SAMPLE_CONFIGS=("{sample}")\n'
                + 'LEMMY_HOSTNAME="lemmy.example.com"\n'
                + 'LEMMY_BIND="0.0.0.0"\n'
                + 'LEMMY_PORT="8536"\n'
                + 'lemmy_seed_config "deadbeefcafe1234"\n'
                + 'cat "$LEMMY_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('bind: "0.0.0.0"', result.stdout)
        self.assertIn("port: 8536", result.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_hostname_var(self) -> None:
        self.assertIn('NSAPP="lemmy"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_lemmy_hostname=", self.ct)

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
        self.assertIn('LEMMY_VERSION="${LEMMY_VERSION:-latest}"', self.installer)
        self.assertIn(
            'tap_pkg_install lemmy "$LEMMY_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertNotRegex(self.installer, r"(?m)^\s*TAP_RELEASE_BASE=")
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=lemmy", self.installer)

    def test_ct_update_uses_per_package_latest_base(self) -> None:
        self.assertNotIn("TAP_RELEASE_BASE=", self.ct)
        self.assertIn(
            'tap_pkg_update lemmy "${LEMMY_VERSION:-latest}" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )

    def test_postgresql16_core_helpers_and_libpq(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="lemmy"', self.installer)
        self.assertIn('PG_DB_USER="lemmy"', self.installer)
        self.assertIn('PG_DB_PASS="$lemmy_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$LEMMY_DB_CREDS_FILE"', self.installer)
        self.assertIn("/root/lemmy-db-credentials.txt", self.installer)
        # The binary links libpq.so.5 via pq-sys; the host package is required.
        self.assertIn("libpq5", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$LEMMY_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$LEMMY_DB_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$LEMMY_CONFIG_FILE"', self.installer)
        # Existing config preserved, password never regenerated over it.
        self.assertIn("password not regenerated", self.installer)
        # No msg_* line may interpolate a password value.
        secret_vars = ("lemmy_db_password", "db_password", "PG_DB_PASS")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_path_stable_outside_keg(self) -> None:
        self.assertIn(
            'LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"', self.installer
        )
        self.assertIn('LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"', self.ct)
        self.assertIn("/opt/lemmy/current/share/lemmy/config.hjson", self.installer)
        self.assertIn("/opt/lemmy/current/etc/lemmy/config.hjson", self.installer)

    def test_pictrs_not_bundled_image_mode_none(self) -> None:
        self.assertIn('image_mode: "None"', self.installer)
        # pict-rs must not be installed as a package in this installer.
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        self.assertNotIn("pict-rs", deps)
        self.assertNotIn("pict_rs", deps)
        self.assertNotIn("pictrs", deps)
        # ... but the operator path to enable it later is documented.
        self.assertIn("StoreLinkPreviews", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn(
            "Environment=LEMMY_CONFIG_LOCATION=${LEMMY_CONFIG_FILE}", self.installer
        )
        self.assertIn("ExecStart=/usr/local/bin/lemmy_server", self.installer)
        self.assertIn("ln -sf /opt/lemmy/current/bin/lemmy_server", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q lemmy", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_site_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/v3/site", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("lemmy_wait_for_site", text, name)

    def test_site_probe_uses_loopback_or_schemeless_url(self) -> None:
        # Sonar S5332: a variable host interpolated into an 'http://'
        # literal reads as clear-text to a remote host. Loopback binds
        # probe the literal loopback URL (the server speaks plain HTTP
        # on its bind; there is no TLS listener), a specific LAN bind
        # is probed scheme-less (curl defaults to plain HTTP).
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18036/api/v3/site"),
            ("0.0.0.0", "http://127.0.0.1:18036/api/v3/site"),
            ("::1", "[::1]:18036/api/v3/site"),
            ("192.168.31.10", "192.168.31.10:18036/api/v3/site"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${host}', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "lemmy_config_value",
                    "lemmy_config_bind",
                    "lemmy_config_port",
                    "lemmy_probe_host",
                    "lemmy_wait_for_site",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        config = Path(tmp) / "config.hjson"
                        config.write_text(f'bind: "{bind}"\nport: 18036\n')
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nLEMMY_CONFIG_FILE="{config}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + "curl() { printf '%s\\n' \"$@\" >> \"$curl_args_file\";"
                            + " printf '200'; }\n"
                            + "lemmy_wait_for_site\n"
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
        self.assertIn("tap_pkg_rollback lemmy", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("lemmy_wait_for_site"), 3)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "lemmy")
        self.assertEqual(self.meta["name"], "Lemmy")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18036)
        self.assertEqual(self.meta["config_path"], "/opt/lemmy/etc/lemmy/config.hjson")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/lemmy.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("first account", notes.lower())
        self.assertIn("pict-rs", notes)
        self.assertIn("image_mode", notes)
        self.assertIn("None", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("18036", notes)


if __name__ == "__main__":
    unittest.main()
