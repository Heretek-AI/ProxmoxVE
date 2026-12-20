#!/usr/bin/env python3
"""Regression tests for the OwnTone LXC installer (issue #573).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script, with optional var_owntone_host/var_owntone_port exports,
  * installation consumes the homebrew-tap standalone owntone package
    through ``tap_pkg_install owntone`` with a pin variable (default
    29.4, the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * the admin password is generated once into mode-0600 files outside
    the versioned keg and never printed or regenerated over an existing
    env/config; the editable config lives at the stable path
    /opt/owntone/var/owntone/owntone.conf and is seeded from the
    packaged sample with stable state paths, uid owntone and validated
    bind/port directives,
  * install and update gate on a bounded GET /api/config probe and the
    update rolls back (once) when restart or the probe fails after a
    swap,
  * bind/port validation accepts loopback/wildcard/localhost/IPv4/IPv6
    literals and refuses malformed or out-of-range values.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "owntone-install.sh"
CT = REPO_ROOT / "ct" / "owntone.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "owntone.json"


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


class OwntoneInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(
        self, script: str, *, input_text: str | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            input=input_text,
            capture_output=True,
            text=True,
            timeout=60,
        )

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "owntone_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "192.168.31.10",
            "localhost",
            "::",
            "::1",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "http://127.0.0.1",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if owntone_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script, input_text="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "owntone_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if owntone_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
        )
        proc = self.run_bash(
            script, input_text="1\n18104\n65535\n0\n65536\nabc\n180x\n\n"
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18104", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", "180x", ""):
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: config parsing + probe URL ----------------------

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "owntone_config_value",
                "owntone_config_bind",
                "owntone_config_port",
                "owntone_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "owntone.conf"
            config.write_text(config_content)
            script = (
                helpers
                + f'\nOWNTONE_CONFIG_FILE="{config}"\n'
                + 'printf "bind=%s\\n" "$(owntone_config_bind)"\n'
                + 'printf "port=%s\\n" "$(owntone_config_port)"\n'
                + 'printf "host=%s\\n" "$(owntone_probe_host "$(owntone_config_bind)")"\n'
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
                    'bind_address = "127.0.0.1"\nport = 18104\n',
                )
                self.assertEqual(
                    out, {"bind": "127.0.0.1", "port": "18104", "host": "127.0.0.1"}
                )

    def test_config_parse_wildcard_lan_and_ipv6_binds(self) -> None:
        out = self._run_config_helpers(
            self.installer, 'bind_address = "0.0.0.0"\nport = 3689\n'
        )
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "3689")
        out = self._run_config_helpers(
            self.installer, 'bind_address = "192.168.31.10"\nport = 18104\n'
        )
        self.assertEqual(out["host"], "192.168.31.10")
        out = self._run_config_helpers(
            self.installer, 'bind_address = "::1"\nport = 18104\n'
        )
        self.assertEqual(out["host"], "[::1]")
        out = self._run_config_helpers(
            self.installer, 'bind_address = "::"\nport = 18104\n'
        )
        self.assertEqual(out["host"], "127.0.0.1")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "port: abc\n",
            "port = 99999\n",
            "port = 0\n",
            'bind_address = "not a host"\nport = 18104\n',
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18104")
                if "not a host" in content or content == "":
                    self.assertEqual(out["bind"], "127.0.0.1")

    def test_probe_urls_loopback_vs_lan_and_bounded_curl(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "owntone_config_value",
                    "owntone_config_bind",
                    "owntone_config_port",
                    "owntone_probe_host",
                    "owntone_health_once",
                    "owntone_wait_for_health",
                )
            )
            cases = (
                (
                    'bind_address = "127.0.0.1"\nport = 18104\n',
                    "http://127.0.0.1:18104/api/config",
                ),
                (
                    'bind_address = "0.0.0.0"\nport = 18104\n',
                    "http://127.0.0.1:18104/api/config",
                ),
                (
                    'bind_address = "::1"\nport = 18104\n',
                    "http://[::1]:18104/api/config",
                ),
                (
                    'bind_address = "192.168.31.10"\nport = 18104\n',
                    "192.168.31.10:18104/api/config",
                ),
            )
            for content, expected_url in cases:
                with self.subTest(source=name, url=expected_url):
                    with tempfile.TemporaryDirectory() as tmp:
                        config = Path(tmp) / "owntone.conf"
                        config.write_text(content)
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                            + helpers
                            + f'\nOWNTONE_CONFIG_FILE="{config}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" > "$curl_args_file";'
                            + " printf '%s\\n200' '{\"version\":\"29.4\"}'; }\n"
                            + "owntone_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("5", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("--proto", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: config seeding ----------------------------------

    _SAMPLE = """# pristine sample
