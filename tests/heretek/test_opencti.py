#!/usr/bin/env python3
"""Regression tests for the OpenCTI LXC installer (issue #393).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install opencti`` with a pin variable (default
    7.261215.0, the formula-pinned version) and the per-package release
    base, failing closed until the artifact is published,
  * the update path pins the same exact version, fails closed on
    tap_pkg_update errors, and rolls back/restarts/probes on failure,
  * the mode-0600 env file is seeded once with generated admin,
    encryption, health and backing-service secrets (never printed),
    preserved across reinstalls, and permissions are enforced,
  * host/port/version validators and the bounded /health probe behave
    as documented,
  * metadata fields and catalog constraints match the installer.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3, and the host
tools the extracted seed/probe helpers use (openssl, coreutils).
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
INSTALLER = REPO_ROOT / "install" / "opencti-install.sh"
CT = REPO_ROOT / "ct" / "opencti.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "opencti.json"
PIN = "7.261215.0"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``[function] name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
    """
    lines = text.splitlines()
    start = None
    pattern = re.compile(rf"^(?:function\s+)?{re.escape(name)}\s*\(\)\s*\{{")
    for i, line in enumerate(lines):
        if pattern.match(line):
            start = i
            break
    if start is None:
        raise AssertionError(f"function {name} not found")
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class OpenCTIInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(
        self, script: str, *, env: dict | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    # --- behavioral: port/base URL/version validators ----------------

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "opencti_port_valid")
        valid = ["1", "80", "18143", "65535"]
        invalid = [
            "0",
            "65536",
            "99999",
            "abc",
            "12 3",
            "-1",
            "",
            "18446744073709551617",
            "999999999999999999999999",
        ]
        script = (
            'msg_error() { printf "ERR %s\\n" "$*"; }\n'
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if opencti_port_valid OPENCTI_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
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

    def test_base_url_validation(self) -> None:
        fn = _extract_function(self.installer, "opencti_base_url_valid")
        valid = [
            "http://127.0.0.1:18143",
            "https://opencti.example.com",
            "https://opencti.example.com:8443",
            "http://opencti.local",
        ]
        invalid = [
            "https://opencti.example.com/",
            "https://opencti.example.com/path",
            "opencti.example.com",
            "ftp://opencti.example.com",
            "https://",
            "https://bad host",
            "https://opencti.example.com:99999",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r u; do\n"
            '  if opencti_base_url_valid "$u"; then echo "OK $u"; else echo "BAD $u"; fi\n'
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
        for url in valid:
            self.assertIn(f"OK {url}", lines)
        for url in invalid:
            self.assertIn(f"BAD {url}", lines)

    def test_version_validation_rejects_latest_and_traversal(self) -> None:
        fn = _extract_function(self.installer, "opencti_version_valid")
        script = (
            fn
            + '\nfor v in 7.261215.0 1.2.3 1.2.3-rc.1 latest "7..1" "../7.0" "" "a/b"; do\n'
            + '  if opencti_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            + "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        self.assertIn("OK 7.261215.0", lines)
        self.assertIn("OK 1.2.3", lines)
        self.assertIn("OK 1.2.3-rc.1", lines)
        for bad in ("latest", "7..1", "../7.0", "", "a/b"):
            self.assertIn(f"BAD {bad}", lines)

    # --- behavioral: env helpers + seeding/preservation --------------

    def test_env_value_and_port_helpers(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("opencti_env_value", "opencti_env_port")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opencti.env"
            env_file.write_text("APP__PORT=18143\nAPP__ADMIN__EMAIL=a@b.test\n")
            script = (
                helpers
                + f'\nOPENCTI_ENV_FILE="{env_file}"\n'
                + 'OPENCTI_PORT="18143"\n'
                + 'printf "port=%s\\n" "$(opencti_env_port)"\n'
                + 'printf "email=%s\\n" "$(opencti_env_value APP__ADMIN__EMAIL)"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("port=18143", proc.stdout)
            self.assertIn("email=a@b.test", proc.stdout)
            # Malformed, oversized or out-of-range APP__PORT falls back
            # to the validated install-time value; missing file too.
            for content, expected in (
                ("APP__PORT=abc\n", "18143"),
                ("APP__PORT=99999\n", "18143"),
                ("APP__PORT=0\n", "18143"),
                ("APP__PORT=65535\n", "65535"),
                ("APP__PORT=06543\n", "6543"),
                ("APP__PORT=18446744073709551617\n", "18143"),
                ("", "18143"),
            ):
                env_file.write_text(content)
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn(f"port={expected}", proc.stdout)
            env_file.unlink()
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("port=18143", proc.stdout)
            self.assertIn("email=\n", proc.stdout)

    def test_ct_env_port_helper_bounded_and_fallback(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, name)
            for name in ("opencti_env_value", "opencti_env_port")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opencti.env"
            script = (
                helpers
                + f'\nOPENCTI_ENV_FILE="{env_file}"\n'
                + 'printf "port=%s\\n" "$(opencti_env_port)"\n'
            )
            for content, expected in (
                ("APP__PORT=8080\n", "8080"),
                ("APP__PORT=65535\n", "65535"),
                ("APP__PORT=06543\n", "6543"),
                ("APP__PORT=18446744073709551617\n", "18143"),
                ("APP__PORT=0\n", "18143"),
                ("APP__PORT=abc\n", "18143"),
            ):
                env_file.write_text(content)
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn(f"port={expected}\n", proc.stdout)

    def _seed_script(self, tmp: Path, *, env_file: Path, creds_file: Path) -> str:
        fn = _extract_function(self.installer, "opencti_seed_env")
        return (
            "msg_info() { :; }\n"
            "msg_ok() { :; }\n"
            + fn
            + f'\nOPENCTI_ENV_FILE="{env_file}"\n'
            + f'OPENCTI_CREDS_FILE="{creds_file}"\n'
            + 'OPENCTI_PORT="18143"\n'
            + 'OPENCTI_BASE_URL="http://127.0.0.1:18143"\n'
            + f'OPENCTI_VAR_DIR="{tmp / "var"}"\n'
            + 'OPENCTI_ADMIN_EMAIL_DEFAULT="admin@opencti.local"\n'
            + "opencti_seed_env\n"
        )

    def test_seed_env_mode_secrets_and_preservation(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            env_file = tmp / "opt" / "opencti.env"
            creds_file = tmp / "root-creds.txt"
            script = self._seed_script(tmp, env_file=env_file, creds_file=creds_file)
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertTrue(env_file.is_file())
            self.assertTrue(creds_file.is_file())
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(creds_file.stat().st_mode & 0o777, 0o600)
            content = env_file.read_text()
            for key in (
                "OPENCTI_VAR=",
                "APP__PORT=18143",
                "APP__BASE_URL=http://127.0.0.1:18143",
                "APP__ADMIN__EMAIL=admin@opencti.local",
                "APP__ADMIN__PASSWORD=",
                "APP__ADMIN__TOKEN=",
                "APP__ENCRYPTION_KEY=",
                "APP__HEALTH_ACCESS_KEY=",
                "OPENCTI_URL=http://127.0.0.1:18143",
                "OPENCTI_TOKEN=",
                "REDIS__PASSWORD=",
                "ELASTICSEARCH__URL=http://127.0.0.1:9200",
                "RABBITMQ__USERNAME=opencti",
                "RABBITMQ__PASSWORD=",
                "MINIO__ACCESS_KEY=opencti",
                "MINIO__SECRET_KEY=",
                "SMTP__ENABLED=false",
            ):
                self.assertIn(key, content)
            values = dict(
                line.split("=", 1)
                for line in content.splitlines()
                if line and not line.startswith("#") and "=" in line
            )
            password = values["APP__ADMIN__PASSWORD"]
            self.assertGreaterEqual(len(password), 12)
            self.assertNotIn(password.lower(), {"changeme", "changeme!"})
            self.assertRegex(
                values["APP__ADMIN__TOKEN"],
                r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
            )
            self.assertEqual(values["OPENCTI_TOKEN"], values["APP__ADMIN__TOKEN"])
            self.assertRegex(values["APP__HEALTH_ACCESS_KEY"], r"^[0-9a-f]{64}$")
            self.assertRegex(values["REDIS__PASSWORD"], r"^[0-9a-f]{64}$")
            self.assertRegex(values["RABBITMQ__PASSWORD"], r"^[0-9a-f]{64}$")
            self.assertRegex(values["MINIO__SECRET_KEY"], r"^[0-9a-f]{64}$")
            self.assertGreaterEqual(len(values["APP__ENCRYPTION_KEY"]), 40)
            # Secrets are written to the files, never echoed to stdout.
            for secret in (
                password,
                values["APP__ADMIN__TOKEN"],
                values["APP__ENCRYPTION_KEY"],
                values["APP__HEALTH_ACCESS_KEY"],
                values["REDIS__PASSWORD"],
                values["RABBITMQ__PASSWORD"],
                values["MINIO__SECRET_KEY"],
            ):
                self.assertNotIn(secret, proc.stdout)
            # Credentials copy holds the admin login values.
            creds = creds_file.read_text()
            self.assertIn("admin@opencti.local", creds)
            self.assertIn(password, creds)
            self.assertIn(env_file.name, creds)
            # Second run preserves the existing env file untouched.
            proc2 = self.run_bash(script)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(env_file.read_text(), content)
            self.assertEqual(creds_file.read_text(), creds)

    def test_seed_env_preserves_operator_env_even_if_loose(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            env_file = tmp / "opencti.env"
            creds_file = tmp / "creds.txt"
            env_file.write_text("APP__PORT=18143\nAPP__ADMIN__PASSWORD=opsecret\n")
            env_file.chmod(0o644)
            script = self._seed_script(tmp, env_file=env_file, creds_file=creds_file)
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(
                env_file.read_text(), "APP__PORT=18143\nAPP__ADMIN__PASSWORD=opsecret\n"
            )
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertFalse(creds_file.exists())

    # --- behavioral: health probe + rollback -------------------------

    def _probe_fixture(self, tmp: Path, curl_body: str) -> tuple[Path, Path, str]:
        fn = (
            _extract_function(self.installer, "opencti_env_value")
            + "\n"
            + _extract_function(self.installer, "opencti_health_once")
        )
        env_file = tmp / "opencti.env"
        env_file.write_text("APP__HEALTH_ACCESS_KEY=healthkey123\nAPP__PORT=18143\n")
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        args_file = tmp / "curl.args"
        fake_curl = bin_dir / "curl"
        fake_curl.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "%s\\n" "$*" > "{args_file}"\n'
            f"printf '{curl_body}'\n"
        )
        fake_curl.chmod(0o755)
        script = (
            fn
            + f'\nOPENCTI_ENV_FILE="{env_file}"\n'
            + 'export PATH="'
            + str(bin_dir)
            + ':$PATH"\n'
            + "if opencti_health_once 18143; then echo HEALTHY; else echo UNHEALTHY; fi\n"
        )
        return env_file, args_file, script

    def test_health_probe_bounded_and_success_body(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            _, args_file, script = self._probe_fixture(
                tmp, '{"status":"success"}\\n200'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "HEALTHY")
            args = args_file.read_text()
            self.assertIn("--max-time 5", args)
            self.assertIn("--connect-timeout 2", args)
            self.assertIn("--proto =http", args)
            self.assertIn("--proto-redir =http", args)
            self.assertIn("/health?health_access_key=healthkey123", args)
            self.assertIn("127.0.0.1:18143", args)

    def test_health_probe_rejects_non_200_and_wrong_body(self) -> None:
        for body in (
            '{"status":"success"}\\n401',
            '{"status":"error","error":"Some dependencies are unavailable"}\\n503',
            '{"status":"unauthorized"}\\n401',
            '{"status":"success"}\\n200',
            "",
        ):
            with self.subTest(body=body):
                with tempfile.TemporaryDirectory() as tmpdir:
                    tmp = Path(tmpdir)
                    # The fourth case is valid (200+success); skip max-time
                    # expectation and assert the probe result only.
                    _, _, script = self._probe_fixture(tmp, body)
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    expected = (
                        "HEALTHY"
                        if body == '{"status":"success"}\\n200'
                        else "UNHEALTHY"
                    )
                    self.assertEqual(proc.stdout.strip(), expected)

    def test_rollback_probe_paths(self) -> None:
        fn = _extract_function(self.ct, "opencti_rollback_and_probe")
        for rollback_rc, wait_rc, expected in (
            (0, 0, "Rolled back to the previous"),
            (0, 1, "Rollback version also failed"),
            (1, 0, "Rollback failed"),
        ):
            with self.subTest(rollback_rc=rollback_rc, wait_rc=wait_rc):
                script = (
                    fn
                    + "\n"
                    + f'tap_pkg_rollback() {{ echo "ROLLBACK:$1"; return {rollback_rc}; }}\n'
                    + 'ln() { echo "LN:$*"; }\n'
                    + 'systemctl() { echo "SYSTEMCTL:$*"; return 0; }\n'
                    + f"opencti_wait_for_health() {{ return {wait_rc}; }}\n"
                    + 'msg_error() { echo "MSG:$*"; }\n'
                    + "opencti_rollback_and_probe\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn("ROLLBACK:opencti", proc.stdout)
                self.assertIn(expected, proc.stdout)
                if rollback_rc == 0:
                    self.assertIn(
                        "LN:-sf /opt/opencti/current/bin/opencti", proc.stdout
                    )
                    self.assertIn(
                        "LN:-sf /opt/opencti/current/bin/opencti-worker", proc.stdout
                    )
                    self.assertIn("SYSTEMCTL:restart opencti", proc.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_lines_nsapp_and_exported_vars(self) -> None:
        lines = self.ct.splitlines()
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text().splitlines()[:3]
        self.assertEqual(lines[:3], ztnet)
        self.assertIn('APP="OpenCTI"', self.ct)
        var_idx = lines.index("variables")
        nsapp_idx = next(
            i for i, line in enumerate(lines) if line.startswith('NSAPP="opencti"')
        )
        self.assertGreater(nsapp_idx, var_idx)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        for exported in (
            "export var_opencti_host=",
            "export var_opencti_port=",
            "export var_opencti_base_url=",
        ):
            self.assertIn(exported, self.ct)
        self.assertIn("function update_script() {", self.ct)
        self.assertIn("start\nbuild_container\ndescription", self.ct)
        self.assertIn("motd_ssh\ncustomize\ncleanup_lxc", self.installer)

    def test_update_script_pins_version_and_rolls_back(self) -> None:
        update = _extract_function(self.ct, "update_script")
        self.assertIn(f'local version="{PIN}"', update)
        self.assertIn(
            'tap_pkg_update opencti "$version" "${TAP_ARCH:-linux-x86_64}"', update
        )
        self.assertIn("opencti-latest", update)
        self.assertIn("opencti_rollback_and_probe", update)
        self.assertIn("opencti_wait_for_health", update)
        self.assertIn("systemctl restart opencti", update)
        self.assertIn("TAP_RELEASE_BASE", update)
        self.assertIn("tap-pkg helper not found", update)

    def _run_update_script(
        self,
        tmp: Path,
        *,
        switch_to: str,
        tap_rc: int,
        restart_rc: int,
        wait_rc: int,
    ) -> subprocess.CompletedProcess:
        opt = tmp / "opt"
        current = opt / "current"
        (opt / "versions").mkdir(parents=True)
        current.symlink_to("versions/v1-linux-x86_64")
        env_file = opt / "opencti.env"
        env_file.write_text("APP__PORT=18143\n")
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        fake_node = bin_dir / "node"
        fake_node.write_text("#!/usr/bin/env bash\necho v24.0.0\n")
        fake_node.chmod(0o755)
        local_bin = tmp / "usr" / "local" / "bin"
        local_bin.mkdir(parents=True)
        helper = tmp / "tap-pkg.func"
        helper.write_text(
            "tap_pkg_update() {\n"
            '  if [[ -n "${TAP_SWITCH_TO:-}" ]]; then\n'
            '    ln -sfn "$TAP_SWITCH_TO" "$OPENCTI_CURRENT"\n'
            "  fi\n"
            '  return "${TAP_UPDATE_RC:-0}"\n'
            "}\n"
            "tap_pkg_rollback() { return 0; }\n"
        )
        update = _extract_function(self.ct, "update_script")
        update = update.replace("/usr/local/lib/heretek/tap-pkg.func", str(helper))
        update = update.replace("/opt/opencti", str(opt))
        update = update.replace("/usr/local/bin", str(local_bin))
        script = (
            "set -e\n"
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            "msg_info() { :; }\n"
            "msg_ok() { :; }\n"
            'msg_error() { echo "MSG:$*"; }\n'
            'opencti_rollback_and_probe() { echo "ROLLBACK_CALLED"; }\n'
            'opencti_wait_for_health() { return "${WAIT_RC:-0}"; }\n'
            "systemctl() {\n"
            '  if [[ "$1" == "restart" && "$2" == "opencti" ]]; then\n'
            '    return "${RESTART_RC:-0}"\n'
            "  fi\n"
            '  if [[ "$1" == "is-enabled" ]]; then return 1; fi\n'
            "  return 0\n"
            "}\n"
            f'OPENCTI_ENV_FILE="{env_file}"\n'
            f'OPENCTI_CURRENT="{current}"\n' + update + "\nupdate_script\n"
        )
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["TAP_SWITCH_TO"] = switch_to
        env["TAP_UPDATE_RC"] = str(tap_rc)
        env["RESTART_RC"] = str(restart_rc)
        env["WAIT_RC"] = str(wait_rc)
        return self.run_bash(script, env=env)

    def test_update_rolls_back_only_when_package_changed(self) -> None:
        cases = (
            (0, "", 1, 0, False, "already current, not rolling back"),
            (1, "", 0, 0, False, "failed before activation"),
            (0, "", 0, 1, False, "already current, not rolling back"),
            (0, "versions/v2-linux-x86_64", 1, 0, True, "rolling back"),
            (0, "versions/v2-linux-x86_64", 0, 1, True, "rolling back"),
            (1, "versions/v2-linux-x86_64", 0, 0, True, "after activation"),
        )
        for tap_rc, switch_to, restart_rc, wait_rc, rollback, marker in cases:
            with self.subTest(
                tap_rc=tap_rc,
                switch_to=switch_to,
                restart_rc=restart_rc,
                wait_rc=wait_rc,
            ):
                with tempfile.TemporaryDirectory() as tmpdir:
                    proc = self._run_update_script(
                        Path(tmpdir),
                        switch_to=switch_to,
                        tap_rc=tap_rc,
                        restart_rc=restart_rc,
                        wait_rc=wait_rc,
                    )
                self.assertEqual(proc.returncode, 1, proc.stderr)
                self.assertEqual(
                    "ROLLBACK_CALLED" in proc.stdout, rollback, proc.stdout
                )
                self.assertIn(marker, proc.stdout)

    # --- structural: installer ---------------------------------------

    def test_install_has_boot_bootstrap_and_tap_install(self) -> None:
        text = self.installer
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', text)
        self.assertIn(
            "color\nverb_ip6\ncatch_errors\nsetting_up_container\nnetwork_check\nupdate_os",
            text,
        )
        self.assertIn('OPENCTI_VERSION="${OPENCTI_VERSION:-7.261215.0}"', text)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', text)
        self.assertIn("TAP_RELEASE_BASE", text)
        self.assertIn("releases/download/opencti-latest", text)
        self.assertIn('tap_pkg_install opencti "$OPENCTI_VERSION" "$TAP_ARCH"', text)
        self.assertIn("msg_error", text)
        self.assertIn("check_container_storage", self.ct)
        self.assertIn("setup_nodejs", text)
        self.assertIn('NODE_VERSION="24" setup_nodejs', text)
        self.assertIn('node_major="$(node -v 2>/dev/null', text)
        self.assertIn("python3.13-config", text)

    def test_install_provisions_backing_services(self) -> None:
        text = self.installer
        # Elasticsearch via signed HTTPS apt repo, loopback bind.
        self.assertIn("https://artifacts.elastic.co/GPG-KEY-elasticsearch", text)
        self.assertIn("https://artifacts.elastic.co/packages/8.x/apt stable main", text)
        self.assertIn("gpg --batch --yes --dearmor", text)
        self.assertIn("network.host: 127.0.0.1", text)
        self.assertIn("xpack.security.enabled: false", text)
        self.assertIn("discovery.type: single-node", text)
        self.assertIn("thread_pool.search.queue_size: 5000", text)
        self.assertIn("sysctl -w vm.max_map_count=1048575", text)
        # Redis with requirepass + loopback bind.
        self.assertIn("bind 127.0.0.1", text)
        self.assertIn("requirepass %s", text)
        self.assertIn("REDISCLI_AUTH", text)
        # RabbitMQ loopback listener, upstream tuning, user/vhost setup.
        self.assertIn("listeners.tcp.default = 127.0.0.1:5672", text)
        self.assertIn("max_message_size = 536870912", text)
        self.assertIn("consumer_timeout = 86400000", text)
        self.assertIn('rabbitmqctl add_user opencti "$rabbit_password"', text)
        self.assertIn('rabbitmqctl set_permissions -p / opencti ".*" ".*" ".*"', text)
        self.assertIn("rabbitmq-plugins enable --offline rabbitmq_management", text)
        # Silo pinned deb URL + verified SHA-256, loopback address.
        self.assertIn(
            "https://github.com/pgsty/silo/releases/download/"
            "RELEASE.2026-12-16T00-00-00Z/"
            "silo_20261216000000.0.0-1PGSTY_amd64.deb",
            text,
        )
        self.assertIn(
            "6a2454ed0c9b58fba15aac8967d56c140aafaa81f05c4a9dcd2fb2f4e49b8b40",
            text,
        )
        self.assertIn("sha256sum -c -", text)
        self.assertIn("--address 127.0.0.1:9000 --console-address 127.0.0.1:9001", text)
        self.assertIn("/minio/health/live", text)

    def test_install_services_probe_and_env_persistence(self) -> None:
        text = self.installer
        self.assertIn('OPENCTI_ENV_FILE="/opt/opencti/opencti.env"', text)
        self.assertIn('OPENCTI_CREDS_FILE="/root/opencti-credentials.txt"', text)
        self.assertIn('OPENCTI_VAR_DIR="/opt/opencti/var/opencti"', text)
        self.assertIn("OPENCTI_VAR=${OPENCTI_VAR_DIR}", text)
        self.assertIn('chmod 600 "$OPENCTI_ENV_FILE"', text)
        self.assertIn('chmod 600 "$OPENCTI_CREDS_FILE"', text)
        self.assertIn('if [[ -s "$OPENCTI_ENV_FILE" ]]; then', text)
        self.assertIn(
            "Existing ${OPENCTI_ENV_FILE} preserved; secrets not regenerated", text
        )
        # systemd units: opencti + worker, env file, stable var state.
        self.assertIn("Description=OpenCTI cyber threat intelligence platform", text)
        self.assertIn("EnvironmentFile=${OPENCTI_ENV_FILE}", text)
        self.assertIn("ExecStart=/usr/local/bin/opencti", text)
        self.assertIn("Description=OpenCTI Python ingestion worker", text)
        self.assertIn("ExecStart=/usr/local/bin/opencti-worker", text)
        self.assertIn(
            "After=network-online.target elasticsearch.service redis-server.service rabbitmq-server.service silo.service",
            text,
        )
        # Health probe bounded; update path check.
        self.assertIn("--connect-timeout 2 --max-time 5", text)
        self.assertIn("/health?health_access_key=", text)
        self.assertIn("opencti_wait_for_health", text)
        self.assertIn("opencti_rollback_and_probe", self.ct)
        self.assertIn("opencti_rollback_and_probe", text)

    def test_no_scheme_less_banner_and_secret_leaks(self) -> None:
        # Dashboard line prints ${IP}:port scheme-less after a line
        # explaining plain HTTP; secrets are never echoed in msg_*.
        self.assertNotIn("http://${IP}", self.ct)
        self.assertNotIn("http://${IP}:", self.installer)
        self.assertIn("%s%s%s%s:%s%s", self.ct)
        self.assertNotIn(":18143%s", self.ct)
        self.assertIn('"${var_opencti_port:-18143}"', self.ct)
        self.assertIn("systemctl restart opencti-worker", self.ct)
        self.assertIn("never printed here", self.ct)

    def test_footer_uses_effective_port_and_worker_rollback(self) -> None:
        tail = self.ct[self.ct.index("readonly CL_RESET=") :]
        prelude = (
            'APP="OpenCTI"; CL=""; INFO=""; YW=""; TAB=""; GATEWAY="";\n'
            'BGN=""; IP="10.0.0.5"; CREATING=""; GN="";\n'
            "msg_ok() { :; }\n"
        )
        for port_env, expected_port in (("", "18143"), ("8443", "8443")):
            with self.subTest(port=expected_port):
                env = os.environ.copy()
                env.pop("var_opencti_port", None)
                if port_env:
                    env["var_opencti_port"] = port_env
                proc = self.run_bash(prelude + tail, env=env)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn(f"10.0.0.5:{expected_port}", proc.stdout)
                self.assertIn("systemctl restart opencti-worker", proc.stdout)

    # --- behavioral: backing-service failure propagation ------------

    def _provider_script(
        self,
        tmp: Path,
        name: str,
        prelude: str,
        replacements: tuple[tuple[str, str], ...],
    ) -> str:
        fn = _extract_function(self.installer, name)
        for old, new in replacements:
            fn = fn.replace(old, new)
        return (
            "set -e\n"
            'STD=""\n'
            'msg_error() { echo "ERR:$*"; }\n'
            "msg_info() { :; }\n"
            "msg_ok() { :; }\n"
            + prelude
            + "\n"
            + fn
            + f"\nif {name}; then echo SUCCESS; else echo FAIL; fi\n"
        )

    def test_provisioning_failures_propagate_before_readiness(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            base = Path(tmpdir)

            def case_dir(name: str) -> Path:
                d = base / name
                d.mkdir()
                return d

            d = case_dir("elasticsearch-install")
            script = self._provider_script(
                d,
                "opencti_install_elasticsearch",
                f'ELASTIC_REPO_KEYRING="{d}/elastic.keyring"\n'
                f'ELASTIC_REPO_LIST="{d}/elastic.list"\n'
                "curl() { return 1; }\n"
                "gpg() { return 0; }\n"
                "apt() { return 0; }\n",
                (
                    ("/tmp/elasticsearch-key.asc", str(d / "key.asc")),
                    ("/usr/share/keyrings", str(d / "keyrings")),
                ),
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAIL", proc.stdout)

            d = case_dir("elasticsearch-configure")
            script = self._provider_script(
                d,
                "opencti_configure_elasticsearch",
                "chown() { return 0; }\n"
                "sysctl() { return 0; }\n"
                "systemctl() {\n"
                '  if [[ "$1" == "restart" ]]; then return 1; fi\n'
                "  return 0\n"
                "}\n"
                "opencti_wait_for_http() { return 0; }\n",
                (("/etc/elasticsearch", str(d / "etc/elasticsearch")),),
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAIL", proc.stdout)

            d = case_dir("redis-configure")
            redis_conf = d / "etc" / "redis" / "redis.conf"
            redis_conf.parent.mkdir(parents=True)
            redis_conf.write_text("bind 0.0.0.0\nrequirepass old\n")
            script = self._provider_script(
                d,
                "opencti_configure_redis",
                'opencti_env_value() { echo "redispass"; }\n'
                "chown() { return 0; }\n"
                "systemctl() {\n"
                '  if [[ "$1" == "restart" ]]; then return 1; fi\n'
                "  return 0\n"
                "}\n"
                "redis-cli() { echo PONG; }\n",
                (("/etc/redis/redis.conf", str(redis_conf)),),
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAIL", proc.stdout)

            d = case_dir("rabbitmq-configure")
            (d / "etc" / "rabbitmq").mkdir(parents=True)
            script = self._provider_script(
                d,
                "opencti_configure_rabbitmq",
                'opencti_env_value() { echo "rabbitpass"; }\n'
                "chown() { return 0; }\n"
                "rabbitmq-plugins() { return 1; }\n"
                "systemctl() { return 0; }\n"
                'timeout() { shift; "$@"; }\n'
                "rabbitmq-diagnostics() { return 0; }\n"
                "rabbitmqctl() { return 0; }\n",
                (
                    ("/etc/rabbitmq", str(d / "etc/rabbitmq")),
                    ("/etc/systemd/system", str(d / "etc/systemd/system")),
                ),
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAIL", proc.stdout)

            d = case_dir("silo-install")
            (d / "etc" / "default").mkdir(parents=True)
            script = self._provider_script(
                d,
                "opencti_install_and_configure_silo",
                'opencti_env_value() { echo "value"; }\n'
                "curl() { return 0; }\n"
                "sha256sum() { return 0; }\n"
                "apt() { return 1; }\n"
                "install() { return 0; }\n"
                "chown() { return 0; }\n"
                "systemctl() { return 0; }\n"
                "opencti_wait_for_http() { return 0; }\n",
                (
                    ("/tmp/silo-opencti.deb", str(d / "silo.deb")),
                    ("/var/lib/opencti-silo", str(d / "var/lib/silo")),
                    ("/etc/default/silo", str(d / "etc/default/silo")),
                ),
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAIL", proc.stdout)

    def test_rabbitmq_distribution_and_epmd_loopback(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            d = Path(tmpdir)
            (d / "etc" / "rabbitmq").mkdir(parents=True)
            script = self._provider_script(
                d,
                "opencti_configure_rabbitmq",
                'opencti_env_value() { echo "rabbitpass"; }\n'
                "chown() { return 0; }\n"
                "rabbitmq-plugins() { return 0; }\n"
                "systemctl() { return 0; }\n"
                'timeout() { shift; "$@"; }\n'
                "rabbitmq-diagnostics() { return 0; }\n"
                "rabbitmqctl() { return 0; }\n",
                (
                    ("/etc/rabbitmq", str(d / "etc/rabbitmq")),
                    ("/etc/systemd/system", str(d / "etc/systemd/system")),
                ),
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("SUCCESS", proc.stdout)
            conf = (d / "etc/rabbitmq/rabbitmq.conf").read_text()
            self.assertIn("distribution.listener.interface = 127.0.0.1", conf)
            socket_dropin = (
                d / "etc/systemd/system/epmd.socket.d/loopback.conf"
            ).read_text()
            self.assertIn("ListenStream=\nListenStream=127.0.0.1:4369", socket_dropin)
            epmd_dropin = (
                d / "etc/systemd/system/epmd.service.d/loopback.conf"
            ).read_text()
            self.assertIn("Environment=ERL_EPMD_ADDRESS=127.0.0.1", epmd_dropin)
            rabbit_dropin = (
                d / "etc/systemd/system/rabbitmq-server.service.d/loopback.conf"
            ).read_text()
            self.assertIn("Environment=ERL_EPMD_ADDRESS=127.0.0.1", rabbit_dropin)

    # --- metadata ----------------------------------------------------

    def test_metadata_fields_match_installer(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "OpenCTI")
        self.assertEqual(meta["slug"], "opencti")
        self.assertEqual(meta["type"], "ct")
        self.assertEqual(meta["categories"], [6])
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18143)
        self.assertEqual(meta["config_path"], "/opt/opencti/opencti.env")
        self.assertIsNone(meta["logo"])
        self.assertIn(PIN, meta["description"])
        self.assertIn("18143", meta["description"])
        self.assertIn("Elasticsearch", meta["description"])
        self.assertEqual(len(meta["install_methods"]), 1)
        method = meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/opencti.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 4, "ram": 8192, "hdd": 30, "os": "Debian", "version": "13"},
        )
        # ct resource defaults agree with the catalog JSON.
        self.assertIn('var_cpu="${var_cpu:-4}"', self.ct)
        self.assertIn('var_ram="${var_ram:-8192}"', self.ct)
        self.assertIn('var_disk="${var_disk:-30}"', self.ct)
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        notes = meta["notes"]
        self.assertTrue(notes)
        for note in notes:
            self.assertEqual(set(note), {"text", "type"})
            self.assertIn(note["type"], {"info", "warning"})
        joined = "\n".join(note["text"] for note in notes)
        for expected in (
            "opencti.env",
            "mode 0600",
            "never printed",
            "Elasticsearch",
            "Redis",
            "RabbitMQ",
            "Silo",
            "ALL interfaces",
            "TLS reverse proxy",
            "plain-HTTP",
            "7.261215.0",
            "fails closed",
            "Apache-2.0",
            "OpenCTI Enterprise Edition License",
            "connectors",
        ):
            self.assertIn(expected, joined)


if __name__ == "__main__":
    unittest.main()
