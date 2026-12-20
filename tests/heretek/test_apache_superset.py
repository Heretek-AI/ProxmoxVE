#!/usr/bin/env python3
"""Regression tests for the Apache Superset LXC installer (native uv/PyPI).

Covers the contract the installer must keep:
  * the ct script's first three lines match ct/ztnet.sh and NSAPP is
    pinned so variables() resolves install/apache-superset-install.sh,
  * installation uses native uv (CPython 3.12) + PyPI apache-superset
    (no homebrew-tap / tap-pkg.func), PostgreSQL 17 via core helpers,
    and Redis via apt,
  * secrets (DB password, SECRET_KEY, admin password) are generated
    once into mode-0600 files, never printed, and preserved across
    reinstalls and updates,
  * install and update gate on a bounded loopback GET /health probe
    before writing .installed-version, and update_script stages the new
    venv before stopping the service and rolls back + restores backups
    on migration/restart/probe failure,
  * host/port validation accepts only loopback/wildcard/localhost or
    valid dotted-quad IPv4 addresses and ports 1-65535.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import UpdaterSandbox, extract_update_function  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "apache-superset-install.sh"
CT = REPO_ROOT / "ct" / "apache-superset.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "apache-superset.json"


def _extract_function(text: str, name: str) -> str:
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


class ApacheSupersetInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators ---------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "apache_superset_host_valid")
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
            "\nwhile IFS= read -r b; do\n"
            '  if apache_superset_host_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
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
            if host == "":
                continue
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "apache_superset_port_valid")
        valid = ["1", "18126", "65535"]
        invalid = ["0", "65536", "-1", "abc", "18126x", " 18126"]
        script = (
            "msg_error() { :; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if apache_superset_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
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

    # --- behavioral: env parsing + probe host (installer & ct) --------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "apache_superset_env_value",
                "apache_superset_env_host",
                "apache_superset_env_port",
                "apache_superset_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "apache-superset.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nAPACHE_SUPERSET_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(apache_superset_env_host)"\n'
                + 'printf "port=%s\\n" "$(apache_superset_env_port)"\n'
                + 'printf "probe=%s\\n" "$(apache_superset_probe_host "$(apache_superset_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_wildcard_and_lan(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=127.0.0.1\nSUPERSET_PORT=18126\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18126", "probe": "127.0.0.1"}
                )
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=0.0.0.0\nSUPERSET_PORT=18000\n",
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "18000")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=192.168.31.10\nSUPERSET_PORT=18126\n",
                )
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=bad host\nSUPERSET_PORT=99999\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18126", "probe": "127.0.0.1"}
                )
                out = self._run_env_helpers(source, "")
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18126", "probe": "127.0.0.1"}
                )

    # --- behavioral: bounded /health probe ----------------------------

    def test_health_probe_is_bounded_and_checks_200_ok(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in (
                        "apache_superset_env_value",
                        "apache_superset_env_host",
                        "apache_superset_env_port",
                        "apache_superset_probe_host",
                        "apache_superset_health_once",
                        "apache_superset_wait_for_health",
                    )
                )
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "env"
                    env_file.write_text(
                        "SUPERSET_BIND_ADDRESS=127.0.0.1\nSUPERSET_PORT=18126\n",
                        encoding="utf-8",
                    )
                    args_file = Path(tmp) / "curl_args"
                    script = (
                        helpers
                        + f'\nAPACHE_SUPERSET_ENV_FILE="{env_file}"\n'
                        + f'curl_args_file="{args_file}"\n'
                        + 'curl() { printf "%s\\n" "$@" >>"$curl_args_file"; printf "OK\\n200"; }\n'
                        + "apache_superset_wait_for_health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    args = args_file.read_text().splitlines()
                self.assertIn("http://127.0.0.1:18126/health", args)
                self.assertIn("--proto", args)
                self.assertIn("=http", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("2", args)
                self.assertIn("--max-time", args)
                self.assertIn("5", args)

    def test_health_once_rejects_non_200_or_non_ok(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = _extract_function(source, "apache_superset_health_once")
                for payload, expected in (
                    ("OK\\n200", 0),
                    ("ERR\\n500", 1),
                    ("nope\\n200", 1),
                ):
                    script = (
                        helpers
                        + '\ncurl() { printf "%b" "'
                        + payload
                        + '"; }\n'
                        + "apache_superset_health_once http://127.0.0.1:18126/health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, expected, result.stderr)

    # --- behavioral: config / env seeding & preservation --------------

    _SAMPLE_CONFIG = (
        'SECRET_KEY = "CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET"\n'
        "SQLALCHEMY_DATABASE_URI = (\n"
        '    "postgresql+psycopg2://superset:CHANGE_ME@127.0.0.1:5432/superset"\n'
        ")\n"
        "CACHE_CONFIG = {}\n"
    )

    def test_seed_config_patches_placeholders_mode600_and_preserves_existing(
        self,
    ) -> None:
        fn = _extract_function(self.installer, "apache_superset_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample = root / "sample.py"
            sample.write_text(self._SAMPLE_CONFIG, encoding="utf-8")
            dest = root / "var" / "superset_config.py"
            script = (
                fn
                + f'\napache_superset_seed_config "{sample}" "{dest}" "test-secret-key" "test-db-pass"\n'
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            content = dest.read_text(encoding="utf-8")
            self.assertIn('SECRET_KEY = "test-secret-key"', content)
            self.assertIn(
                "postgresql+psycopg2://superset:test-db-pass@127.0.0.1:5432/superset",
                content,
            )
            self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o600)

            second = self.run_bash(
                fn
                + f'\napache_superset_seed_config "{sample}" "{dest}" "new-secret" "new-pass"\n'
            )
            self.assertEqual(second.returncode, 2, second.stderr)
            preserved = dest.read_text(encoding="utf-8")
            self.assertIn('SECRET_KEY = "test-secret-key"', preserved)
            self.assertNotIn("new-secret", preserved)

    def test_seed_env_file_mode600_and_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "apache_superset_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "apache-superset.env"
            script = (
                fn
                + f'\napache_superset_seed_env_file "{env_file}" "/opt/apache-superset/var/apache-superset" "/opt/apache-superset/var/apache-superset/superset_config.py" "127.0.0.1" "18126"\n'
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

            env_file.chmod(0o644)
            second = self.run_bash(
                fn
                + f'\napache_superset_seed_env_file "{env_file}" "/other/var" "/other/config.py" "0.0.0.0" "19999"\n'
            )
            self.assertEqual(second.returncode, 2, second.stderr)
            preserved = env_file.read_text(encoding="utf-8")
            self.assertIn("SUPERSET_BIND_ADDRESS=127.0.0.1", preserved)
            self.assertNotIn("19999", preserved)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

    # --- behavioral: updater staging, probe, marker, and rollback -----

    def _setup_updater_sandbox(self) -> UpdaterSandbox:
        sb = UpdaterSandbox(
            "apache-superset",
            app_display="Apache Superset",
            commands=("systemctl", "curl", "uv", "python3.12", "apache-superset"),
        )
        self.addCleanup(sb.cleanup)
        sb.write_rootfs(
            "opt/apache-superset/.venv/bin/python",
            "#!/usr/bin/env bash\nexit 0\n",
            mode=0o755,
        )
        sb.write_rootfs(
            "opt/apache-superset/.venv/bin/gunicorn",
            "#!/usr/bin/env bash\nexit 0\n",
            mode=0o755,
        )
        sb.write_rootfs(
            "opt/apache-superset/apache-superset.env",
            "SUPERSET_BIND_ADDRESS=127.0.0.1\nSUPERSET_PORT=18126\n",
            mode=0o600,
        )
        sb.write_rootfs(
            "opt/apache-superset/var/apache-superset/superset_config.py",
            'SECRET_KEY = "real-secret"\n',
            mode=0o600,
        )
        sb.write_rootfs("opt/apache-superset/.installed-version", "6.0.0\n")
        sb.add_stub(
            "python3.12",
            '#!/usr/bin/env bash\necho "3.12"\n',
        )
        sb.add_stub(
            "uv",
            "#!/usr/bin/env bash\n"
            'printf "uv %s\\n" "$*" >>"$UPDATER_LOG"\n'
            'if [[ "$1" == "venv" ]]; then\n'
            '  mkdir -p "$2/bin"\n'
            '  printf "#!/usr/bin/env bash\\nexit 0\\n" >"$2/bin/python"\n'
            '  printf "#!/usr/bin/env bash\\nexit 0\\n" >"$2/bin/gunicorn"\n'
            '  chmod +x "$2/bin/python" "$2/bin/gunicorn"\n'
            'elif [[ "$1" == "pip" && "${UV_FAIL_INSTALL:-0}" == "1" ]]; then\n'
            "  exit 1\n"
            "fi\n",
        )
        sb.add_stub(
            "apache-superset",
            "#!/usr/bin/env bash\n"
            'printf "apache-superset %s\\n" "$*" >>"$UPDATER_LOG"\n'
            'if [[ "${CLI_FAIL_MIGRATE:-0}" == "1" && "$1" == "db" ]]; then\n'
            "  exit 1\n"
            "fi\n",
        )
        return sb

    def _build_ct_updater_driver(self, sb: UpdaterSandbox) -> Path:
        helpers = "\n".join(
            _extract_function(self.ct, fn)
            for fn in (
                "apache_superset_env_value",
                "apache_superset_env_host",
                "apache_superset_env_port",
                "apache_superset_probe_host",
                "apache_superset_health_once",
                "apache_superset_wait_for_health",
                "apache_superset_run_cli",
                "apache_superset_rollback_and_probe",
            )
        )
        update_body = extract_update_function(self.ct)
        extra_map = {
            "/usr/local/bin/apache-superset": str(sb.bin_dir / "apache-superset"),
        }
        rewritten = sb.rewrite(helpers + "\n" + update_body, extra=extra_map)
        preamble = sb.preamble(
            f'APACHE_SUPERSET_BASE_DIR="{sb.rootfs_path("opt/apache-superset")}"\n'
            f'APACHE_SUPERSET_VENV_DIR="{sb.rootfs_path("opt/apache-superset/.venv")}"\n'
            f'APACHE_SUPERSET_VAR_DIR="{sb.rootfs_path("opt/apache-superset/var/apache-superset")}"\n'
            f'APACHE_SUPERSET_CONFIG_FILE="{sb.rootfs_path("opt/apache-superset/var/apache-superset/superset_config.py")}"\n'
            f'APACHE_SUPERSET_ENV_FILE="{sb.rootfs_path("opt/apache-superset/apache-superset.env")}"\n'
            f'APACHE_SUPERSET_VERSION_FILE="{sb.rootfs_path("opt/apache-superset/.installed-version")}"\n'
        )
        return sb.write_driver(rewritten, call="update_script", preamble=preamble)

    def test_updater_happy_path_stages_before_stop_and_writes_marker_after_probe(
        self,
    ) -> None:
        sb = self._setup_updater_sandbox()
        sb.set_rules(
            "curl",
            [
                {"match": "pypi.org", "stdout": '{"info":{"version":"6.1.0"}}'},
                {"match": "/health", "stdout": "OK\n200"},
            ],
        )
        driver = self._build_ct_updater_driver(sb)
        result = sb.run(driver)
        self.assertEqual(result.returncode, 0)
        sb.assert_call_order(
            "pypi.org",
            "uv venv",
            "uv pip install",
            "systemctl stop apache-superset",
            "apache-superset db upgrade",
            "apache-superset init",
            "systemctl restart apache-superset",
            "http://127.0.0.1:18126/health",
        )
        sb.assert_marker_only_after_probe(
            sb.rootfs_path("opt/apache-superset/.installed-version"), "/health", result
        )
        sb.assert_file_content(
            sb.rootfs_path("opt/apache-superset/.installed-version"), "6.1.0\n"
        )
        sb.assert_file_preserved(
            sb.rootfs_path(
                "opt/apache-superset/var/apache-superset/superset_config.py"
            ),
            'SECRET_KEY = "real-secret"\n',
            0o600,
        )

    def test_updater_staging_failure_never_stops_service(self) -> None:
        sb = self._setup_updater_sandbox()
        sb.set_rules(
            "curl",
            [{"match": "pypi.org", "stdout": '{"info":{"version":"6.1.0"}}'}],
        )
        driver = self._build_ct_updater_driver(sb)
        result = sb.run(driver, env_extra={"UV_FAIL_INSTALL": "1"})
        self.assertEqual(result.returncode, 1)
        sb.assert_no_calls("systemctl stop")
        sb.assert_file_content(
            sb.rootfs_path("opt/apache-superset/.installed-version"), "6.0.0\n"
        )

    def test_updater_migration_failure_rolls_back_and_preserves_old_marker(
        self,
    ) -> None:
        sb = self._setup_updater_sandbox()
        sb.set_rules(
            "curl",
            [
                {"match": "pypi.org", "stdout": '{"info":{"version":"6.1.0"}}'},
                {"match": "/health", "stdout": "OK\n200"},
            ],
        )
        driver = self._build_ct_updater_driver(sb)
        result = sb.run(driver, env_extra={"CLI_FAIL_MIGRATE": "1"})
        self.assertEqual(result.returncode, 1)
        sb.assert_call_order(
            "apache-superset db upgrade",
            "systemctl restart apache-superset",
            "/health",
        )
        sb.assert_file_content(
            sb.rootfs_path("opt/apache-superset/.installed-version"), "6.0.0\n"
        )
        sb.assert_file_preserved(
            sb.rootfs_path(
                "opt/apache-superset/var/apache-superset/superset_config.py"
            ),
            'SECRET_KEY = "real-secret"\n',
            0o600,
        )

    # --- structural: ct / install / metadata --------------------------

    def test_no_homebrew_tap_or_tap_pkg_references(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg", text, name)
            self.assertNotIn("homebrew-tap", text, name)

    def test_ct_first_three_lines_and_nsapp(self) -> None:
        ztnet = (
            (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8").splitlines()[:3]
        )
        self.assertEqual(self.ct.splitlines()[:3], ztnet)
        self.assertIn('APP="Apache Superset"', self.ct)
        self.assertIn('NSAPP="apache-superset"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)

    def test_installer_community_contract_and_native_setup(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn('PG_VERSION="17" setup_postgresql', self.installer)
        self.assertIn("redis-server", self.installer)
        self.assertIn("uv venv", self.installer)
        self.assertIn("uv pip install", self.installer)
        self.assertIn("apache-superset==", self.installer)
        self.assertIn("  celery \\\n  redis \\\n  rich\n", self.installer)
        self.assertIn('  "flask-caching==2.3.1" \\', self.installer)
        self.assertIn('    "flask-caching==2.3.1" \\', self.ct)
        self.assertIn("    celery \\\n    redis \\\n    rich; then\n", self.ct)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "apache-superset")
        self.assertEqual(self.meta["interface_port"], 18126)
        self.assertEqual(
            self.meta["config_path"],
            "/opt/apache-superset/var/apache-superset/superset_config.py",
        )
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)


if __name__ == "__main__":
    unittest.main()