general {
\tuid = "nobody"
\tdb_path = "/opt/brew/var/owntone/songs3.db"
\tcache_dir = "/opt/brew/var/owntone/cache"
\tbind_address = "127.0.0.1"
\tlogfile = "/opt/brew/var/owntone/owntone.log"
#\tadmin_password = ""
}
library {
\tport = 18104
\tdirectories = { "/opt/brew/var/owntone/music" }
}
mpd {
#\tport = 6600
}
"""

    def _seed_script(
        self, tmp: str, *, host: str = "127.0.0.1", port: str = "18104"
    ) -> str:
        seed = _extract_function(self.installer, "owntone_seed_config")
        return (
            "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
            "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + seed
            + f'\nOWNTONE_VAR_DIR="{tmp}/var/owntone"\n'
            + f'OWNTONE_CONFIG_FILE="{tmp}/var/owntone/owntone.conf"\n'
            + f'OWNTONE_SAMPLE_CONFIG="{tmp}/sample.conf"\n'
            + f'OWNTONE_HOST="{host}"\n'
            + f'OWNTONE_PORT="{port}"\n'
        )

    def test_seed_config_from_sample_rewrites_directives_and_password(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.conf"
            sample_text = self._SAMPLE.replace(
                "/opt/brew/var/owntone", "__OWNTONE_VAR_TOKEN__"
            )
            sample.write_text(sample_text)
            script = self._seed_script(tmp) + 'owntone_seed_config "deadbeefcafe1234"\n'
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            config = Path(tmp) / "var/owntone/owntone.conf"
            content = config.read_text()
            self.assertEqual(config.stat().st_mode & 0o777, 0o600)
            self.assertIn('uid = "owntone"', content)
            self.assertIn('bind_address = "127.0.0.1"', content)
            self.assertIn("port = 18104", content)
            self.assertIn('admin_password = "deadbeefcafe1234"', content)
            self.assertIn(f'db_path = "{tmp}/var/owntone/songs3.db"', content)
            self.assertIn(f'cache_dir = "{tmp}/var/owntone/cache"', content)
            self.assertIn(f'logfile = "{tmp}/var/owntone/owntone.log"', content)
            self.assertIn(f'directories = {{ "{tmp}/var/owntone/music" }}', content)
            self.assertNotIn("__OWNTONE_VAR_TOKEN__", content)
            self.assertNotIn("/opt/brew", content)
            self.assertNotIn('uid = "nobody"', content)
            # Pristine sample is untouched.
            self.assertEqual(sample.read_text(), sample_text)

    def test_seed_config_preserves_existing_and_honours_bind_port(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.conf"
            sample.write_text(self._SAMPLE)
            config = Path(tmp) / "var/owntone/owntone.conf"
            config.parent.mkdir(parents=True)
            config.write_text("# operator-edited config\nport = 19000\n")
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
                "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                + _extract_function(self.installer, "owntone_seed_config")
                + f'\nOWNTONE_VAR_DIR="{tmp}/var/owntone"\n'
                + f'OWNTONE_CONFIG_FILE="{config}"\n'
                + f'OWNTONE_SAMPLE_CONFIG="{sample}"\n'
                + 'OWNTONE_HOST="0.0.0.0"\nOWNTONE_PORT="3689"\n'
                + 'owntone_seed_config "newpassword"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                config.read_text(), "# operator-edited config\nport = 19000\n"
            )
            self.assertIn("preserved", result.stdout)

            # Fresh seed honours a validated non-default host/port.
            config.unlink()
            script2 = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
                "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                + _extract_function(self.installer, "owntone_seed_config")
                + f'\nOWNTONE_VAR_DIR="{tmp}/var/owntone"\n'
                + f'OWNTONE_CONFIG_FILE="{config}"\n'
                + f'OWNTONE_SAMPLE_CONFIG="{sample}"\n'
                + 'OWNTONE_HOST="0.0.0.0"\nOWNTONE_PORT="3689"\n'
                + 'owntone_seed_config "newpassword"\n'
            )
            result2 = self.run_bash(script2)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            seeded = config.read_text()
            self.assertIn('bind_address = "0.0.0.0"', seeded)
            self.assertIn("port = 3689", seeded)
            self.assertIn('admin_password = "newpassword"', seeded)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('NSAPP="owntone"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_owntone_host=", self.ct)
        self.assertIn("export var_owntone_port=", self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("wait -n", text, name)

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
        self.assertIn('OWNTONE_VERSION="${OWNTONE_VERSION:-latest}"', self.installer)
        self.assertIn(
            'tap_pkg_install owntone "$OWNTONE_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertNotRegex(self.installer, r"(?m)^\s*TAP_RELEASE_BASE=")
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=owntone", self.installer)
        self.assertIn(
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/owntone/current/bin/owntone /usr/local/bin/owntone",
            self.installer,
        )

    def test_ct_update_uses_pinned_version_and_rollback_probe(self) -> None:
        self.assertNotIn("TAP_RELEASE_BASE=", self.ct)
        self.assertIn('local version="${OWNTONE_VERSION:-latest}"', self.ct)
        self.assertIn(
            'tap_pkg_update owntone "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback owntone", self.ct)
        self.assertGreaterEqual(self.ct.count("owntone_wait_for_health"), 3)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$OWNTONE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$OWNTONE_CONFIG_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("never printed", self.installer)
        secret_vars = (
            "owntone_admin_password",
            "OWNTONE_ADMIN_PASSWORD",
            "admin_password",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_stable_config_path_and_runtime_dirs(self) -> None:
        self.assertIn('OWNTONE_VAR_DIR="/opt/owntone/var/owntone"', self.installer)
        self.assertIn(
            'OWNTONE_CONFIG_FILE="${OWNTONE_VAR_DIR}/owntone.conf"',
            self.installer,
        )
        self.assertIn('OWNTONE_ENV_FILE="/opt/owntone/owntone.env"', self.installer)
        self.assertIn(
            'OWNTONE_CONFIG_FILE="/opt/owntone/var/owntone/owntone.conf"', self.ct
        )
        self.assertIn('OWNTONE_ENV_FILE="/opt/owntone/owntone.env"', self.ct)
        self.assertIn("/opt/owntone/current/share/owntone/owntone.conf", self.installer)
        self.assertIn(
            'OWNTONE_SAMPLE_CONFIG="/opt/owntone/current/share/owntone/owntone.conf"',
            self.installer,
        )
        self.assertIn('directories = { \\"$esc_var/music\\" }', self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${OWNTONE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/owntone -f", self.installer)
        self.assertIn("User=owntone", self.installer)
        self.assertIn(
            "ln -sf /opt/owntone/current/bin/owntone /usr/local/bin/owntone",
            self.installer,
        )
        self.assertIn("systemctl enable -q owntone", self.installer)
        self.assertIn("systemctl restart owntone", self.installer)
        self.assertIn("avahi-daemon", self.installer)

    def test_runtime_libraries_installed_and_probe_in_both_scripts(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "libavahi-client3",
            "libconfuse2",
            "libcurl4t64",
            "libevent-2.1-7t64",
            "libjson-c5",
            "libplist-2.0-4",
            "libprotobuf-c1",
            "libsodium23",
            "libsqlite3-0",
            "libunistring5",
            "libwebsockets19t64",
            "libxml2",
            "libavcodec61",
            "libavformat61",
            "zlib1g",
        ):
            self.assertIn(pkg, deps)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/config", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("owntone_wait_for_health", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "owntone")
        self.assertEqual(self.meta["name"], "OwnTone")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18104)
        self.assertEqual(
            self.meta["config_path"], "/opt/owntone/var/owntone/owntone.conf"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/owntone.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 1024)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("no default accounts", notes)
        self.assertIn("admin_password", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("29.4", notes)
        self.assertIn("fails closed", notes)
        self.assertIn("GPL-2.0-or-later", notes)
        self.assertIn("avahi-daemon", notes)
        self.assertIn("127.0.0.1:18104", notes)

    def test_metadata_resources_match_ct_defaults(self) -> None:
        for var, key in (("cpu", "cpu"), ("ram", "ram"), ("disk", "hdd")):
            match = re.search(rf'^var_{var}="\$\{{var_{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(
                int(match.group(1)), self.meta["install_methods"][0]["resources"][key]
            )
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)


if __name__ == "__main__":
    unittest.main()
