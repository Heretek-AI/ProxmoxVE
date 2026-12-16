#!/usr/bin/env python3
"""Regression tests for the Moodle LXC installer (issue #434).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that mismatches the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install moodle`` with the exact version pin (5.3.2) and the
    per-package ``moodle-latest`` release base, failing closed until the
    artifact is published,
  * PHP 8.4 (setup_php with ext-sodium) and PostgreSQL 17 are
    provisioned through the core helpers, with the generated database
    password stored only in the mode-0600 env file and never printed,
  * the editable config lives at /opt/moodle/config.php outside the
    versioned tap keg, is seeded from the packaged sample only when
    absent, is never overwritten, and refuses to proceed when a config
    exists without the env file,
  * the runtime env file is mode 0600, contains the generated password
    and bind/wwwroot settings, preserves an existing env file, and no
    msg_* line interpolates a secret,
  * install and update gate on a bounded GET /login/index.php probe and
    the update rolls back (conditionally) when upgrade/restart/probe
    fails,
  * host/port validation and wwwroot validation reject malformed
    values before they reach the env file/service.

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
INSTALLER = REPO_ROOT / "install" / "moodle-install.sh"
CT = REPO_ROOT / "ct" / "moodle.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "moodle.json"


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


class MoodleInstallerTests(unittest.TestCase):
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

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "moodle_host_valid")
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
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if moodle_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "moodle_port_valid")
        script = (
            'msg_error() { echo "ERR:$*" >&2; }\n'
            + fn
            + '\nfor p in 18128 1 65535 "" abc 99999 0 18128x; do\n'
            + '  if moodle_port_valid MOODLE_PORT "$p"; then echo "OK:$p"; else echo "BAD:$p"; fi\n'
            + "done\n"
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        for port in ("18128", "1", "65535"):
            self.assertIn(f"OK:{port}", lines)
        for port in ("", "abc", "99999", "0", "18128x"):
            self.assertIn(f"BAD:{port}", lines)
        self.assertIn("ERR:MOODLE_PORT out of range", result.stderr)

    # --- behavioral: env parsing + probe host (installer & ct) -------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "moodle_env_value",
                "moodle_env_host",
                "moodle_env_port",
                "moodle_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "moodle.env"
            env_file.write_text(env_content)
            script = (
                "MOODLE_HOST='127.0.0.1'\n"
                "MOODLE_PORT='18128'\n"
                + helpers
                + f'\nMOODLE_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(moodle_env_host)"\n'
                + 'printf "port=%s\\n" "$(moodle_env_port)"\n'
                + 'printf "probe=%s\\n" "$(moodle_probe_host "$(moodle_env_host)")"\n'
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
                    source, "MOODLE_HOST=127.0.0.1\nMOODLE_PORT=18128\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18128", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(
            self.installer, "MOODLE_HOST=0.0.0.0\nMOODLE_PORT=19000\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "19000")
        out = self._run_env_helpers(
            self.installer, "MOODLE_HOST=192.168.31.10\nMOODLE_PORT=18128\n"
        )
        self.assertEqual(out["probe"], "192.168.31.10")
        out = self._run_env_helpers(
            self.installer, "MOODLE_HOST=::1\nMOODLE_PORT=18128\n"
        )
        self.assertEqual(out["probe"], "[::1]")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "MOODLE_PORT=abc\n",
            "MOODLE_PORT=99999\n",
            "MOODLE_PORT=0\n",
            "MOODLE_HOST=not a host\nMOODLE_PORT=18128\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18128")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: config seeding & preservation --------------------

    def test_seed_config_copies_sample_once_mode600(self) -> None:
        fn = _extract_function(self.installer, "moodle_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "opt" / "moodle" / "config.php"
            sample = root / "sample.php"
            sample.write_text("<?php // sample\n")
            script = (
                'msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nMOODLE_CONFIG_FILE="{config}"\n'
                + f'MOODLE_SAMPLE_CONFIG="{sample}"\n'
                + "moodle_seed_config\n"
                + 'cat "$MOODLE_CONFIG_FILE"\n'
                + 'stat -c %a "$MOODLE_CONFIG_FILE"\n'
                + 'printf "# edited\\n" >> "$MOODLE_CONFIG_FILE"\n'
                + 'chmod 644 "$MOODLE_CONFIG_FILE"\n'
                + "moodle_seed_config\n"
                + 'cat "$MOODLE_CONFIG_FILE"\n'
                + 'stat -c %a "$MOODLE_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertEqual(lines[0], "<?php // sample")
        self.assertEqual(int(lines[1], 8), 0o600)
        # Second call must preserve the edited content, not overwrite it,
        # while re-enforcing owner-only permissions.
        self.assertIn("# edited", "\n".join(lines[2:]))
        self.assertEqual(int(lines[-1], 8), 0o600)

    def test_seed_config_fails_closed_without_sample(self) -> None:
        fn = _extract_function(self.installer, "moodle_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "opt" / "moodle" / "config.php"
            sample = root / "missing-sample.php"
            script = (
                'msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nMOODLE_CONFIG_FILE="{config}"\n'
                + f'MOODLE_SAMPLE_CONFIG="{sample}"\n'
                + "moodle_seed_config\n"
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("config sample not found", result.stderr)
            self.assertFalse(config.exists())

    # --- behavioral: env writer ---------------------------------------

    def test_write_env_mode600_and_contents_without_printing_secret(self) -> None:
        fn = _extract_function(self.installer, "moodle_write_env")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "moodle.env"
            config = root / "config.php"
            dataroot = root / "moodledata"
            script = (
                fn
                + f'\nMOODLE_ENV_FILE="{env_file}"\n'
                + f'MOODLE_CONFIG_FILE="{config}"\n'
                + f'MOODLE_DATAROOT="{dataroot}"\n'
                + "MOODLE_HOST='127.0.0.1'\nMOODLE_PORT='18128'\n"
                + "MOODLE_WWWROOT='http://127.0.0.1:18128'\n"
                + 'moodle_write_env "deadbeef-test-secret"\n'
                + 'stat -c %a "$MOODLE_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("deadbeef-test-secret", result.stdout + result.stderr)
            self.assertEqual(result.stdout.strip(), "600")
            contents = env_file.read_text()
            self.assertIn("MOODLE_DB_PASSWORD=deadbeef-test-secret", contents)
            self.assertIn("MOODLE_DB_HOST=127.0.0.1", contents)
            self.assertIn("MOODLE_DB_PORT=5432", contents)
            self.assertIn("MOODLE_DB_NAME=moodle", contents)
            self.assertIn("MOODLE_DB_USER=moodle", contents)
            self.assertIn("MOODLE_HOST=127.0.0.1", contents)
            self.assertIn("MOODLE_PORT=18128", contents)
            self.assertIn("MOODLE_WWWROOT=http://127.0.0.1:18128", contents)
            self.assertIn(f"MOODLE_CONFIG_FILE={config}", contents)
            self.assertIn(f"MOODLE_DATAROOT={dataroot}", contents)
            self.assertIn(f"MOODLE_ENV_FILE={env_file}", contents)

    # --- behavioral: health probe URL / bounded curl ------------------

    def test_health_probe_uses_loopback_or_schemeless_url(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18128/login/index.php"),
            ("0.0.0.0", "http://127.0.0.1:18128/login/index.php"),
            ("192.168.31.10", "192.168.31.10:18128/login/index.php"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "moodle_env_value",
                    "moodle_env_host",
                    "moodle_env_port",
                    "moodle_probe_host",
                    "moodle_health_once",
                    "moodle_wait_for_health",
                )
            )
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "moodle.env"
                        env_file.write_text(f"MOODLE_HOST={host}\nMOODLE_PORT=18128\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + '\nMOODLE_HEALTH_PATH="/login/index.php"\n'
                            + 'MOODLE_DEFAULT_PORT="18128"\n'
                            + f'MOODLE_ENV_FILE="{env_file}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '<title>Log in</title>\\n200'; }\n"
                            + "SECONDS=0\nmoodle_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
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

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="moodle"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_moodle_host=", self.ct)
        self.assertIn("export var_moodle_port=", self.ct)
        self.assertIn("export var_moodle_wwwroot=", self.ct)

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

    # --- structural: tap install + update -----------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('MOODLE_VERSION="${MOODLE_VERSION:-5.3.2}"', self.installer)
        self.assertIn(
            'tap_pkg_install moodle "$MOODLE_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/moodle-latest",
            self.installer,
        )
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=moodle", self.installer)

    def test_ct_update_uses_per_package_latest_base_and_exact_pin(self) -> None:
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/moodle-latest",
            self.ct,
        )
        self.assertIn('local version="5.3.2"', self.ct)
        self.assertIn(
            'tap_pkg_update moodle "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("moodle upgrade --non-interactive", self.ct)
        self.assertIn("moodle purge-caches", self.ct)

    def test_php84_and_postgresql17_core_helpers(self) -> None:
        self.assertIn('PHP_VERSION="8.4"', self.installer)
        self.assertIn('PHP_MODULE="sodium"', self.installer)
        self.assertIn("setup_php", self.installer)
        self.assertIn('PG_VERSION="17" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="moodle"', self.installer)
        self.assertIn('PG_DB_USER="moodle"', self.installer)
        self.assertIn('PG_DB_PASS="$moodle_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$MOODLE_CREDS_FILE"', self.installer)
        self.assertIn("/root/moodle-credentials.txt", self.installer)
        self.assertIn("moodle doctor", self.installer)
        self.assertIn("install-database", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -hex 12", self.installer)
        self.assertIn('chmod 600 "$MOODLE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$MOODLE_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$MOODLE_CREDS_FILE"', self.installer)
        # Existing env/config preserved, database password never regenerated over it.
        self.assertIn("preserved; database password not regenerated", self.installer)
        self.assertIn(
            "Found ${MOODLE_CONFIG_FILE} but not ${MOODLE_ENV_FILE}", self.installer
        )
        # No msg_* line may interpolate a password value.
        secret_vars = (
            "moodle_db_password",
            "moodle_admin_password",
            "PG_DB_PASS",
            "db_password",
            "admin_password",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_path_stable_outside_keg(self) -> None:
        self.assertIn('MOODLE_ENV_FILE="/opt/moodle/moodle.env"', self.installer)
        self.assertIn('MOODLE_CONFIG_FILE="/opt/moodle/config.php"', self.installer)
        self.assertIn('MOODLE_DATAROOT="/opt/moodle/moodledata"', self.installer)
        self.assertIn(
            'MOODLE_SAMPLE_CONFIG="/opt/moodle/current/share/moodle/config.php.sample"',
            self.installer,
        )
        self.assertIn('MOODLE_ENV_FILE="/opt/moodle/moodle.env"', self.ct)

    def test_service_wiring_and_cron_timer(self) -> None:
        self.assertIn("EnvironmentFile=${MOODLE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/moodle serve", self.installer)
        self.assertIn("ln -sf /opt/moodle/current/bin/moodle", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q moodle moodle-cron.timer", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/moodle cron", self.installer)
        self.assertIn("moodle-cron.timer", self.installer)
        self.assertIn("moodle.service", self.installer)
        self.assertIn(
            "[Unit]\nDescription=Run Moodle scheduled tasks every minute",
            self.installer,
        )

    # --- structural: probe + update rollback --------------------------

    def test_bounded_login_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/login/index.php", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("moodle_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback moodle", self.ct)
        self.assertIn("moodle_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("moodle_wait_for_health"), 3)

    # --- structural: shell hygiene ------------------------------------

    def test_no_wait_n_and_col0_heredoc_delimiters(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("wait -n", text, name)
            for line in text.splitlines():
                if line.strip() in ("EOF", "USAGE", "PHP"):
                    # Delimiters that close heredocs must start at column 0.
                    self.assertEqual(line, line.strip(), f"{name}: {line!r}")

    def test_no_clear_text_remote_http_literals(self) -> None:
        # Sonar S5332: only loopback/placeholder http:// literals may appear.
        for name, text in (("ct", self.ct), ("install", self.installer)):
            for match in re.finditer(r"http://([A-Za-z0-9._%:-]+)", text):
                host = match.group(1)
                if host.startswith("127.") or host in ("localhost", "example.com"):
                    continue
                self.fail(
                    f"{name}: unexpected clear-text http literal {match.group(0)}"
                )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "moodle")
        self.assertEqual(self.meta["name"], "Moodle")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18128)
        self.assertEqual(self.meta["config_path"], "/opt/moodle/moodle.env")
        self.assertEqual(self.meta["default_credentials"]["username"], "admin")
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/moodle.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("admin", notes.lower())
        self.assertIn("PostgreSQL", notes)
        self.assertIn("18128", notes)
        self.assertIn("moodle-cron.timer", notes)
        self.assertIn("5.3.2", notes)


if __name__ == "__main__":
    unittest.main()
