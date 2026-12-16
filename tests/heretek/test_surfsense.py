#!/usr/bin/env python3
"""Regression tests for the SurfSense LXC installer (issue #399).

Covers the contract the SurfSense installer must keep:
  * ct script first three lines stay fixed and NSAPP is pinned to the
    hyphen-free slug matching install/surfsense-install.sh,
  * installation consumes the homebrew-tap standalone surfsense package
    through tap_pkg_install with exact version pin 2.4.0 and the
    per-package surfsense-latest release base, failing closed until the
    standalone artifact is published,
  * Node 24 (setup_nodejs), Caddy (Debian apt) and the runtime host
    libraries are provisioned in-container,
  * SURFSENSE_LOCAL_SECRET is generated once into the mode-0600 env file
    /opt/surfsense/surfsense.env, never printed, never regenerated over an
    existing env file; the app password stays first-visit-created unless
    the operator sets SURFSENSE_PASSWORD,
  * host/port/allowed-hosts validation accepts only bounded values,
  * install and update gate on a bounded GET /api/health probe and the
    update rolls back and re-probes when restart/probe fails, conditional
    on tap_pkg_update actually swapping current,
  * catalog metadata matches ct defaults and documents first-run setup,
    secrets, loopback/TLS, update pin limitation and license/scoping.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, launcher contract and JSON metadata. Requires bash and python3.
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
INSTALLER = REPO_ROOT / "install" / "surfsense-install.sh"
CT = REPO_ROOT / "ct" / "surfsense.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "surfsense.json"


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


class SurfsenseInstallerTests(unittest.TestCase):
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

    # --- behavioral: validators ---------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "surfsense_host_valid")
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
            '  if surfsense_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "surfsense_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + fn
            + (
                "\nfor p in 18142 1 65535 0 65536 abc '' 18x; do\n"
                '  if surfsense_port_valid SURFSENSE_PORT "$p" 2>/dev/null; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
        )
        proc = subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("18142", "1", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", "", "18x"):
            self.assertIn(f"BAD {port}", lines)

    def test_allowed_hosts_validation(self) -> None:
        fn = _extract_function(self.installer, "surfsense_allowed_hosts_valid")
        valid = ["", "surfsense.example.com", "surfsense.lan,192.168.1.20"]
        invalid = [
            "has space",
            "host;rm -rf /",
            "http://x.com",
            "a,,b",
            "a/b",
            "a$(id)",
            "a.example.com:99999x",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if surfsense_allowed_hosts_valid "$h"; then echo "OK:$h"; else echo "BAD:$h"; fi\n'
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
        for hosts in valid:
            self.assertIn(f"OK:{hosts}", lines)
        for hosts in invalid:
            self.assertIn(f"BAD:{hosts}", lines)

    # --- behavioral: env-file parsing + probe host --------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        names = (
            ("surfsense_config_host", "surfsense_config_port")
            if "surfsense_config_host()" in source
            else ("surfsense_env_host", "surfsense_env_port")
        )
        helpers = "\n".join(
            _extract_function(source, name)
            for name in ("surfsense_env_value", *names, "surfsense_probe_host")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "surfsense.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nSURFSENSE_ENV_FILE="{env_file}"\n'
                + 'SURFSENSE_HOST="127.0.0.1"\n'
                + 'SURFSENSE_PORT="18142"\n'
                + f'printf "host=%s\\n" "$({names[0]})"\n'
                + f'printf "port=%s\\n" "$({names[1]})"\n'
                + 'printf "probe=%s\\n" "$(surfsense_probe_host "$('
                + names[0]
                + ')")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "SURFSENSE_HOST=127.0.0.1\nSURFSENSE_PORT=18142\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18142", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(
            self.installer, "SURFSENSE_HOST=0.0.0.0\nSURFSENSE_PORT=4929\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "4929")
        out = self._run_env_helpers(
            self.installer, "SURFSENSE_HOST=192.168.31.10\nSURFSENSE_PORT=18142\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "SURFSENSE_PORT=abc\n",
            "SURFSENSE_PORT=99999\n",
            "SURFSENSE_PORT=0\n",
            "SURFSENSE_HOST=not a host\nSURFSENSE_PORT=18142\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18142")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: env seeding / preservation ------------------------

    def _run_seed(self, initial: str | None, secret: str) -> tuple[str, str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("surfsense_env_value", "surfsense_seed_env")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "surfsense.env"
            if initial is not None:
                env_file.write_text(initial)
                env_file.chmod(0o644)
            script = (
                helpers
                + f'\nSURFSENSE_ENV_FILE="{env_file}"\n'
                + 'SURFSENSE_HOST="127.0.0.1"\n'
                + 'SURFSENSE_PORT="18142"\n'
                + f'SURFSENSE_VAR_DIR="{tmp}/var/surfsense"\n'
                + 'SURFSENSE_ALLOWED_HOSTS="surfsense.lan"\n'
                + f'printf "result=%s\\n" "$(surfsense_seed_env "{secret}")"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            mode = int(oct(env_file.stat().st_mode)[-3:], 8)
            return env_file.read_text(), result.stdout, mode

    def test_seed_creates_mode600_env_without_printing_secret(self) -> None:
        content, out, mode = self._run_seed(None, "deadbeef" * 4)
        self.assertEqual(mode, 0o600)
        self.assertIn("result=created", out)
        self.assertNotIn("deadbeef", out)
        self.assertIn("SURFSENSE_LOCAL_SECRET=" + "deadbeef" * 4, content)
        self.assertIn("SURFSENSE_HOST=127.0.0.1", content)
        self.assertIn("SURFSENSE_PORT=18142", content)
        self.assertIn("SURFSENSE_VAR=/", content)
        self.assertIn("SURFSENSE_ALLOWED_HOSTS=surfsense.lan", content)
        self.assertNotIn("SURFSENSE_PASSWORD=my", content)
        self.assertIn("#   SURFSENSE_PASSWORD=<strong password>", content)

    def test_seed_preserves_existing_env_and_tightens_mode(self) -> None:
        original = (
            "SURFSENSE_LOCAL_SECRET=oldsecret\n"
            "SURFSENSE_PASSWORD=my-operator-password\n"
            "SURFSENSE_HOST=127.0.0.1\n"
            "SURFSENSE_PORT=18142\n"
        )
        content, out, mode = self._run_seed(original, "newsecret")
        self.assertEqual(mode, 0o600)
        self.assertIn("result=preserved", out)
        self.assertEqual(content, original)
        self.assertNotIn("newsecret", out)
        self.assertNotIn("newsecret", content)

    # --- behavioral: bounded health probe ------------------------------

    def test_health_probe_url_and_bounds_for_both_scripts(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18142/api/health"),
            ("0.0.0.0", "http://127.0.0.1:18142/api/health"),
            ("192.168.31.10", "192.168.31.10:18142/api/health"),
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            host_fn = (
                "surfsense_config_host"
                if "surfsense_config_host()" in source
                else "surfsense_env_host"
            )
            port_fn = (
                "surfsense_config_port"
                if "surfsense_config_port()" in source
                else "surfsense_env_port"
            )
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "surfsense_env_value",
                    host_fn,
                    port_fn,
                    "surfsense_probe_host",
                    "surfsense_health_once",
                    "surfsense_wait_for_health",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "surfsense.env"
                        env_file.write_text(
                            f"SURFSENSE_HOST={bind}\nSURFSENSE_PORT=18142\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nSURFSENSE_ENV_FILE="{env_file}"\n'
                            + 'SURFSENSE_HOST="127.0.0.1"\n'
                            + 'SURFSENSE_PORT="18142"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" > "$curl_args_file";'
                            + ' printf \'{"status":"ok"}\\n200\'; }\n'
                            + "surfsense_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("--proto", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(arg.startswith("http://") for arg in args), args
                        )

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="surfsense"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_surfsense_host=", self.ct)
        self.assertIn("export var_surfsense_port=", self.ct)
        self.assertIn("export var_surfsense_allowed_hosts=", self.ct)

    def test_no_agent_ready_banner_or_wait_n(self) -> None:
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
            self.assertNotIn("/Users/", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ---------------------------------------

    def test_tap_install_with_exact_pin_and_release_base(self) -> None:
        self.assertIn('SURFSENSE_VERSION="${SURFSENSE_VERSION:-2.4.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install surfsense "$SURFSENSE_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("surfsense-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=surfsense", self.installer)
        self.assertIn("releases-shaped manifest", self.installer)

    def test_ct_update_pinned_exact_and_conditional_rollback(self) -> None:
        self.assertIn("surfsense-latest", self.ct)
        self.assertIn('local version="2.4.0"', self.ct)
        self.assertIn('tap_pkg_update surfsense "$version"', self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback surfsense", self.ct)
        self.assertGreaterEqual(self.ct.count("surfsense_wait_for_health"), 2)

    def test_runtime_provisioning(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('if [[ "$node_major" != "24" ]]', self.installer)
        self.assertIn("caddy", self.installer)
        self.assertIn("libgomp1", self.installer)
        self.assertIn("libvulkan1", self.installer)
        self.assertIn("libssl3t64", self.installer)
        self.assertIn("systemctl disable --now caddy.service", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$SURFSENSE_ENV_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("surfsense_local_secret", line, line)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("SURFSENSE_LOCAL_SECRET=", line, line)
        # No default application password is generated or seeded as active.
        self.assertNotIn("SURFSENSE_PASSWORD=change", self.installer)
        self.assertIn("#   SURFSENSE_PASSWORD=<strong password>", self.installer)

    def test_stable_paths_outside_versioned_keg(self) -> None:
        self.assertIn(
            'SURFSENSE_ENV_FILE="/opt/surfsense/surfsense.env"', self.installer
        )
        self.assertIn('SURFSENSE_ENV_FILE="/opt/surfsense/surfsense.env"', self.ct)
        self.assertIn(
            'SURFSENSE_VAR_DIR="/opt/surfsense/var/surfsense"', self.installer
        )
        self.assertIn("SURFSENSE_VAR=", self.installer)
        self.assertIn('mkdir -p "$SURFSENSE_VAR_DIR"', self.installer)
        self.assertIn("chmod 700 /opt/surfsense/var", self.installer)

    def test_service_wiring_and_no_external_datastore(self) -> None:
        self.assertIn("EnvironmentFile=${SURFSENSE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/surfsense", self.installer)
        self.assertIn("WorkingDirectory=/opt/surfsense", self.installer)
        self.assertIn(
            "ln -sf /opt/surfsense/current/bin/surfsense /usr/local/bin/surfsense",
            self.installer,
        )
        self.assertIn("systemctl enable -q surfsense", self.installer)
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertNotIn("redis-server", self.installer)

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("surfsense_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn('"status"', text, name)

    def test_ct_footer_mentions_loopback_and_pin_limitation(self) -> None:
        self.assertIn("127.0.0.1:18142", self.ct)
        self.assertIn("surfsense-latest", self.ct)
        self.assertIn("2.4.0", self.ct)
        self.assertIn("Apache-2.0", self.ct)
        self.assertIn("SURFSENSE_LOCAL_SECRET", self.ct)
        # The dashboard address carries an explicit http:// scheme (no
        # scheme-less `${IP}:port` banner literal).
        self.assertIn("http://${IP}:18142", self.ct)
        self.assertNotRegex(self.ct, r"(?<!://)\$\{IP\}:18142")

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "surfsense")
        self.assertEqual(self.meta["name"], "SurfSense")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18142)
        self.assertEqual(self.meta["config_path"], "/opt/surfsense/surfsense.env")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertIn(12, self.meta["categories"])
        self.assertIn(20, self.meta["categories"])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/surfsense.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 8192)
        self.assertEqual(resources["hdd"], 32)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("First run", notes)
        self.assertIn("first browser visit", notes.lower())
        self.assertIn("SURFSENSE_PASSWORD", notes)
        self.assertIn("SURFSENSE_LOCAL_SECRET", notes)
        self.assertIn("127.0.0.1:18142", notes)
        self.assertIn("TLS", notes)
        self.assertIn("SURFSENSE_AUTH=none", notes)
        self.assertIn("SQLite", notes)
        self.assertIn("PostgreSQL/Redis", notes)
        self.assertIn("Apache-2.0", notes)
        self.assertIn("2.4.0", notes)
        self.assertIn("fail closed", notes)
        self.assertIn("LibreOffice", notes)


if __name__ == "__main__":
    unittest.main()
