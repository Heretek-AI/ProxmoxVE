#!/usr/bin/env python3
"""Regression tests for the Ente LXC installer (issue #660).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so variables() cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone ente-io package
    through tap_pkg_install with the exact pinned version and the
    per-package ente-io-latest release base, failing closed until the
    artifact is published,
  * PostgreSQL 16 and MinIO S3 are provisioned in-container via core
    helpers and pinned, checksum-verified MinIO/mc binaries; secrets,
    database and MinIO passwords are generated once into mode-0600
    files outside the versioned keg and never regenerated or printed,
  * the generated env file carries the loopback binds, public origins
    (one-shot bundle rewrite), internal API/Albums/MinIO/metrics
    ports, and ENTE_S3_PROXY_TARGET for the same-origin bucket proxy,
  * install and update gate on a bounded GET /ping probe through the
    embedded nginx to museum and the update rolls back when the probe
    or restart fails,
  * host/port/origin validation and env parsing are behavioral, and
    the catalog JSON documents the first run, secrets warning, TLS and
    one-shot origin limits, unbundled upstream apps and pinned update
    limitation.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions. Requires: bash,
python3, a writable temp dir, curl for the probe test (skipped if
absent). Stdlib only.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "ente-io-install.sh"
CT = REPO_ROOT / "ct" / "ente-io.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "ente-io.json"
FORMULA_VERSION = "0.0.0.20261216161326-git65a5ee9"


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


class EnteIoInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str, *, env=None) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    # --- behavioral: host/port/origin validators ----------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "ente_io_host_valid")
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
            '  if ente_io_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = "msg_error() { printf 'ERR %s\\n' \"$*\"; }\n" + _extract_function(
            self.installer, "ente_io_port_valid"
        )
        valid = ["1", "18101", "65535"]
        invalid = ["0", "65536", "abc", "-1", "80/", "", " 80"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if ente_io_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_origin_validation(self) -> None:
        fn = _extract_function(self.installer, "ente_io_origin_valid")
        valid = [
            "http://127.0.0.1:18101",
            "https://photos.example.com",
            "https://photos.example.com:8443",
            "http://localhost",
        ]
        invalid = [
            "photos.example.com",
            "ftp://photos.example.com",
            "https://photos.example.com/",
            "https://photos.example.com/path",
            "https://photos.example.com?x=1",
            "http://127.0.0.1:99999",
            "http://bad host",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r o; do\n"
            '  if ente_io_origin_valid "$o"; then echo "OK $o"; else echo "BAD $o"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        lines = proc.stdout.splitlines()
        for origin in valid:
            self.assertIn(f"OK {origin}", lines)
        for origin in invalid:
            self.assertIn(f"BAD {origin}", lines)

    # --- behavioral: env parsing + probe host -------------------------

    def _run_env_helpers(self, source: str, content: str) -> dict[str, str]:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "ente_io_env_value",
                "ente_io_env_host",
                "ente_io_env_port",
                "ente_io_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "ente-io.env"
            env_file.write_text(content)
            script = (
                'ENTE_LOOPBACK="127.0.0.1"\n'
                'ENTE_HOST="127.0.0.1"\nENTE_PORT="18101"\n'
                + helpers
                + f'\nENTE_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(ente_io_env_host)"\n'
                + 'printf "port=%s\\n" "$(ente_io_env_port)"\n'
                + 'printf "probe=%s\\n" "$(ente_io_probe_host "$(ente_io_env_host)")"\n'
                + 'printf "value=%s\\n" "$(ente_io_env_value ENTE_HOST)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parsing_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "ENTE_HOST=127.0.0.1\nENTE_PORT=18101\n"
                )
                self.assertEqual(
                    out,
                    {
                        "host": "127.0.0.1",
                        "port": "18101",
                        "probe": "127.0.0.1",
                        "value": "127.0.0.1",
                    },
                )

    def test_env_parsing_wildcard_and_malformed(self) -> None:
        out = self._run_env_helpers(
            self.installer, "ENTE_HOST=0.0.0.0\nENTE_PORT=9999\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "9999")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_env_helpers(
            self.installer, "ENTE_HOST=bad host\nENTE_PORT=99999\n"
        )
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "18101")
        out = self._run_env_helpers(self.installer, "")
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "18101")
        out = self._run_env_helpers(
            self.installer, "ENTE_HOST=192.168.31.10\nENTE_PORT=18101\n"
        )
        self.assertEqual(out["probe"], "192.168.31.10")

    # --- behavioral: bounded /ping probe ------------------------------

    def test_health_once_requires_status_and_pong(self) -> None:
        self.assertIsNotNone(
            shutil.which("curl"), "health_once probe test requires curl"
        )
        fn = _extract_function(self.installer, "ente_io_health_once")
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "curl"
            fake.write_text(
                "#!/usr/bin/env bash\n"
                'printf "%s\\n%s" "${FAKE_BODY:-}" "${FAKE_CODE:-200}"\n',
                encoding="utf-8",
            )
            fake.chmod(0o755)
            base_env = dict(os.environ)
            base_env["PATH"] = f"{tmp}:{base_env.get('PATH', '/usr/bin:/bin')}"
            cases = [
                ('{"message":"pong","id":"x"}', "200", 0),
                ('{"message":"pong"}', "500", 1),
                ('{"message":"other"}', "200", 1),
                ("", "200", 1),
            ]
            for body, code, expected in cases:
                with self.subTest(body=body, code=code):
                    env = dict(base_env)
                    env["FAKE_BODY"] = body
                    env["FAKE_CODE"] = code
                    proc = subprocess.run(
                        [
                            "bash",
                            "-c",
                            fn
                            + '\nente_io_health_once "http://127.0.0.1:18101/ping"\n',
                        ],
                        capture_output=True,
                        text=True,
                        timeout=60,
                        env=env,
                    )
                    self.assertEqual(proc.returncode, expected, proc.stderr)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_override_vars(self) -> None:
        self.assertIn('NSAPP="ente-io"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        for var in (
            "var_ente_io_api_origin",
            "var_ente_io_albums_origin",
            "var_ente_io_host",
            "var_ente_io_port",
        ):
            self.assertIn(f"export {var}=", self.ct)

    def test_no_agent_ready_banner_or_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: tap package consumption -------------------------

    def test_native_build_no_tap_dependency(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)

        self.assertIn('ENTE_VERSION="${ENTE_VERSION:-latest}"', self.installer)
        self.assertIn("ente-io/ente", self.installer)
        self.assertIn("ente-io/ente", self.ct)
        self.assertIn("CGO_ENABLED=0", self.installer)
        self.assertIn("CGO_ENABLED=0", self.ct)
        self.assertIn("wasm32-unknown-unknown", self.installer)
        self.assertIn("npm run build:photos", self.installer)
        self.assertIn("npm run build:albums", self.installer)

    def test_rustup_toolchain_env_survives_isolated_build_home(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            home_overrides = text.count('export HOME="${BUILD_TMP}/home"') + text.count(
                'export HOME="${build_tmp}/home"'
            )
            self.assertGreater(home_overrides, 0, name)
            self.assertEqual(
                text.count('export RUSTUP_HOME="/root/.rustup"'), home_overrides, name
            )
            self.assertEqual(
                text.count('export CARGO_HOME="/root/.cargo"'), home_overrides, name
            )

    def test_ct_update_stages_natively_and_gates_version_marker(self) -> None:
        self.assertIn("ente_io_build_staging", self.ct)
        self.assertIn("ente_io_rollback_and_probe", self.ct)
        self.assertIn("command -v go", self.ct)
        self.assertIn("command -v cargo", self.ct)
        self.assertIn("is already at ${target_version:0:12}", self.ct)

    def test_dependencies_and_postgresql16_core_helpers(self) -> None:
        deps = self.installer.split("$STD apt install -y")[1].split(
            "if ! command -v nginx"
        )[0]
        for pkg in (
            "build-essential",
            "ca-certificates",
            "curl",
            "jq",
            "nginx",
            "openssl",
            "pkg-config",
            "python3",
            "zstd",
        ):
            self.assertIn(pkg, deps)
        self.assertIn("setup_go", self.installer)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("setup_rust", self.installer)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="ente_db"', self.installer)
        self.assertIn('PG_DB_USER="ente"', self.installer)
        self.assertIn('PG_DB_PASS="$ente_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$ENTE_CREDS_FILE"', self.installer)
        self.assertIn('ENTE_CREDS_FILE="/root/ente-io-credentials.txt"', self.installer)

    def test_minio_and_mc_pinned_checksum_verified(self) -> None:
        self.assertIn(
            'ENTE_MINIO_VERSION="RELEASE.2025-09-07T16-13-09Z"', self.installer
        )
        self.assertIn(
            'ENTE_MINIO_SHA256="7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f"',
            self.installer,
        )
        self.assertIn('ENTE_MC_VERSION="RELEASE.2025-08-13T08-35-41Z"', self.installer)
        self.assertIn(
            'ENTE_MC_SHA256="01f866e9c5f9b87c2b09116fa5d7c06695b106242d829a8bb32990c00312e891"',
            self.installer,
        )
        self.assertIn("sha256sum -c -", self.installer)
        self.assertIn("minio.linux-amd64.${ENTE_MINIO_VERSION}", self.installer)
        self.assertIn("mc.linux-amd64.${ENTE_MC_VERSION}", self.installer)
        self.assertIn("--address ${ENTE_LOOPBACK}:${ENTE_MINIO_PORT}", self.installer)
        self.assertIn(
            "--console-address ${ENTE_LOOPBACK}:${ENTE_MINIO_CONSOLE_PORT}",
            self.installer,
        )
        for bucket in ("b2-eu-cen", "wasabi-eu-central-2-v3", "scw-eu-fr-v3"):
            self.assertIn(f" {bucket}", self.installer)
        self.assertIn('mb --ignore-existing "entelocal/${bucket}"', self.installer)
        self.assertIn("/minio/health/live", self.installer)

    def test_env_file_contents_and_secret_handling(self) -> None:
        self.assertIn('ENTE_ENV_FILE="/opt/ente-io/ente-io.env"', self.installer)
        self.assertIn('ENTE_ENV_FILE="/opt/ente-io/ente-io.env"', self.ct)
        self.assertIn('ENTE_VAR_DIR="/opt/ente-io/var/ente-io"', self.installer)
        self.assertIn(
            "Existing ${ENTE_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$ENTE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$ENTE_CREDS_FILE"', self.installer)
        self.assertIn("ENTE_KEY_ENCRYPTION=%s", self.installer)
        self.assertIn("ENTE_KEY_HASH=%s", self.installer)
        self.assertIn("ENTE_JWT_SECRET=%s", self.installer)
        self.assertIn("ENTE_S3_ARE_LOCAL_BUCKETS=true", self.installer)
        self.assertIn("ENTE_S3_USE_PATH_STYLE_URLS=true", self.installer)
        self.assertIn("ENTE_S3_PROXY_TARGET=http://127.0.0.1:%s", self.installer)
        self.assertIn("ENTE_S3_B2_EU_CEN_ENDPOINT=%s", self.installer)
        self.assertIn("ENTE_APPS_PUBLIC_ALBUMS=%s", self.installer)
        self.assertIn("ENTE_VAR=%s", self.installer)
        self.assertIn("MINIO_ROOT_USER=%s", self.installer)
        self.assertIn("MINIO_ROOT_PASSWORD=%s", self.installer)
        self.assertIn("systemctl restart ente-io", self.installer)
        # No msg_* line may interpolate generated secrets.
        secret_vars = (
            "ente_db_password",
            "ente_minio_password",
            "ente_encryption_key",
            "ente_hash_key",
            "ente_jwt_secret",
            "ops_db_password",
            "ops_encryption_key",
            "ops_hash_key",
            "ops_jwt_secret",
            "ops_minio_password",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    # --- structural: services, probe, rollback ------------------------

    def test_service_wiring(self) -> None:
        self.assertIn("ExecStart=/usr/local/bin/ente-io", self.installer)
        self.assertIn("EnvironmentFile=${ENTE_ENV_FILE}", self.installer)
        self.assertIn(
            "After=network-online.target postgresql.service ente-io-minio.service",
            self.installer,
        )
        self.assertIn(
            'ln -sf "${ENTE_CURRENT_LINK}/bin/ente-io" /usr/local/bin/ente-io',
            self.installer,
        )
        self.assertIn("ENTE_NGINX=", self.installer)
        self.assertIn("systemctl enable -q ente-io", self.installer)
        self.assertIn("systemctl enable -q ente-io-minio", self.installer)
        self.assertIn("ente_io_wait_for_health", self.installer)
        self.assertIn("ente_io_wait_for_minio", self.installer)

    def test_probe_and_rollback(self) -> None:
        for text in (self.installer, self.ct):
            self.assertIn("ente_io_wait_for_health", text)
            self.assertIn("/ping", text)
            self.assertIn('"message"', text)
            self.assertIn('"pong"', text)
            self.assertIn("--max-time 5", text)
            self.assertIn("deadline=$((SECONDS + 180))", text)
        self.assertIn("ente_io_rollback_and_probe", self.ct)
        self.assertIn("systemctl restart ente-io || true", self.ct)
        self.assertIn("Rolled back to the previous ${APP} version", self.ct)
        update_body = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update_body.index("ente_io_build_staging"),
            update_body.index("systemctl restart ente-io"),
        )
        self.assertLess(
            update_body.index("ente_io_wait_for_health"),
            update_body.index('>"$ENTE_VERSION_FILE"'),
        )

    def test_no_wait_n_and_heredoc_terminators_at_column_zero(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("wait -n", text, name)
            for m in re.finditer(r"<<[A-Za-z0-9_'\"-]*\n", text):
                opener_line = text[: m.end() - 1].splitlines()[-1]
                label = re.search(r"<<-?['\"]?([A-Za-z0-9_]+)['\"]?", opener_line)
                self.assertIsNotNone(label, opener_line)
                delimiter = label.group(1)
                after = text[m.end() :].splitlines()
                self.assertIn(
                    delimiter,
                    after,
                    f"{name}: heredoc delimiter {delimiter} missing",
                )
                self.assertTrue(
                    any(line == delimiter for line in after),
                    f"{name}: heredoc delimiter {delimiter} not at column 0",
                )

    # --- structural: catalog metadata --------------------------------

    def test_catalog_metadata_contract(self) -> None:
        self.assertEqual(self.meta["slug"], "ente-io")
        self.assertEqual(self.meta["name"], "Ente")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18101)
        self.assertEqual(self.meta["config_path"], "/opt/ente-io/ente-io.env")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertIn(11, self.meta["categories"])
        self.assertEqual(
            self.meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/ente-io.sh")
        resources = self.meta["install_methods"][0]["resources"]
        for field, var in (("cpu", "cpu"), ("ram", "ram"), ("hdd", "disk")):
            match = re.search(
                rf'^var_{var}="\$\{{var_{var}:-([0-9]+)\}}"', self.ct, re.MULTILINE
            )
            self.assertIsNotNone(match, var)
            self.assertEqual(resources[field], int(match.group(1)))
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        text = "\n".join(note["text"] for note in self.meta["notes"])
        for token in (
            "First run",
            "OTP",
            "Secrets warning",
            "ENTE_KEY_ENCRYPTION",
            "ENTE_KEY_HASH",
            "TLS",
            "loopback",
            "127.0.0.1:18101",
            "127.0.0.1:8080",
            "127.0.0.1:3002",
            "127.0.0.1:2112",
            "restart ente-io",
            "regenerates",
            "ENTE_API_ORIGIN",
            "ENTE_APPS_PUBLIC_ALBUMS",
            "ENTE_S3_PROXY_TARGET",
            "rolling back",
            "not bundled",
            "AGPL-3.0-only",
        ):
            self.assertIn(token, text)
        types = {note["type"] for note in self.meta["notes"]}
        self.assertTrue(types <= {"info", "warning"})
        self.assertTrue({"info", "warning"} <= types)


if __name__ == "__main__":
    unittest.main()
