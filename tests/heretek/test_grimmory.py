#!/usr/bin/env python3
"""Regression tests for the native Grimmory LXC installer (ProxmoxVE #650).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script, with exported var_grimmory_host/var_grimmory_port knobs,
  * installation fetches ``grimmory.jar`` directly from GitHub Releases
    (``grimmory-tools/grimmory``) with SHA-256 (when provided) and
    Spring Boot manifest verification, without tap-pkg.func; the native
    updater downloads and verifies the new jar before stopping the
    service, backs up the existing jar, probes health, writes the
    version marker only after probe success, and rolls back on failure,
  * Java 25 (Temurin) is provisioned via setup_java and verified, and
    MariaDB runs in-container via setup_mariadb / setup_mariadb_db
    with a generated grimmory database/user password stored only in
    mode-0600 files and never printed; an existing env file is
    preserved, never regenerated over,
  * the editable per-service env file lives at
    /opt/grimmory/grimmory.env, holds the server bind and data paths,
    and never overwrites operator edits,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    binds and 1-65535 ports, the bounded GET /api/v1/healthcheck probe
    checks the upstream "Pong"/"UP" JSON response, and the probe host
    maps wildcard/loopback binds to loopback,
  * catalog metadata matches the ct resources and documents first-run
    setup, secrets/env persistence, loopback/TLS warning, native update
    and AGPL-3.0-only licensing.

Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "grimmory-install.sh"
CT = REPO_ROOT / "ct" / "grimmory.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "grimmory.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith((f"{name}() {{", f"function {name}() {{"))
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class GrimmoryInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "grimmory_host_valid")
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
            '  if grimmory_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "grimmory_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\"; }\n"
            + fn
            + "\nfor p in 1 18102 65535 0 65536 abc '' -1; do\n"
            + '  if grimmory_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18102", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", "", "-1"):
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env parsing + probe host ------------------------

    def _run_env_helpers(self, source: str, env_content: str, tmp: Path) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "grimmory_env_value",
                "grimmory_env_host",
                "grimmory_env_port",
                "grimmory_probe_host",
            )
        )
        env_file = tmp / "grimmory.env"
        env_file.write_text(env_content, encoding="utf-8")
        script = (
            'GRIMMORY_DEFAULT_HOST="127.0.0.1"\n'
            'GRIMMORY_DEFAULT_PORT="18102"\n'
            + helpers
            + f'\nGRIMMORY_ENV_FILE="{env_file}"\n'
            + 'printf "host=%s\\n" "$(grimmory_env_host)"\n'
            + 'printf "port=%s\\n" "$(grimmory_env_port)"\n'
            + 'printf "probe=%s\\n" "$(grimmory_probe_host "$(grimmory_env_host)")"\n'
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_defaults_and_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            for name, source in (("install", self.installer), ("ct", self.ct)):
                with self.subTest(source=name):
                    out = self._run_env_helpers(
                        source,
                        "SERVER_ADDRESS=127.0.0.1\nSERVER_PORT=18102\n",
                        tmp,
                    )
                    self.assertEqual(
                        out,
                        {"host": "127.0.0.1", "port": "18102", "probe": "127.0.0.1"},
                    )
                    out = self._run_env_helpers(
                        source, "SERVER_ADDRESS=0.0.0.0\nSERVER_PORT=8536\n", tmp
                    )
                    self.assertEqual(out["probe"], "127.0.0.1")
                    self.assertEqual(out["port"], "8536")
                    out = self._run_env_helpers(
                        source,
                        "SERVER_ADDRESS=192.168.31.10\nSERVER_PORT=18102\n",
                        tmp,
                    )
                    self.assertEqual(out["probe"], "192.168.31.10")
                    for content in (
                        "",
                        "SERVER_ADDRESS=bad host\nSERVER_PORT=abc\n",
                        "SERVER_PORT=99999\n",
                        "SERVER_PORT=0\n",
                    ):
                        with self.subTest(source=name, content=content):
                            out = self._run_env_helpers(source, content, tmp)
                            self.assertEqual(out["port"], "18102")
                            if "bad host" in content or content == "":
                                self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: health probe ------------------------------------

    def _run_wait(self, bind: str, body: str, code: str) -> tuple[int, list[str]]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "grimmory_env_value",
                "grimmory_env_host",
                "grimmory_env_port",
                "grimmory_probe_host",
                "grimmory_health_once",
                "grimmory_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env_file = tmp_path / "grimmory.env"
            env_file.write_text(
                f"SERVER_ADDRESS={bind}\nSERVER_PORT=18102\n", encoding="utf-8"
            )
            args_file = tmp_path / "curl_args"
            body_file = tmp_path / "curl_body"
            body_file.write_text(body, encoding="utf-8")
            script = (
                'GRIMMORY_DEFAULT_HOST="127.0.0.1"\n'
                'GRIMMORY_DEFAULT_PORT="18102"\n'
                'GRIMMORY_HEALTH_PATH="/api/v1/healthcheck"\n'
                + helpers
                + f'\nGRIMMORY_ENV_FILE="{env_file}"\n'
                + f'curl_args_file="{args_file}"\n'
                + f'curl_body_file="{body_file}"\n'
                + f'curl_code="{code}"\n'
                + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                + ' cat "$curl_body_file"; printf \'\\n%s\' "$curl_code"; }\n'
                + "grimmory_wait_for_health\n"
            )
            result = self.run_bash(script)
            args = args_file.read_text().splitlines() if args_file.exists() else []
            return result.returncode, args

    def test_health_probe_urls_flags_and_body(self) -> None:
        body = (
            '{"status":200,"message":"Pong","data":{"status":"UP","version":"3.6.0"}}'
        )
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18102/api/v1/healthcheck"),
            ("0.0.0.0", "http://127.0.0.1:18102/api/v1/healthcheck"),
            ("localhost", "http://127.0.0.1:18102/api/v1/healthcheck"),
            ("192.168.31.10", "http://192.168.31.10:18102/api/v1/healthcheck"),
        )
        for bind, expected_url in cases:
            with self.subTest(bind=bind):
                code, args = self._run_wait(bind, body, "200")
                self.assertEqual(code, 0, args)
                self.assertIn(expected_url, args)
                self.assertIn("--max-time", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("--proto", args)
                self.assertIn("=http", args)
        # A 200 response without the upstream Pong/UP JSON body must not
        # count as healthy.
        helpers = _extract_function(self.installer, "grimmory_health_once")
        script = (
            helpers
            + '\ncurl() { printf \'{"status":200,"message":"nope"}\\n200\'; }\n'
            + 'grimmory_health_once "http://127.0.0.1:18102/api/v1/healthcheck"\n'
        )
        result = self.run_bash(script)
        self.assertNotEqual(result.returncode, 0)

    # --- behavioral: env / creds seeding + preservation --------------

    def test_seed_env_creates_and_preserves(self) -> None:
        helpers = _extract_function(self.installer, "grimmory_seed_env")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env_file = tmp / "opt" / "grimmory.env"
            script = (
                'GRIMMORY_HOST="127.0.0.1"\n'
                'GRIMMORY_PORT="18102"\n'
                + f'GRIMMORY_ENV_FILE="{env_file}"\n'
                + f'GRIMMORY_DATA_DIR="{tmp}/var/data"\n'
                + f'GRIMMORY_BOOKDROP_DIR="{tmp}/var/bookdrop"\n'
                + f'GRIMMORY_BOOKS_DIR="{tmp}/var/books"\n'
                + helpers
                + '\ngrimmory_seed_env "deadbeefcafe1234"\n'
                + 'grimmory_seed_env "otherpassword9999"\n'
                + 'cat "$GRIMMORY_ENV_FILE"\n'
                + 'stat -c %a "$GRIMMORY_ENV_FILE"\n'
                + 'stat -c %a "$GRIMMORY_DATA_DIR"\n'
                + 'stat -c %a "$GRIMMORY_BOOKDROP_DIR"\n'
                + 'stat -c %a "$GRIMMORY_BOOKS_DIR"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            modes = lines[-4:]
            self.assertEqual([int(m, 8) for m in modes], [0o600, 0o700, 0o700, 0o700])
            content = "\n".join(lines[:-4])
            self.assertIn(
                "DATABASE_URL=jdbc:mariadb://127.0.0.1:3306/grimmory", content
            )
            self.assertIn("DATABASE_USERNAME=grimmory", content)
            self.assertIn("DATABASE_PASSWORD=deadbeefcafe1234", content)
            self.assertNotIn("otherpassword9999", content)
            self.assertIn("SERVER_ADDRESS=127.0.0.1", content)
            self.assertIn("SERVER_PORT=18102", content)
            self.assertIn(f"APP_PATH_CONFIG={tmp}/var/data", content)
            self.assertIn(f"APP_BOOKDROP_FOLDER={tmp}/var/bookdrop", content)
            self.assertIn("API_DOCS_ENABLED=false", content)
            self.assertIn("DISK_TYPE=LOCAL", content)
            self.assertTrue((tmp / "var/data").is_dir())
            self.assertTrue((tmp / "var/bookdrop").is_dir())
            self.assertTrue((tmp / "var/books").is_dir())

    def test_write_creds_creates_once_mode600(self) -> None:
        helpers = _extract_function(self.installer, "grimmory_write_creds")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            creds = tmp / "root" / "grimmory-credentials.txt"
            script = (
                'GRIMMORY_ENV_FILE="/opt/grimmory/grimmory.env"\n'
                f'GRIMMORY_CREDS_FILE="{creds}"\n'
                + helpers
                + '\ngrimmory_write_creds "deadbeefcafe1234"\n'
                + 'grimmory_write_creds "otherpassword9999"\n'
                + 'cat "$GRIMMORY_CREDS_FILE"\n'
                + 'stat -c %a "$GRIMMORY_CREDS_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(int(lines[-1], 8), 0o600)
            content = "\n".join(lines[:-1])
            self.assertIn("Password: deadbeefcafe1234", content)
            self.assertNotIn("otherpassword9999", content)

    # --- behavioral: rollback helper ----------------------------------

    def test_rollback_restores_backup_restarts_and_probes(self) -> None:
        fn = _extract_function(self.ct, "grimmory_rollback_and_probe")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            live = tmp / "grimmory.jar"
            bak = tmp / "grimmory.jar.bak"
            live.write_text("broken-new", encoding="utf-8")
            bak.write_text("good-old", encoding="utf-8")
            script = (
                f'GRIMMORY_JAR="{live}"\n'
                'APP="Grimmory"\n'
                'GRIMMORY_HEALTH_PATH="/api/v1/healthcheck"\n'
                'systemctl() { echo "systemctl $*"; }\n'
                'grimmory_wait_for_health() { echo "probed"; return 0; }\n'
                'msg_error() { echo "msg_error $*"; }\n'
                + fn
                + f'\ngrimmory_rollback_and_probe "{bak}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(live.read_text(encoding="utf-8"), "good-old")
            self.assertFalse(bak.exists())
            self.assertIn("systemctl restart grimmory", proc.stdout)
            self.assertIn("probed", proc.stdout)
            self.assertIn("healthy again", proc.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="grimmory"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_grimmory_host=", self.ct)
        self.assertIn("export var_grimmory_port=", self.ct)
        for resource in (
            'var_cpu="${var_cpu:-2}"',
            'var_ram="${var_ram:-4096}"',
            'var_disk="${var_disk:-20}"',
            'var_os="${var_os:-debian}"',
            'var_version="${var_version:-13}"',
            'var_unprivileged="${var_unprivileged:-1}"',
        ):
            self.assertIn(resource, self.ct)

    def test_no_tap_pkg_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("tap-pkg.func", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer + updater -----------------------------

    def test_native_github_install_with_verification(self) -> None:
        self.assertIn('GRIMMORY_VERSION="${GRIMMORY_VERSION:-latest}"', self.installer)
        self.assertIn('GRIMMORY_REPO="grimmory-tools/grimmory"', self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        self.assertIn("sha256sum -c --status", self.installer)
        self.assertIn("BookloreApplication", self.installer)
        self.assertIn("GRIMMORY_VERSION_FILE", self.installer)

    def test_ct_update_downloads_before_stop_and_rolls_back(self) -> None:
        body = _extract_function(self.ct, "update_script")
        self.assertIn("grimmory-tools/grimmory", self.ct)
        self.assertIn("sha256sum -c --status", body)
        self.assertIn("BookloreApplication", body)
        self.assertIn("systemctl stop grimmory", body)
        self.assertIn("grimmory_rollback_and_probe", body)
        self.assertIn("grimmory_wait_for_health", body)
        self.assertLess(body.index("curl -fsSL"), body.index("systemctl stop grimmory"))
        self.assertLess(
            body.index("grimmory_wait_for_health"),
            body.index('printf \'%s\\n\' "$target_ver" >"$GRIMMORY_VERSION_FILE"'),
        )
        self.assertIn("Java 25 or newer", self.ct)
        self.assertIn("grimmory_java_major", self.ct)

    def test_java_mariadb_and_dependency_wiring(self) -> None:
        self.assertIn('JAVA_VERSION="25" setup_java', self.installer)
        self.assertIn("grimmory_java_major", self.installer)
        self.assertIn("\nsetup_mariadb\n", self.installer)
        self.assertIn('MARIADB_DB_NAME="grimmory"', self.installer)
        self.assertIn('MARIADB_DB_USER="grimmory"', self.installer)
        self.assertIn('MARIADB_DB_PASS="$grimmory_db_password"', self.installer)
        self.assertIn('MARIADB_DB_CREDS_FILE="$GRIMMORY_CREDS_FILE"', self.installer)
        self.assertIn("/root/grimmory-credentials.txt", self.installer)
        deps = self.installer.split("$STD apt install -y")[1].split("msg_ok")[0]
        for pkg in ("ca-certificates", "curl", "ffmpeg", "jq", "openssl", "unzip"):
            self.assertIn(pkg, deps)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$GRIMMORY_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$GRIMMORY_CREDS_FILE"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("preserved", self.installer)
        secret_vars = (
            "grimmory_db_password",
            "db_password",
            "MARIADB_DB_PASS",
            "DATABASE_PASSWORD",
        )
        for name, text in (("install", self.installer), ("ct", self.ct)):
            for line in text.splitlines():
                if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                    for var in secret_vars:
                        self.assertNotIn(var, line, f"{name}: {line}")
        for fn in ("grimmory_seed_env", "grimmory_write_creds"):
            body = _extract_function(self.installer, fn)
            self.assertIn("if [[ -s ", body)
            self.assertIn("return 0", body)
            self.assertIn("umask 077", body)
            self.assertIn("chmod 600", body)

    def test_service_wiring_and_launcher(self) -> None:
        self.assertIn("EnvironmentFile=${GRIMMORY_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/grimmory", self.installer)
        self.assertIn("--enable-preview", self.installer)
        self.assertIn("--enable-native-access=ALL-UNNAMED", self.installer)
        self.assertIn("-XX:-UseBASE64Intrinsics", self.installer)
        self.assertIn("mariadb.service", self.installer)
        self.assertIn("systemctl enable -q grimmory", self.installer)
        self.assertIn("After=network-online.target mariadb.service", self.installer)
        self.assertIn("UMask=0077", self.installer)

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/v1/healthcheck", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("grimmory_wait_for_health", text, name)
            self.assertIn("grimmory_health_once", text, name)
            self.assertIn('"Pong"', text, name)
            self.assertIn('"UP"', text, name)
            self.assertIn("--proto '=http' --proto-redir '=http'", text, name)
            self.assertIn("--max-time 5", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "grimmory")
        self.assertEqual(self.meta["name"], "Grimmory")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18102)
        self.assertEqual(self.meta["config_path"], "/opt/grimmory/grimmory.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/grimmory.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("/setup", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("127.0.0.1:18102", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("GitHub Releases", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertIn("MariaDB", notes)
        self.assertIn("kepubify", notes)
        self.assertIn("BookLore", notes)
        self.assertIn("setup_java", self.installer)
        self.assertIn("ffmpeg", self.installer)


    def test_native_guard_and_backup_before_stop(self) -> None:
        self.assertIn(
            'if [[ ! -s "$GRIMMORY_JAR" || ! -x /usr/local/bin/grimmory ]]; then',
            self.ct,
        )
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index('cp -a "$GRIMMORY_JAR" "$backup_jar"'),
            update.index("systemctl stop grimmory"),
        )

if __name__ == "__main__":
    unittest.main()
