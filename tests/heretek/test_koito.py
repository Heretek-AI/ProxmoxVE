#!/usr/bin/env python3
"""Regression tests for the Koito LXC installer (native Go + Yarn build).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation builds directly from upstream GitHub release source
    using Node.js + Yarn 4.14.1 (pre-compressed React Router SPA) and
    Go (CGO_ENABLED=1 linking Debian libvips42t64/libvips-dev) without
    tap-pkg, staging releases under /opt/koito/releases and swapping
    /opt/koito/current,
  * host libvips42t64/libvips-dev is installed and verified in the loader
    cache, while Koito stays SQLite-only with no PostgreSQL provisioning
    and documents that KOITO_DATABASE_URL must stay unset,
  * the generated admin password is written once into a mode-0600 env
    file outside versioned releases, never printed, never regenerated over
    an existing file, and an operator copy is mode 0600,
  * bind/port validation is behavioural, health probes are bounded and
    scheme-safe for loopback vs LAN binds, and the updater stages the
    native build before restarting, probes, and rolls back on failure,
  * metadata fields/resources match the ct script defaults.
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
INSTALLER = REPO_ROOT / "install" / "koito-install.sh"
CT = REPO_ROOT / "ct" / "koito.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "koito.json"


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


class KoitoInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: bind / port validators --------------------------

    def test_bind_validation(self) -> None:
        fn = _extract_function(self.installer, "koito_bind_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "::1",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r b; do\n"
            '  if koito_bind_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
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

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "koito_port_valid")
        cases = {
            "1": 0,
            "18117": 0,
            "65535": 0,
            "<empty>": 1,
            "0": 1,
            "65536": 1,
            "99999": 1,
            "abc": 1,
            "18117x": 1,
            "08117": 1,
        }
        script = (
            "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
            + fn
            + "\nwhile IFS='|' read -r p expected; do\n"
            '  if [[ "$p" == "<empty>" ]]; then p=""; fi\n'
            '  if koito_port_valid TEST_PORT "$p"; then rc=0; else rc=1; fi\n'
            '  printf "%s rc=%s\\n" "${p:-<empty>}" "$rc"\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(f"{p}|{rc}" for p, rc in cases.items()) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port, rc in cases.items():
            self.assertIn(f"{port} rc={rc}", lines)

    # --- behavioral: env parsing, probe host, bounded probe ----------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        host_fn = "koito_env_host" if source is self.installer else "koito_config_host"
        port_fn = "koito_env_port" if source is self.installer else "koito_config_port"
        helpers = "\n".join(
            _extract_function(source, name)
            for name in ("koito_env_value", host_fn, port_fn, "koito_probe_host")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "koito.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nKOITO_ENV_FILE="{env_file}"\n'
                + 'KOITO_BIND_ADDR="127.0.0.1"\n'
                + 'KOITO_LISTEN_PORT="18117"\n'
                + f'printf "host=%s\\n" "$({host_fn})"\n'
                + f'printf "port=%s\\n" "$({port_fn})"\n'
                + f'printf "probe=%s\\n" "$(koito_probe_host "$({host_fn})")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parsing_loopback_and_lan_binds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "KOITO_BIND_ADDR=127.0.0.1\nKOITO_LISTEN_PORT=18117\n",
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18117", "probe": "127.0.0.1"},
                )
                out = self._run_env_helpers(
                    source,
                    "KOITO_BIND_ADDR=0.0.0.0\nKOITO_LISTEN_PORT=4110\n",
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "4110")
                out = self._run_env_helpers(
                    source,
                    "KOITO_BIND_ADDR=192.168.31.10\nKOITO_LISTEN_PORT=18117\n",
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_env_helpers(
                    source,
                    "KOITO_BIND_ADDR=localhost\nKOITO_LISTEN_PORT=18117\n",
                )
                self.assertEqual(out["probe"], "127.0.0.1")

    def test_env_parsing_malformed_falls_back(self) -> None:
        for content in (
            "KOITO_LISTEN_PORT=abc\n",
            "KOITO_LISTEN_PORT=99999\n",
            "KOITO_LISTEN_PORT=0\n",
            "KOITO_BIND_ADDR=not a host\nKOITO_LISTEN_PORT=18117\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18117")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_health_probe_is_bounded_and_scheme_safe(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18117/apis/web/v1/health"),
            ("0.0.0.0", "http://127.0.0.1:18117/apis/web/v1/health"),
            ("localhost", "http://127.0.0.1:18117/apis/web/v1/health"),
            ("192.168.31.10", "http://192.168.31.10:18117/apis/web/v1/health"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${probe_host}', source, name)
            host_fn = (
                "koito_env_host" if source is self.installer else "koito_config_host"
            )
            port_fn = (
                "koito_env_port" if source is self.installer else "koito_config_port"
            )
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "koito_env_value",
                    host_fn,
                    port_fn,
                    "koito_probe_host",
                    "koito_health_once",
                    "koito_wait_for_health",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "koito.env"
                        env_file.write_text(
                            f"KOITO_BIND_ADDR={bind}\nKOITO_LISTEN_PORT=18117\n",
                            encoding="utf-8",
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nKOITO_ENV_FILE="{env_file}"\n'
                            + 'KOITO_BIND_ADDR="127.0.0.1"\n'
                            + 'KOITO_LISTEN_PORT="18117"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "koito_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("5", args)
                    self.assertIn("--proto", args)
                    self.assertIn("=http", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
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

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="Koito"', self.ct)
        self.assertIn('NSAPP="koito"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_koito_host=", self.ct)
        self.assertIn("export var_koito_port=", self.ct)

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

    # --- structural: installer ----------------------------------------

    def test_native_build_no_tap_dependency(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)

        self.assertIn('KOITO_VERSION="${KOITO_VERSION:-latest}"', self.installer)
        self.assertIn("gabehf/Koito", self.installer)
        self.assertIn("gabehf/Koito", self.ct)
        self.assertIn("@yarnpkg/cli-dist@4.14.1", self.installer)
        self.assertIn("@yarnpkg/cli-dist@4.14.1", self.ct)
        self.assertIn("CGO_ENABLED=1", self.installer)
        self.assertIn("CGO_ENABLED=1", self.ct)
        self.assertIn("NODE_VERSION=\"24\" setup_nodejs", self.installer)
        self.assertIn("setup_go", self.installer)

    def test_ct_update_stages_natively_and_gates_version_marker(self) -> None:
        self.assertIn("koito_build_staging", self.ct)
        self.assertIn("command -v go", self.ct)
        self.assertIn("command -v node", self.ct)
        self.assertIn("already at v${target_version}", self.ct)

    def test_sqlite_only_no_postgresql_and_libvips_host_dep(self) -> None:
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertNotIn("postgresql", self.installer.lower())
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        self.assertIn("libvips42t64", deps)
        self.assertIn("libvips-dev", deps)
        self.assertIn("openssl", deps)
        self.assertIn("curl", deps)
        self.assertIn("libvips\\.so\\.42", self.installer)
        self.assertIn("KOITO_DATABASE_URL", self.installer)
        self.assertIn("SQLite-only", self.installer)
        self.assertIn("KOITO_CONFIG_DIR", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$KOITO_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$KOITO_CREDS_FILE"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("KOITO_DEFAULT_PASSWORD=", self.installer)
        self.assertIn('chmod 700 "$KOITO_CONFIG_DIR"', self.installer)
        self.assertIn("umask 077", self.installer)
        secret_vars = (
            "koito_default_password",
            "ops_password",
            "KOITO_DEFAULT_PASSWORD=",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_seed_env_and_creds_behavioural_permissions_and_preservation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "koito_env_value",
                "koito_seed_env",
                "koito_write_creds",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "koito.env"
            creds_file = Path(tmp) / "koito-credentials.txt"
            messages = Path(tmp) / "messages"
            script = (
                'msg_info() { printf \'%s\\n\' "$*" >> "$MESSAGES"; }\n'
                'msg_ok() { printf \'%s\\n\' "$*" >> "$MESSAGES"; }\n'
                'msg_error() { printf \'%s\\n\' "$*" >> "$MESSAGES"; }\n'
                + helpers
                + f'\nKOITO_ENV_FILE="{env_file}"\n'
                + f'KOITO_CREDS_FILE="{creds_file}"\n'
                + f'MESSAGES="{messages}"\n'
                + 'KOITO_CONFIG_DIR="/opt/koito/var/koito/config"\n'
                + 'KOITO_BIND_ADDR="127.0.0.1"\n'
                + 'KOITO_LISTEN_PORT="18117"\n'
                + "koito_seed_env\n"
                + "koito_write_creds\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            env_text = env_file.read_text(encoding="utf-8")
            creds_text = creds_file.read_text(encoding="utf-8")
            match = re.search(
                r"^KOITO_DEFAULT_PASSWORD=([0-9a-f]{64})$", env_text, re.MULTILINE
            )
            self.assertIsNotNone(match, env_text)
            password = match.group(1)
            self.assertIn("KOITO_BIND_ADDR=127.0.0.1", env_text)
            self.assertIn("KOITO_LISTEN_PORT=18117", env_text)
            self.assertIn("KOITO_CONFIG_DIR=/opt/koito/var/koito/config", env_text)
            self.assertIn(f"KOITO_DEFAULT_PASSWORD={password}", creds_text)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(creds_file.stat().st_mode & 0o777, 0o600)
            # The generated password never appears in installer output.
            self.assertNotIn(password, result.stdout)
            self.assertNotIn(password, result.stderr)
            self.assertNotIn(password, messages.read_text(encoding="utf-8"))

            # Re-running preserves the existing env and credentials files
            # byte-for-byte (secrets never regenerated over existing files).
            original_env = env_file.read_bytes()
            original_creds = creds_file.read_bytes()
            env_file.chmod(0o644)
            rerun = self.run_bash(script)
            self.assertEqual(rerun.returncode, 0, rerun.stderr)
            self.assertEqual(env_file.read_bytes(), original_env)
            self.assertEqual(creds_file.read_bytes(), original_creds)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(creds_file.stat().st_mode & 0o777, 0o600)
            self.assertIn(
                "secrets not regenerated", messages.read_text(encoding="utf-8")
            )

    def test_config_path_stable_outside_keg(self) -> None:
        self.assertIn('KOITO_ENV_FILE="/opt/koito/koito.env"', self.installer)
        self.assertIn('KOITO_ENV_FILE="/opt/koito/koito.env"', self.ct)
        self.assertIn('KOITO_CONFIG_DIR="/opt/koito/var/koito/config"', self.installer)
        self.assertIn("/root/koito-credentials.txt", self.installer)

    def test_first_start_log_and_reset_documented(self) -> None:
        for text in (self.ct, self.installer, META.read_text(encoding="utf-8")):
            self.assertIn("journalctl -u koito", text)
            self.assertIn("reset-password", text)
            self.assertIn("KOITO_DEFAULT_PASSWORD", text)
            self.assertIn("libvips42t64", text.lower())

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${KOITO_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/koito", self.installer)
        self.assertIn(
            'ln -sf "${KOITO_CURRENT_LINK}/bin/koito" /usr/local/bin/koito',
            self.installer,
        )
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("systemctl enable -q koito", self.installer)

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/apis/web/v1/health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("koito_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("previous_target", self.ct)
        self.assertIn("koito_build_staging", self.ct)
        self.assertIn("koito_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("koito_wait_for_health"), 2)
        update_body = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update_body.index("koito_build_staging"),
            update_body.index("systemctl restart koito"),
        )
        self.assertLess(
            update_body.index("koito_wait_for_health"),
            update_body.index('>"$KOITO_VERSION_FILE"'),
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "koito")
        self.assertEqual(self.meta["name"], "Koito")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18117)
        self.assertEqual(self.meta["categories"], [13])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["config_path"], "/opt/koito/koito.env")
        self.assertEqual(
            self.meta["documentation"], "https://koito.io/reference/configuration/"
        )
        self.assertEqual(self.meta["website"], "https://koito.io/")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/koito.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 10)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("journalctl -u koito", notes)
        self.assertIn("18117", notes)
        self.assertIn("SQLite", notes)
        self.assertIn("KOITO_DATABASE_URL", notes)
        self.assertIn("libvips42t64", notes)
        self.assertIn("MIT", notes)


if __name__ == "__main__":
    unittest.main()
