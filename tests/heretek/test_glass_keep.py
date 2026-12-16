#!/usr/bin/env python3
"""Regression tests for the Glass Keep LXC installer (issue #343).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install glass-keep`` with an exact pin variable (default
    1.0.22, the formula/registry version), the per-package release base
    and Node 24, failing closed until the artifact is published,
  * JWT_SECRET and first-boot admin credentials are generated once into
    a mode-0600 env file plus a mode-0600 root-only credentials copy,
    never printed, never regenerated over an existing file, and SQLite
    state lives under a mode-0700 directory outside the versioned keg,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4,
  * install and update gate on a bounded GET /api/health probe and the
    update rolls back when the probe fails after a swap, with the exact
    1.0.22 pin documented for the releases-shaped manifest,
  * catalog metadata and script resources stay consistent.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3, openssl.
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
INSTALLER = REPO_ROOT / "install" / "glass-keep-install.sh"
CT = REPO_ROOT / "ct" / "glass-keep.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "glass-keep.json"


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


def _mode_of(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


class GlassKeepInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        if shutil.which("openssl") is None:
            raise unittest.SkipTest("requires openssl")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(
        self, script: str, *, env: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess:
        run_env = os.environ.copy()
        run_env.update(env or {})
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
            env=run_env,
        )

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "glass_keep_host_valid")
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
            '  if glass_keep_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "glass_keep_port_valid")
        script = (
            'msg_error() { echo "ERROR: $*"; }\n'
            + fn
            + "\nfor p in 18065 1 65535 abc 0 65536 ''; do\n"
            + '  if glass_keep_port_valid GLASS_KEEP_PORT "$p" >/dev/null 2>&1; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("18065", "1", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("abc", "0", "65536", ""):
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env parsing + probe host (installer & ct) --------

    def _run_config_helpers(self, source: str, env_content: str) -> dict[str, str]:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "glass_keep_env_value",
                "glass_keep_env_host",
                "glass_keep_env_port",
                "glass_keep_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "glass-keep.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nGLASS_KEEP_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(glass_keep_env_host)"\n'
                + 'printf "port=%s\\n" "$(glass_keep_env_port)"\n'
                + 'printf "probe=%s\\n" "$(glass_keep_probe_host "$(glass_keep_env_host)")"\n'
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
                    source, "API_HOST=127.0.0.1\nAPI_PORT=18065\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18065", "probe": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(
            self.installer, "API_HOST=0.0.0.0\nAPI_PORT=8080\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "8080")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_config_helpers(
            self.installer, "API_HOST=192.168.31.10\nAPI_PORT=18065\n"
        )
        self.assertEqual(out["probe"], "192.168.31.10")
        out = self._run_config_helpers(self.installer, "API_HOST=localhost\n")
        self.assertEqual(out["probe"], "127.0.0.1")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "API_PORT=abc\n",
            "API_PORT=99999\n",
            "API_PORT=0\n",
            "API_HOST=not a host\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18065")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: health probe ------------------------------------

    def _run_probe(
        self, source: str, env_content: str, *, extra_env: dict[str, str] | None = None
    ) -> tuple[int, list[str], str]:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "glass_keep_env_value",
                "glass_keep_env_host",
                "glass_keep_env_port",
                "glass_keep_probe_host",
                "glass_keep_health_once",
                "glass_keep_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "glass-keep.env"
            env_file.write_text(env_content, encoding="utf-8")
            args_file = Path(tmp) / "curl_args"
            script = (
                'msg_error() { echo "ERROR: $*" >&2; }\n'
                + helpers
                + f'\nGLASS_KEEP_ENV_FILE="{env_file}"\n'
                + f'CURL_ARGS_FILE="{args_file}"\n'
                + 'curl() { printf "%s\\n" "$@" >>"$CURL_ARGS_FILE"; '
                + 'printf \'%s\\n%s\' \'{"ok":true,"env":"production","version":"1.0.22"}\' "${FAKE_CURL_CODE:-200}"; }\n'
                + "glass_keep_wait_for_health\n"
            )
            env = dict(extra_env or {})
            env["FAKE_CURL_CODE"] = "200"
            result = self.run_bash(script, env=env)
            args = args_file.read_text().splitlines() if args_file.exists() else []
            return result.returncode, args, result.stderr

    def test_health_probe_urls_and_bounds(self) -> None:
        cases = (
            (
                "API_HOST=127.0.0.1\nAPI_PORT=18065\n",
                "127.0.0.1",
                "http://127.0.0.1:18065/api/health",
            ),
            (
                "API_HOST=0.0.0.0\nAPI_PORT=18065\n",
                "127.0.0.1",
                "http://127.0.0.1:18065/api/health",
            ),
            (
                "API_HOST=192.168.31.10\nAPI_PORT=18065\n",
                "192.168.31.10",
                "http://192.168.31.10:18065/api/health",
            ),
            ("API_PORT=8080\n", "127.0.0.1", "http://127.0.0.1:8080/api/health"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            for env_content, _, expected_url in cases:
                with self.subTest(source=name, env=env_content):
                    rc, args, stderr = self._run_probe(source, env_content)
                    self.assertEqual(rc, 0, stderr)
                    self.assertIn(expected_url, args)
                    self.assertIn("--proto", args)
                    self.assertEqual(args[args.index("--proto") + 1], "http")
                    self.assertIn("--max-time", args)
                    self.assertEqual(args[args.index("--max-time") + 1], "5")

    def test_health_probe_honors_scheme_knob_and_rejects_invalid(self) -> None:
        rc, args, stderr = self._run_probe(
            self.installer,
            "API_HOST=127.0.0.1\nAPI_PORT=18065\n",
            extra_env={"GLASS_KEEP_PROBE_SCHEME": "https"},
        )
        self.assertEqual(rc, 0, stderr)
        self.assertIn("https://127.0.0.1:18065/api/health", args)
        self.assertEqual(args[args.index("--proto") + 1], "https")
        rc, args, stderr = self._run_probe(
            self.installer,
            "API_HOST=127.0.0.1\nAPI_PORT=18065\n",
            extra_env={"GLASS_KEEP_PROBE_SCHEME": "ftp"},
        )
        self.assertNotEqual(rc, 0)
        self.assertIn("Invalid GLASS_KEEP_PROBE_SCHEME", stderr)
        self.assertEqual(args, [])

    def test_health_once_requires_ok_true_body(self) -> None:
        fn = _extract_function(self.installer, "glass_keep_health_once")
        script = (
            fn
            + '\nFAKE_BODY="$1" FAKE_CODE="$2"\n'
            + 'curl() { printf \'%s\\n%s\' "$FAKE_BODY" "$FAKE_CODE"; }\n'
            + "if glass_keep_health_once http http://127.0.0.1:18065/api/health; then echo OK; else echo BAD; fi\n"
        )
        cases = (
            ('{"ok":true,"version":"1.0.22"}', "200", "OK"),
            ('{"ok":false}', "200", "BAD"),
            ('{"ok":true}', "503", "BAD"),
            ("not-json", "200", "BAD"),
        )
        for body, code, expected in cases:
            with self.subTest(body=body, code=code):
                # Pass body/code via positional arguments to the script.
                proc = subprocess.run(
                    ["bash", "-c", script, "bash", body, code],
                    capture_output=True,
                    text=True,
                    timeout=60,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.strip(), expected)

    # --- behavioral: env seeding & preservation -----------------------

    def _seed_vars(self, tmp: Path) -> str:
        return (
            f'GLASS_KEEP_DIR="{tmp}/opt/glass-keep"\n'
            + f'GLASS_KEEP_ENV_FILE="{tmp}/opt/glass-keep/glass-keep.env"\n'
            + f'GLASS_KEEP_CREDS_FILE="{tmp}/root/glass-keep-credentials.txt"\n'
            + f'GLASS_KEEP_STATE_DIR="{tmp}/opt/glass-keep/state"\n'
            + 'GLASS_KEEP_HOST="127.0.0.1"\n'
            + 'GLASS_KEEP_PORT="18065"\n'
        )

    def _seed_helpers(self) -> str:
        return "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "glass_keep_env_value",
                "glass_keep_write_creds_from_env",
                "glass_keep_seed_env",
            )
        )

    def test_seed_env_generates_once_mode600_and_never_prints(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            container = root / "root" / "glass-keep-credentials.txt"
            script = (
                "set -euo pipefail\n"
                + self._seed_helpers()
                + "\n"
                + self._seed_vars(root)
                + f'mkdir -p "{container.parent}"\n'
                + "glass_keep_seed_env\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            env_file = Path(tmp) / "opt" / "glass-keep" / "glass-keep.env"
            state_dir = Path(tmp) / "opt" / "glass-keep" / "state"
            creds_file = container
            self.assertTrue(env_file.is_file())
            self.assertEqual(_mode_of(env_file), 0o600)
            self.assertEqual(_mode_of(state_dir), 0o700)
            self.assertTrue(creds_file.is_file())
            self.assertEqual(_mode_of(creds_file), 0o600)
            env_text = env_file.read_text()
            creds_text = creds_file.read_text()
            self.assertRegex(env_text, r"(?m)^JWT_SECRET=[0-9a-f]{64}$")
            self.assertRegex(env_text, r"(?m)^INITIAL_ADMIN_PASSWORD=[0-9a-f]{32}$")
            self.assertIn("INITIAL_ADMIN_USERNAME=admin", env_text)
            self.assertIn("ALLOW_REGISTRATION=false", env_text)
            self.assertIn(f"DB_FILE={state_dir}/notes.db", env_text)
            self.assertIn(f"AI_CACHE_DIR={state_dir}/ai-models", env_text)
            self.assertIn("API_HOST=127.0.0.1", env_text)
            self.assertIn("API_PORT=18065", env_text)
            self.assertIn("NODE_ENV=production", env_text)
            jwt = re.search(r"(?m)^JWT_SECRET=([0-9a-f]{64})$", env_text)
            pwd = re.search(r"(?m)^INITIAL_ADMIN_PASSWORD=([0-9a-f]{32})$", env_text)
            self.assertIsNotNone(jwt)
            self.assertIsNotNone(pwd)
            self.assertIn(f"JWT_SECRET={jwt.group(1)}", creds_text)
            self.assertIn(f"INITIAL_ADMIN_PASSWORD={pwd.group(1)}", creds_text)
            # Secrets are written to files, never echoed to stdout/stderr.
            self.assertNotIn(jwt.group(1), result.stdout + result.stderr)
            self.assertNotIn(pwd.group(1), result.stdout + result.stderr)

    def test_seed_env_preserves_existing_env_and_creds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_dir = root / "opt" / "glass-keep"
            env_dir.mkdir(parents=True)
            creds_dir = root / "root"
            creds_dir.mkdir(parents=True)
            env_file = env_dir / "glass-keep.env"
            creds_file = creds_dir / "glass-keep-credentials.txt"
            original = (
                "JWT_SECRET=existing-secret-value-1234567890\n"
                "INITIAL_ADMIN_USERNAME=admin\n"
                "INITIAL_ADMIN_PASSWORD=existing-admin-pass\n"
                "API_HOST=0.0.0.0\n"
                "API_PORT=19000\n"
            )
            env_file.write_text(original, encoding="utf-8")
            env_file.chmod(0o600)
            script = (
                "set -euo pipefail\n"
                + self._seed_helpers()
                + "\n"
                + self._seed_vars(root)
                + "glass_keep_seed_env\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(), original)
            self.assertTrue(creds_file.is_file())
            self.assertEqual(_mode_of(creds_file), 0o600)
            self.assertIn(
                "JWT_SECRET=existing-secret-value-1234567890", creds_file.read_text()
            )
            self.assertNotIn(
                "existing-secret-value-1234567890", result.stdout + result.stderr
            )
            # A second seed call leaves both files byte-identical.
            creds_before = creds_file.read_text()
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(), original)
            self.assertEqual(creds_file.read_text(), creds_before)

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
        self.assertIn('NSAPP="glass-keep"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_glass_keep_host=", self.ct)
        self.assertIn("export var_glass_keep_port=", self.ct)
        self.assertIn('APP="Glass Keep"', self.ct)

    def test_no_agent_ready_banner_or_machine_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'GLASS_KEEP_VERSION="${GLASS_KEEP_VERSION:-1.0.22}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install glass-keep "$GLASS_KEEP_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("glass-keep-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=glass-keep", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("requires Node 24.x", self.installer)

    def test_ct_update_uses_exact_pin_and_rollback(self) -> None:
        self.assertIn("glass-keep-latest", self.ct)
        self.assertIn('local version="1.0.22"', self.ct)
        self.assertIn(
            'tap_pkg_update glass-keep "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback glass-keep", self.ct)
        self.assertIn("glass_keep_rollback_and_probe", self.ct)
        # Update probes on success and both rollback paths probe again.
        self.assertGreaterEqual(self.ct.count("glass_keep_wait_for_health"), 3)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -hex 16", self.installer)
        self.assertIn('chmod 600 "$GLASS_KEEP_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$GLASS_KEEP_CREDS_FILE"', self.installer)
        self.assertIn('chmod 700 "$GLASS_KEEP_STATE_DIR"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("never printed", self.installer)
        # No msg_* line may interpolate a generated secret value (naming
        # the env keys for the operator is fine; interpolating them is not).
        secret_refs = (
            "jwt_secret",
            "admin_password",
            "${JWT_SECRET}",
            "$JWT_SECRET",
            "${INITIAL_ADMIN_PASSWORD}",
            "$INITIAL_ADMIN_PASSWORD",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for ref in secret_refs:
                    self.assertNotIn(ref, line, line)

    def test_env_and_state_paths_stable_outside_keg(self) -> None:
        self.assertIn(
            'GLASS_KEEP_ENV_FILE="/opt/glass-keep/glass-keep.env"', self.installer
        )
        self.assertIn('GLASS_KEEP_ENV_FILE="/opt/glass-keep/glass-keep.env"', self.ct)
        self.assertIn('GLASS_KEEP_STATE_DIR="/opt/glass-keep/state"', self.installer)
        self.assertIn("DB_FILE=%s/notes.db", self.installer)
        self.assertIn("AI_CACHE_DIR=%s/ai-models", self.installer)
        self.assertIn("/root/glass-keep-credentials.txt", self.installer)

    def test_service_wiring_and_launcher_node_check(self) -> None:
        self.assertIn("EnvironmentFile=${GLASS_KEEP_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/glass-keep", self.installer)
        self.assertIn("WorkingDirectory=/opt/glass-keep", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn(
            "ln -sf /opt/glass-keep/current/bin/glass-keep /usr/local/bin/glass-keep",
            self.installer,
        )
        self.assertIn("GLASS_KEEP_NODE=", self.installer)
        self.assertIn("systemctl enable -q glass-keep", self.installer)
        self.assertIn("/api/health", self.installer)
        self.assertIn("/api/health", self.ct)

    def test_probe_is_bounded_and_avoids_cleartext_literal(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("--max-time 5", source, name)
            self.assertIn("--connect-timeout 2", source, name)
            self.assertIn("SECONDS + 180", source, name)
            self.assertIn("GLASS_KEEP_PROBE_SCHEME", source, name)
            self.assertNotIn('"http://${probe_host}', source, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "glass-keep")
        self.assertEqual(self.meta["name"], "Glass Keep")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["categories"], [12])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["interface_port"], 18065)
        self.assertEqual(self.meta["config_path"], "/opt/glass-keep/glass-keep.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/glass-keep.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("first run", notes.lower())
        self.assertIn("JWT_SECRET", notes)
        self.assertIn("INITIAL_ADMIN_PASSWORD", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("TLS", notes)
        self.assertIn("18065", notes)
        self.assertIn("llama-server", notes)
        self.assertIn("1.0.22", notes)
        self.assertIn("MIT", notes)
        self.assertIn("loopback", notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})


if __name__ == "__main__":
    unittest.main()
