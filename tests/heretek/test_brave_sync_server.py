#!/usr/bin/env python3
"""Regression tests for the Brave Sync Server LXC installer (issue #538).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    variables() cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install brave-sync-server with an exact version pin (default
    0.1.21.20261106223504-git76745a6, matching the formula/packages.json)
    and the per-package brave-sync-server-latest release base, failing
    closed until the artifact is published,
  * Redis and DynamoDB Local are provisioned in-container (Java 21 via
    the core setup_java helper, checksum-verified AWS DynamoDB Local
    tarball, upstream table.json schema), while the env file with the
    generated DynamoDB Local credentials is written once mode 0600,
    preserved across reinstalls, and its secrets are never printed,
  * host/port/version validation, env parsing and probe-host mapping,
  * install and update gate on a bounded GET /health-check probe and the
    update rolls back when restart or the probe fails,
  * catalog metadata fields and resource defaults.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "brave-sync-server-install.sh"
CT = REPO_ROOT / "ct" / "brave-sync-server.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "brave-sync-server.json"
ZTNET = REPO_ROOT / "ct" / "ztnet.sh"
PIN = "0.1.21.20261106223504-git76745a6"
DDB_TARBALL_SHA256 = "7a94eb65f81aee270738751a4e5e3e6a7ad02a5d25194f55b83e08ec2ba6342b"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    pat = re.compile(rf"^(?:function\s+)?{re.escape(name)}\(\) \{{")
    start = next(i for i, line in enumerate(lines) if pat.match(line))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class BraveSyncServerInstallerTests(unittest.TestCase):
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

    # --- behavioral: validators --------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "brave_sync_server_host_valid")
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
            '  if brave_sync_server_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "brave_sync_server_port_valid")
        valid = ["1", "18110", "65535"]
        invalid = ["0", "65536", "-1", "abc", "18 10", "", "018110x"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if brave_sync_server_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    def test_version_validation(self) -> None:
        fn = _extract_function(self.installer, "brave_sync_server_version_valid")
        valid = [PIN, "1.0.0", "v0.1.21-rc1"]
        invalid = ["latest", "..", "a..b", "", "bad/version", "bad version"]
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if brave_sync_server_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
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
        for version in valid:
            self.assertIn(f"OK {version}", lines)
        for version in invalid:
            self.assertIn(f"BAD {version}", lines)

    # --- behavioral: env parsing + probe host ------------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, "brave_sync_server_env_value") for _ in range(1)
        )
        helpers += "\n" + "\n".join(
            _extract_function(source, name)
            for name in (
                "brave_sync_server_env_host",
                "brave_sync_server_env_port",
                "brave_sync_server_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "brave-sync-server.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nBRAVE_SYNC_SERVER_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(brave_sync_server_env_host)"\n'
                + 'printf "port=%s\\n" "$(brave_sync_server_env_port)"\n'
                + 'printf "probe=%s\\n" "$(brave_sync_server_probe_host "$(brave_sync_server_env_host)")"\n'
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
                    "BRAVE_SYNC_SERVER_HOST=127.0.0.1\nBRAVE_SYNC_SERVER_PORT=18110\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18110", "probe": "127.0.0.1"}
                )
                self.assertEqual(
                    self._run_env_helpers(
                        source,
                        "BRAVE_SYNC_SERVER_HOST=0.0.0.0\n"
                        "BRAVE_SYNC_SERVER_PORT=19000\n",
                    ),
                    {"host": "0.0.0.0", "port": "19000", "probe": "127.0.0.1"},
                )
                self.assertEqual(
                    self._run_env_helpers(
                        source,
                        "BRAVE_SYNC_SERVER_HOST=192.168.1.5\n"
                        "BRAVE_SYNC_SERVER_PORT=18110\n",
                    ),
                    {"host": "192.168.1.5", "port": "18110", "probe": "192.168.1.5"},
                )
                self.assertEqual(
                    self._run_env_helpers(
                        source,
                        "BRAVE_SYNC_SERVER_HOST=bad host\n"
                        "BRAVE_SYNC_SERVER_PORT=99999\n",
                    ),
                    {"host": "127.0.0.1", "port": "18110", "probe": "127.0.0.1"},
                )
                self.assertEqual(
                    self._run_env_helpers(source, ""),
                    {"host": "127.0.0.1", "port": "18110", "probe": "127.0.0.1"},
                )

    # --- behavioral: env seeding / preservation / permissions --------

    def _run_seed(
        self,
        *,
        sample_content: str | None,
        env_content: str | None,
        host: str = "127.0.0.1",
        port: str = "18110",
        access_key: str = "aa11",
        secret_key: str = "bb22",
    ) -> tuple[dict, int]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "brave-sync-server.env"
            sample = root / "sample.env"
            if sample_content is not None:
                sample.write_text(sample_content)
            if env_content is not None:
                env_file.write_text(env_content)
                env_file.chmod(0o644)
            fn_set = _extract_function(self.installer, "brave_sync_server_set_env")
            fn_seed = _extract_function(self.installer, "brave_sync_server_seed_env")
            script = (
                fn_set
                + "\n"
                + fn_seed
                + f'\nBRAVE_SYNC_SERVER_ENV_FILE="{env_file}"\n'
                + f'BRAVE_SYNC_SERVER_SAMPLE_ENV="{sample}"\n'
                + f'BRAVE_SYNC_SERVER_HOST="{host}"\n'
                + f'BRAVE_SYNC_SERVER_PORT="{port}"\n'
                + 'BRAVE_SYNC_SERVER_REDIS_PORT="6379"\n'
                + 'BRAVE_SYNC_SERVER_DDB_PORT="8000"\n'
                + 'BRAVE_SYNC_SERVER_TABLE_NAME="client-entity-dev"\n'
                + 'BRAVE_SYNC_SERVER_SERVICE="brave-sync-server"\n'
                + f'brave_sync_server_access_key="{access_key}"\n'
                + f'brave_sync_server_secret_key="{secret_key}"\n'
                + "brave_sync_server_seed_env\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            mode = stat.S_IMODE(env_file.stat().st_mode)
            content = env_file.read_text()
            return (
                dict(
                    line.split("=", 1)
                    for line in content.splitlines()
                    if "=" in line and not line.startswith("#")
                ),
                mode,
            )

    def test_seed_from_sample_patches_values_mode_600(self) -> None:
        sample = (
            "# sample\n"
            "BRAVE_SYNC_SERVER_HOST=replace\n"
            "BRAVE_SYNC_SERVER_PORT=1\n"
            "ENV=local\n"
            "REDIS_URL=127.0.0.1:6379\n"
            "AWS_ENDPOINT=http://127.0.0.1:8000\n"
            "AWS_ACCESS_KEY_ID=replace-with-dynamodb-access-key\n"
            "AWS_SECRET_ACCESS_KEY=replace-with-dynamodb-secret-key\n"
            "TABLE_NAME=client-entity-dev\n"
        )
        values, mode = self._run_seed(
            sample_content=sample, env_content=None, host="0.0.0.0", port="19000"
        )
        self.assertEqual(mode, 0o600)
        self.assertNotIn("# sample", values)
        self.assertEqual(values["BRAVE_SYNC_SERVER_HOST"], "0.0.0.0")
        self.assertEqual(values["BRAVE_SYNC_SERVER_PORT"], "19000")
        self.assertEqual(values["ENV"], "local")
        self.assertEqual(values["REDIS_URL"], "127.0.0.1:6379")
        self.assertEqual(values["AWS_REGION"], "us-west-2")
        self.assertEqual(values["AWS_ENDPOINT"], "http://127.0.0.1:8000")
        self.assertEqual(values["AWS_ACCESS_KEY_ID"], "aa11")
        self.assertEqual(values["AWS_SECRET_ACCESS_KEY"], "bb22")
        self.assertEqual(values["TABLE_NAME"], "client-entity-dev")

    def test_seed_without_sample_uses_builtin_template(self) -> None:
        values, mode = self._run_seed(sample_content=None, env_content=None)
        self.assertEqual(mode, 0o600)
        self.assertEqual(values["BRAVE_SYNC_SERVER_HOST"], "127.0.0.1")
        self.assertEqual(values["BRAVE_SYNC_SERVER_PORT"], "18110")
        self.assertEqual(values["ENV"], "local")
        self.assertEqual(values["AWS_ACCESS_KEY_ID"], "aa11")
        self.assertEqual(values["AWS_SECRET_ACCESS_KEY"], "bb22")

    def test_existing_env_preserved_not_regenerated_mode_600(self) -> None:
        existing = (
            "BRAVE_SYNC_SERVER_HOST=192.168.1.5\n"
            "BRAVE_SYNC_SERVER_PORT=19001\n"
            "AWS_ACCESS_KEY_ID=keep-me\n"
            "AWS_SECRET_ACCESS_KEY=keep-secret\n"
            "# operator note\n"
        )
        values, mode = self._run_seed(
            sample_content="BRAVE_SYNC_SERVER_HOST=replace\n",
            env_content=existing,
            access_key="new-access",
            secret_key="new-secret",
        )
        self.assertEqual(mode, 0o600)
        self.assertEqual(values["BRAVE_SYNC_SERVER_HOST"], "192.168.1.5")
        self.assertEqual(values["BRAVE_SYNC_SERVER_PORT"], "19001")
        self.assertEqual(values["AWS_ACCESS_KEY_ID"], "keep-me")
        self.assertEqual(values["AWS_SECRET_ACCESS_KEY"], "keep-secret")

    # --- behavioral: Redis config ------------------------------------

    def test_configure_redis_forces_loopback_no_auth(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "redis.conf"
            conf.write_text(
                "bind 0.0.0.0\nport 6379\nprotected-mode no\nrequirepass oldpass\n"
            )
            fn = _extract_function(self.installer, "brave_sync_server_configure_redis")
            script = (
                fn
                + f'\nBRAVE_SYNC_SERVER_REDIS_CONF="{conf}"\n'
                + 'BRAVE_SYNC_SERVER_REDIS_PORT="6379"\n'
                + "brave_sync_server_configure_redis\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = conf.read_text()
            self.assertIn("bind 127.0.0.1\n", content)
            self.assertIn("port 6379\n", content)
            self.assertIn("protected-mode yes\n", content)
            self.assertNotIn("requirepass", content)
            self.assertNotIn("bind 0.0.0.0", content)
            self.assertEqual(stat.S_IMODE(conf.stat().st_mode), 0o640)

    # --- behavioral: bounded health probe ----------------------------

    def test_health_probe_uses_bounded_loopback_request(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    env_file = root / "brave-sync-server.env"
                    env_file.write_text(
                        "BRAVE_SYNC_SERVER_HOST=127.0.0.1\n"
                        "BRAVE_SYNC_SERVER_PORT=18110\n"
                    )
                    curl_log = root / "curl.log"
                    fake_curl = root / "curl"
                    fake_curl.write_text(
                        "#!/usr/bin/env bash\n"
                        f'printf "%s\\n" "$*" >>"{curl_log}"\n'
                        "printf '200'\n",
                        encoding="utf-8",
                    )
                    fake_curl.chmod(0o755)
                    helpers = "\n".join(
                        _extract_function(source, fn)
                        for fn in (
                            "brave_sync_server_env_value",
                            "brave_sync_server_env_host",
                            "brave_sync_server_env_port",
                            "brave_sync_server_probe_host",
                            "brave_sync_server_wait_for_health",
                        )
                    )
                    script = (
                        helpers
                        + f'\nBRAVE_SYNC_SERVER_ENV_FILE="{env_file}"\n'
                        + 'BRAVE_SYNC_SERVER_HEALTH_PATH="/health-check"\n'
                        + f'\nexport PATH="{root}:$PATH"\n'
                        + "brave_sync_server_wait_for_health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    args = curl_log.read_text()
                    self.assertIn("--proto =http", args)
                    self.assertIn("--proto-redir =http", args)
                    self.assertIn("--connect-timeout 2", args)
                    self.assertIn("--max-time 5", args)
                    self.assertIn("http://127.0.0.1:18110/health-check", args)

    # --- structural: ct + install contracts --------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        self.assertEqual(self.ct.splitlines()[:3], ZTNET.read_text().splitlines()[:3])

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('APP="Brave Sync Server"', self.ct)
        self.assertIn('NSAPP="brave-sync-server"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(self.ct.index("\nvariables\n"), self.ct.index('\nNSAPP="'))
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn(
            'export var_brave_sync_server_host="${var_brave_sync_server_host:-}"',
            self.ct,
        )
        self.assertIn(
            'export var_brave_sync_server_port="${var_brave_sync_server_port:-}"',
            self.ct,
        )

    def test_install_source_contract_no_local_paths_no_banner(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for text in (self.installer, self.ct):
            self.assertNotIn("agent:ready", text)
            self.assertNotIn("/home/john", text)
            self.assertNotIn("/Users/", text)

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            f'BRAVE_SYNC_SERVER_VERSION="${{BRAVE_SYNC_SERVER_VERSION:-{PIN}}}"',
            self.installer,
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            'if ! tap_pkg_install brave-sync-server "$BRAVE_SYNC_SERVER_VERSION" "$TAP_ARCH"; then',
            self.installer,
        )
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/brave-sync-server-latest",
            self.installer,
        )
        self.assertIn(
            'readonly BRAVE_SYNC_SERVER_TAP_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/brave-sync-server-latest"',
            self.installer,
        )
        self.assertIn('TAP_RELEASE_BASE="$BRAVE_SYNC_SERVER_TAP_BASE"', self.installer)
        self.assertIn(
            'ln -sf "$BRAVE_SYNC_SERVER_BIN" "$BRAVE_SYNC_SERVER_BIN_LINK"',
            self.installer,
        )

    def test_ct_update_per_package_base_exact_pin_and_conditional_rollback(
        self,
    ) -> None:
        self.assertIn(
            'readonly BRAVE_SYNC_SERVER_TAP_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/brave-sync-server-latest"',
            self.ct,
        )
        self.assertIn(f'readonly BRAVE_SYNC_SERVER_PIN="{PIN}"', self.ct)
        self.assertIn('local version="$BRAVE_SYNC_SERVER_PIN"', self.ct)
        self.assertIn(
            'tap_pkg_update "$BRAVE_SYNC_SERVER_SERVICE" "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("tap_pkg_rollback", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("brave_sync_server_rollback_and_probe", self.ct)
        # updater must not stop the service before downloading/swapping
        body = _extract_function(self.ct, "update_script")
        self.assertLess(body.index("tap_pkg_update"), body.index("systemctl restart"))

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn(
            'BRAVE_SYNC_SERVER_ENV_FILE="${BRAVE_SYNC_SERVER_STATE_DIR}/brave-sync-server.env"',
            self.installer,
        )
        self.assertIn(
            'BRAVE_SYNC_SERVER_CREDS_FILE="/root/brave-sync-server-credentials.txt"',
            self.installer,
        )
        self.assertIn('if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            'brave_sync_server_access_key="$(openssl rand -hex 16)"', self.installer
        )
        self.assertIn(
            'brave_sync_server_secret_key="$(openssl rand -hex 32)"', self.installer
        )
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$BRAVE_SYNC_SERVER_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$BRAVE_SYNC_SERVER_CREDS_FILE"', self.installer)
        self.assertIn("preserved; secrets not regenerated", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\b(msg_info|msg_ok|msg_error)\b", line):
                for secret_var in (
                    "brave_sync_server_access_key",
                    "brave_sync_server_secret_key",
                    "ops_access_key",
                    "ops_secret_key",
                ):
                    self.assertNotIn(secret_var, line, line)

    def test_redis_and_dynamodb_local_provisioned(self) -> None:
        self.assertIn("redis-server", self.installer)
        self.assertIn('JAVA_VERSION="21" setup_java', self.installer)
        self.assertIn(
            "https://d1ni2b6xgvw0s0.cloudfront.net/v2.x/dynamodb_local_latest.tar.gz",
            self.installer,
        )
        self.assertIn(DDB_TARBALL_SHA256, self.installer)
        self.assertIn("sha256sum -c -", self.installer)
        self.assertIn(
            'readonly BRAVE_SYNC_SERVER_TABLE_SCHEMA="${BRAVE_SYNC_SERVER_STATE_DIR}/current/share/brave-sync-server/table.json"',
            self.installer,
        )
        self.assertIn(
            'brave_sync_server_aws create-table --cli-input-json "file://${BRAVE_SYNC_SERVER_TABLE_SCHEMA}"',
            self.installer,
        )
        self.assertIn(
            'brave_sync_server_aws update-time-to-live --table-name "$BRAVE_SYNC_SERVER_TABLE_NAME"',
            self.installer,
        )
        self.assertIn(
            '--time-to-live-specification "Enabled=true,AttributeName=ExpirationTime"',
            self.installer,
        )
        self.assertIn("ClientIDDataTypeMtimeIndex", self.installer)
        self.assertIn(
            "-Djava.library.path=${BRAVE_SYNC_SERVER_DDB_DIR}/DynamoDBLocal_lib",
            self.installer,
        )
        self.assertIn(
            "-sharedDb -dbPath ${BRAVE_SYNC_SERVER_DDB_DIR}/data", self.installer
        )
        self.assertIn("-disableTelemetry", self.installer)
        # no bind flag exists upstream; the installer documents exposure honestly
        self.assertIn("no bind-address flag", self.installer)

    def test_service_units_and_probe_bounded(self) -> None:
        self.assertIn(
            "cat <<EOF >/etc/systemd/system/dynamodb-local.service", self.installer
        )
        self.assertIn(
            "cat <<EOF >/etc/systemd/system/brave-sync-server.service", self.installer
        )
        self.assertIn("EnvironmentFile=${BRAVE_SYNC_SERVER_ENV_FILE}", self.installer)
        self.assertIn("Environment=BRAVE_SYNC_SERVER_SKIP_ENV_FILE=1", self.installer)
        self.assertIn("ExecStart=${BRAVE_SYNC_SERVER_BIN_LINK}", self.installer)
        self.assertIn("User=${BRAVE_SYNC_SERVER_USER}", self.installer)
        self.assertIn(
            "After=network-online.target redis-server.service dynamodb-local.service",
            self.installer,
        )
        self.assertIn(
            "Requires=redis-server.service dynamodb-local.service", self.installer
        )
        for name, text in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                self.assertIn('BRAVE_SYNC_SERVER_HEALTH_PATH="/health-check"', text)
                self.assertIn("--proto '=http' --proto-redir '=http'", text)
                self.assertIn("--connect-timeout 2 --max-time 5", text)
                self.assertIn("deadline=$((SECONDS + 180))", text)

    def test_update_rolls_back_and_probes(self) -> None:
        rollback = _extract_function(self.ct, "brave_sync_server_rollback_and_probe")
        self.assertIn('tap_pkg_rollback "$BRAVE_SYNC_SERVER_SERVICE"', rollback)
        self.assertIn("brave_sync_server_wait_for_health", rollback)
        body = _extract_function(self.ct, "update_script")
        self.assertIn("if brave_sync_server_wait_for_health; then", body)
        self.assertGreaterEqual(body.count("brave_sync_server_rollback_and_probe"), 3)
        self.assertIn("systemctl restart", body)

    def test_metadata(self) -> None:
        m = self.meta
        self.assertEqual(m["name"], "Brave Sync Server")
        self.assertEqual(m["slug"], "brave-sync-server")
        self.assertEqual(m["categories"], [0])
        self.assertEqual(m["date_created"], "2026-12-16")
        self.assertEqual(m["type"], "ct")
        self.assertIs(m["updateable"], True)
        self.assertIs(m["privileged"], False)
        self.assertEqual(m["interface_port"], 18110)
        self.assertEqual(m["documentation"], "https://github.com/brave/go-sync")
        self.assertEqual(m["website"], "https://github.com/brave/go-sync")
        self.assertIsNone(m["logo"])
        self.assertEqual(
            m["config_path"], "/opt/brave-sync-server/brave-sync-server.env"
        )
        self.assertIn("brave-sync-server", m["description"])
        self.assertIn(PIN, m["description"])
        self.assertIn("18110", m["description"])
        self.assertIn("DynamoDB Local", m["description"])
        self.assertIn("Redis", m["description"])
        self.assertIn("/health-check", m["description"])
        methods = m["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["type"], "default")
        self.assertEqual(methods[0]["script"], "ct/brave-sync-server.sh")
        self.assertEqual(
            methods[0]["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 8, "os": "Debian", "version": "13"},
        )
        self.assertEqual(m["default_credentials"], {"username": None, "password": None})
        note_text = "\n".join(note["text"] for note in m["notes"])
        for needle in (
            "TLS",
            "mode 0600",
            "never regenerated",
            PIN,
            "DynamoDB Local",
            "Redis",
            "no AUTH",
            "loopback",
            "MPL-2.0",
            "releases-shaped manifest",
            "/health-check",
        ):
            self.assertIn(needle, note_text)
        for note in m["notes"]:
            self.assertIn(note["type"], {"info", "warning"})


if __name__ == "__main__":
    unittest.main()
