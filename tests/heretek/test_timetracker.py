#!/usr/bin/env python3
"""Regression tests for the TimeTracker LXC installer (issue #370).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install timetracker`` with a pinned version variable
    (default 5.24.0, the formula tag) and the per-package
    ``timetracker-latest`` release base, failing closed until the
    artifact is published (the tap formula is currently bottle-only and
    its keg venv is bound to the Homebrew prefix),
  * the editable env file lives at ``/opt/timetracker/timetracker.env``
    outside the versioned tap keg, is seeded mode 0600 with a generated
    SECRET_KEY, is preserved (never regenerated) on reinstall/update,
    and its host/port parsing falls back safely on malformed values,
  * host validation accepts only the loopback bind the packaged launcher
    can honour, and port validation enforces 1-65535,
  * install and update gate on a bounded ``GET /_ready`` probe and the
    update rolls back conditionally when restart/probe fails after a
    swap, with the exact-version pin limitation documented,
  * the catalog JSON matches the ct defaults and documents first run,
    secrets, loopback/TLS, SQLite/PostgreSQL, updates and the missing
    standalone artifact.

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
INSTALLER = REPO_ROOT / "install" / "timetracker-install.sh"
CT = REPO_ROOT / "ct" / "timetracker.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "timetracker.json"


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


class TimeTrackerInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators --------------------------

    def test_host_validation_is_loopback_only(self) -> None:
        fn = _extract_function(self.installer, "timetracker_host_valid")
        valid = ["127.0.0.1", "localhost"]
        invalid = [
            "0.0.0.0",
            "::1",
            "127.0.0.2",
            "192.168.31.10",
            "example.com",
            "127.0.0.1/32",
            "host name",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if timetracker_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "timetracker_port_valid")
        valid = ["1", "80", "18060", "65535"]
        invalid = ["0", "65536", "99999", "abc", "-1", "18060 ", "1.5", ""]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if timetracker_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    # --- behavioral: env parsing + probe host (installer & ct) -------

    def _run_env_helpers(
        self, source: str, env_content: str | None, *, ct: bool = False
    ) -> dict:
        names = [
            "timetracker_env_value",
            "timetracker_host_valid",
            "timetracker_port_valid",
            "timetracker_probe_host",
            "timetracker_config_host" if ct else "timetracker_env_host",
            "timetracker_config_port" if ct else "timetracker_env_port",
        ]
        helpers = "\n".join(_extract_function(source, name) for name in names)
        host_fn = "timetracker_config_host" if ct else "timetracker_env_host"
        port_fn = "timetracker_config_port" if ct else "timetracker_env_port"
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "timetracker.env"
            if env_content is not None:
                env_file.write_text(env_content)
            script = (
                helpers
                + f'\nTIMETRACKER_ENV_FILE="{env_file}"\n'
                + 'TIMETRACKER_HOST="127.0.0.1"\n'
                + 'TIMETRACKER_PORT="18060"\n'
                + f'printf "host=%s\\n" "$({host_fn})"\n'
                + f'printf "port=%s\\n" "$({port_fn})"\n'
                + 'printf "probe=%s\\n" "$(timetracker_probe_host "$('
                + host_fn
                + ')")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        content = "PORT=18060\nTIMETRACKER_HOST=127.0.0.1\n"
        for name, source, is_ct in (
            ("install", self.installer, False),
            ("ct", self.ct, True),
        ):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content, ct=is_ct)
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18060", "probe": "127.0.0.1"},
                )

    def test_env_parse_custom_and_localhost(self) -> None:
        content = "PORT=18999\nTIMETRACKER_HOST=localhost\n"
        for name, source, is_ct in (
            ("install", self.installer, False),
            ("ct", self.ct, True),
        ):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content, ct=is_ct)
                self.assertEqual(
                    out,
                    {"host": "localhost", "port": "18999", "probe": "127.0.0.1"},
                )

    def test_env_parse_malformed_falls_back(self) -> None:
        cases = (
            ("PORT=abc\nTIMETRACKER_HOST=0.0.0.0\n", "18060", "127.0.0.1"),
            ("PORT=99999\nTIMETRACKER_HOST=192.168.1.5\n", "18060", "127.0.0.1"),
            ("PORT=0\n", "18060", "127.0.0.1"),
            ("", "18060", "127.0.0.1"),
        )
        for content, port, host in cases:
            for name, source, is_ct in (
                ("install", self.installer, False),
                ("ct", self.ct, True),
            ):
                with self.subTest(content=content, source=name):
                    out = self._run_env_helpers(source, content, ct=is_ct)
                    self.assertEqual(out["port"], port)
                    self.assertEqual(out["host"], host)
        for name, source, is_ct in (
            ("install", self.installer, False),
            ("ct", self.ct, True),
        ):
            with self.subTest(source=name, missing=True):
                out = self._run_env_helpers(source, None, ct=is_ct)
                self.assertEqual(out["port"], "18060")
                self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: env seeding + preservation -----------------------

    def _run_seed(self, existing: str | None, *, forbid_openssl: bool = False):
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("timetracker_seed_env", "timetracker_seed_env_if_missing")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_dir = Path(tmp) / "opt" / "timetracker"
            env_file = env_dir / "timetracker.env"
            var_dir = env_dir / "var" / "timetracker"
            if existing is not None:
                env_dir.mkdir(parents=True, exist_ok=True)
                env_file.write_text(existing)
                env_file.chmod(0o600)
            openssl_stub = (
                "openssl() { echo SHOULD_NOT_RUN >&2; return 1; }\n"
                if forbid_openssl
                else "openssl() { printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\\n'; }\n"
            )
            script = (
                "set -e\n"
                + openssl_stub
                + helpers
                + f'\nTIMETRACKER_ENV_FILE="{env_file}"\n'
                + f'TIMETRACKER_VAR_DIR="{var_dir}"\n'
                + 'TIMETRACKER_PORT="18060"\n'
                + 'TIMETRACKER_HOST="127.0.0.1"\n'
                + "timetracker_seed_env_if_missing\n"
                + 'cat "$TIMETRACKER_ENV_FILE"\n'
                + 'printf "\\nMODE=%s\\n" "$(stat -c %a "$TIMETRACKER_ENV_FILE")"\n'
                + 'printf "DIRMODE=%s\\n" "$(stat -c %a "$(dirname "$TIMETRACKER_ENV_FILE")")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        meta = {}
        while (
            lines
            and "=" in lines[-1]
            and lines[-1].split("=", 1)[0]
            in {
                "MODE",
                "DIRMODE",
            }
        ):
            key, value = lines.pop().split("=", 1)
            meta[key] = value
        if lines and lines[-1] == "":
            lines.pop()
        return "\n".join(lines), int(meta["MODE"], 8), int(meta["DIRMODE"], 8)

    def test_seed_env_generates_secret_mode600(self) -> None:
        content, mode, dir_mode = self._run_seed(None)
        generated_hex = "0123456789abcdef" * 4
        self.assertIn("SECRET_KEY=" + generated_hex, content)
        self.assertIn("PORT=18060", content)
        self.assertIn("TIMETRACKER_HOST=127.0.0.1", content)
        self.assertIn("TIMETRACKER_VAR=", content)
        self.assertNotIn("SETTINGS_ENCRYPTION_KEY=changeme", content)
        self.assertEqual(mode, 0o600)
        self.assertEqual(dir_mode, 0o700)

    def test_seed_env_preserves_existing_without_regenerating(self) -> None:
        existing = "SECRET_KEY=existing-secret-value\nPORT=19999\n"
        content, mode, _ = self._run_seed(existing, forbid_openssl=True)
        self.assertEqual(content, existing.rstrip("\n"))
        self.assertEqual(mode, 0o600)

    # --- behavioral: bounded health probe ----------------------------

    def _run_probe(self, env_content: str):
        names = (
            "timetracker_env_value",
            "timetracker_host_valid",
            "timetracker_port_valid",
            "timetracker_probe_host",
            "timetracker_env_host",
            "timetracker_env_port",
            "timetracker_health_once",
            "timetracker_wait_for_health",
        )
        helpers = "\n".join(_extract_function(self.installer, n) for n in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "timetracker.env"
            env_file.write_text(env_content)
            args_file = Path(tmp) / "curl_args"
            script = (
                helpers
                + f'\nTIMETRACKER_ENV_FILE="{env_file}"\n'
                + 'TIMETRACKER_HOST="127.0.0.1"\n'
                + 'TIMETRACKER_PORT="18060"\n'
                + f'curl_args_file="{args_file}"\n'
                + "curl() { printf '%s\\n' \"$@\" >> \"$curl_args_file\"; printf '200'; }\n"
                + "timetracker_wait_for_health\n"
            )
            result = self.run_bash(script)
            args = args_file.read_text().splitlines()
        return result, args

    def test_health_probe_is_bounded_loopback_ready(self) -> None:
        result, args = self._run_probe("PORT=18060\nTIMETRACKER_HOST=127.0.0.1\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("http://127.0.0.1:18060/_ready", args)
        self.assertIn("--connect-timeout", args)
        self.assertIn("--max-time", args)
        self.assertIn("2", args)
        self.assertIn("5", args)
        self.assertIn("--proto", args)
        self.assertIn("=http", args)

    def test_health_probe_uses_validated_env_values(self) -> None:
        result, args = self._run_probe("PORT=notaport\nTIMETRACKER_HOST=0.0.0.0\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("http://127.0.0.1:18060/_ready", args)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port(self) -> None:
        self.assertIn('APP="TimeTracker"', self.ct)
        self.assertIn('NSAPP="timetracker"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_timetracker_host=", self.ct)
        self.assertIn("export var_timetracker_port=", self.ct)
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
        self.assertIn(
            'TIMETRACKER_VERSION="${TIMETRACKER_VERSION:-5.24.0}"', self.installer
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            'tap_pkg_install timetracker "$TIMETRACKER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("timetracker-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=timetracker", self.installer)
        self.assertIn("bottle-only", self.installer)

    def test_ct_update_pins_exact_version_and_uses_latest_base(self) -> None:
        self.assertIn('local version="5.24.0"', self.ct)
        self.assertIn('tap_pkg_update timetracker "$version"', self.ct)
        self.assertIn("timetracker-latest", self.ct)
        self.assertIn("releases-shaped manifest", self.ct)
        # Conditional rollback: only when the attempt actually swapped
        # current, then relink, restart, and probe both versions.
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback timetracker", self.ct)
        self.assertIn("timetracker_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("timetracker_wait_for_health"), 3)

    def test_installer_host_port_version_validation(self) -> None:
        self.assertIn(
            'TIMETRACKER_HOST="${TIMETRACKER_HOST:-${var_timetracker_host:-127.0.0.1}}"',
            self.installer,
        )
        self.assertIn(
            'TIMETRACKER_PORT="${TIMETRACKER_PORT:-${var_timetracker_port:-18060}}"',
            self.installer,
        )
        self.assertIn(
            'TIMETRACKER_VERSION="${TIMETRACKER_VERSION:-5.24.0}"', self.installer
        )
        self.assertIn("timetracker_host_valid", self.installer)
        self.assertIn("timetracker_port_valid", self.installer)
        self.assertIn("Invalid TIMETRACKER_HOST value", self.installer)
        self.assertIn("Invalid TIMETRACKER_PORT value", self.installer)
        self.assertIn("Invalid TIMETRACKER_VERSION value", self.installer)
        self.assertIn('"$TIMETRACKER_VERSION" == "latest"', self.installer)

    def test_env_path_stable_outside_keg_and_secrets_not_printed(self) -> None:
        self.assertIn(
            'TIMETRACKER_ENV_FILE="/opt/timetracker/timetracker.env"', self.ct
        )
        self.assertIn(
            'TIMETRACKER_ENV_FILE="${TIMETRACKER_ENV_DIR}/timetracker.env"',
            self.installer,
        )
        self.assertIn('TIMETRACKER_ENV_DIR="/opt/timetracker"', self.installer)
        self.assertIn(
            'TIMETRACKER_VAR_DIR="${TIMETRACKER_ENV_DIR}/var/timetracker"',
            self.installer,
        )
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$TIMETRACKER_ENV_FILE"', self.installer)
        self.assertIn("chmod 700", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("preserved", self.installer)
        secret_vars = ("secret_key", "TIMETRACKER_SECRET")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_runtime_dependencies_and_launcher_sanity(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "ca-certificates",
            "curl",
            "jq",
            "openssl",
            "zstd",
            "tesseract-ocr",
            "libcairo2",
            "libgdk-pixbuf-2.0-0",
            "libpango-1.0-0",
            "libpangoft2-1.0-0",
            "libxmlsec1",
            "python3",
        ):
            self.assertIn(pkg, deps, pkg)
        # SQLite is the tap default; no PostgreSQL server is provisioned.
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertIn("/opt/timetracker/current/bin/timetracker", self.installer)
        self.assertIn(
            "/opt/timetracker/current/libexec/venv/bin/python", self.installer
        )
        self.assertIn("Refusing to enable a dead service", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${TIMETRACKER_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/timetracker", self.installer)
        self.assertIn(
            "ln -sf /opt/timetracker/current/bin/timetracker /usr/local/bin/timetracker",
            self.installer,
        )
        self.assertIn("systemctl enable -q timetracker", self.installer)
        self.assertIn("WorkingDirectory=${TIMETRACKER_VAR_DIR}", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("UMask=0077", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_ready_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/_ready", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("timetracker_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--proto '=http'", text, name)

    def test_rollback_restarts_and_probes_both_versions(self) -> None:
        self.assertIn("timetracker_rollback_and_probe()", self.ct)
        self.assertIn(
            "Rolled back to the previous ${APP} version (healthy again)",
            self.ct,
        )
        self.assertIn("Rollback version also failed the /_ready probe", self.ct)
        self.assertIn("systemctl restart timetracker || true", self.ct)
        self.assertIn(
            "ln -sf /opt/timetracker/current/bin/timetracker /usr/local/bin/timetracker",
            self.ct,
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "timetracker")
        self.assertEqual(self.meta["name"], "TimeTracker")
        self.assertEqual(self.meta["categories"], [23, 25])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18060)
        self.assertEqual(self.meta["config_path"], "/opt/timetracker/timetracker.env")
        self.assertEqual(
            self.meta["documentation"], "https://github.com/DRYTRIX/TimeTracker"
        )
        self.assertEqual(self.meta["website"], "https://github.com/DRYTRIX/TimeTracker")
        self.assertIsNone(self.meta["logo"])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/timetracker.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("admin", notes)
        self.assertIn("SECRET_KEY", notes)
        self.assertIn("18060", notes)
        self.assertIn("loopback", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("SQLite", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("5.24.0", notes)
        self.assertIn("timetracker-latest", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("standalone", notes)
        self.assertIn("5.24.0", self.meta["description"])
        self.assertIn("standalone", self.meta["description"])
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning", "error", "success"})


if __name__ == "__main__":
    unittest.main()
