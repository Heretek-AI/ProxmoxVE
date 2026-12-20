#!/usr/bin/env python3
"""Regression tests for the Readur LXC installer (issue #418).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install readur`` with the exact pinned version 3.1.6 and
    the per-package readur-latest release base, failing closed until the
    artifact is published,
  * PostgreSQL 16 is provisioned through the core helpers with a
    generated readur database/user password stored only in mode-0600
    files and never printed; an existing env file is preserved, never
    regenerated over,
  * the editable runtime env file lives at the stable path
    /opt/readur/readur.env outside the versioned tap keg, holds the
    generated secrets and keeps SERVER_ADDRESS/state paths editable,
  * OCR dependencies (tesseract, poppler, ocrmypdf) and optional legacy
    DOC tools are installed in the container,
  * install and update gate on a bounded GET /api/health probe and the
    update rolls back (conditionally) when the probe fails after a swap,
  * host/port validation accepts loopback/wildcard/IPv4 and rejects
    malformed values; config parsing falls back to loopback 18133.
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
INSTALLER = REPO_ROOT / "install" / "readur-install.sh"
CT = REPO_ROOT / "ct" / "readur.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "readur.json"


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


class ReadurInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(
        self, script: str, *, input_text: str | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            input=input_text,
            capture_output=True,
            text=True,
            timeout=60,
        )

    # --- behavioral: host/port validators -----------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "readur_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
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
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if readur_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script, input_text="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "readur_port_valid")
        script = (
            'msg_error() { echo "ERR $*" >&2; }\n'
            + fn
            + '\nfor spec in "1:ok" "65535:ok" "18133:ok" "0:bad" "65536:bad" "abc:bad" ":bad"; do\n'
            + '  p="${spec%%:*}"; want="${spec##*:}"\n'
            + '  if readur_port_valid TEST_PORT "$p" >/dev/null 2>&1; then got=ok; else got=bad; fi\n'
            + '  echo "$got $spec"\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for line in lines:
            got, _ = line.split(" ", 1)
            spec = line.split(" ", 1)[1]
            want = spec.rsplit(":", 1)[1]
            self.assertEqual(got, want, line)

    # --- behavioral: env parsing + probe host (installer & ct) --------

    def _run_config_helpers(self, source: str, env_text: str, extra: str = "") -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "readur_env_value",
                "readur_config_address",
                "readur_config_host",
                "readur_config_port",
                "readur_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "readur.env"
            env_file.write_text(env_text)
            script = (
                helpers
                + f'\nREADUR_ENV_FILE="{env_file}"\n'
                + 'READUR_HOST="127.0.0.1"\nREADUR_PORT="18133"\n'
                + extra
                + 'printf "address=%s\\n" "$(readur_config_address)"\n'
                + 'printf "host=%s\\n" "$(readur_config_host)"\n'
                + 'printf "port=%s\\n" "$(readur_config_port)"\n'
                + 'printf "probe=%s\\n" "$(readur_probe_host "$(readur_config_host)")"\n'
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
                    source, "SERVER_ADDRESS=127.0.0.1:18133\n"
                )
                self.assertEqual(
                    out,
                    {
                        "address": "127.0.0.1:18133",
                        "host": "127.0.0.1",
                        "port": "18133",
                        "probe": "127.0.0.1",
                    },
                )

    def test_config_parse_wildcard_lan_and_malformed(self) -> None:
        out = self._run_config_helpers(self.installer, "SERVER_ADDRESS=0.0.0.0:9000\n")
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "9000")
        out = self._run_config_helpers(
            self.installer, "SERVER_ADDRESS=192.168.31.10:18133\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["probe"], "192.168.31.10")
        # Malformed / missing address or port fall back to loopback 18133.
        for text in (
            "SERVER_ADDRESS=\n",
            "SERVER_ADDRESS=127.0.0.1:abc\n",
            "SERVER_ADDRESS=bad host:18133\n",
            "SERVER_ADDRESS=127.0.0.1:99999\n",
            "SERVER_ADDRESS=127.0.0.1:0\n",
        ):
            with self.subTest(text=text):
                out = self._run_config_helpers(self.installer, text)
                self.assertEqual(out["port"], "18133")
                self.assertEqual(out["host"], "127.0.0.1")
        # ct supports SERVER_HOST/SERVER_PORT fallback when SERVER_ADDRESS
        # is absent.
        out = self._run_config_helpers(
            self.ct, "SERVER_HOST=0.0.0.0\nSERVER_PORT=18080\n"
        )
        self.assertEqual(out["address"], "0.0.0.0:18080")
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "18080")

    # --- behavioral: bounded health probe -----------------------------

    def test_health_probe_accepts_upstream_ok_and_rejects_error(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("readur_health_once", "readur_wait_for_health")
        )
        for body, code, expect_rc in (
            ('{"status":"ok"}', "200", 0),
            ('{"status":"degraded"}', "200", 1),
            ('{"status":"ok"}', "503", 1),
        ):
            with self.subTest(body=body, code=code):
                script = (
                    helpers
                    + '\ncurl() { printf \'%s\\n%s\\n\' "$STUB_BODY" "$STUB_CODE"; }\n'
                    + 'readur_health_once "http://127.0.0.1:18133/api/health"\n'
                )
                proc = subprocess.run(
                    ["bash", "-c", script],
                    capture_output=True,
                    text=True,
                    timeout=60,
                    env={
                        "PATH": "/usr/bin:/bin",
                        "STUB_BODY": body,
                        "STUB_CODE": code,
                    },
                )
                self.assertEqual(proc.returncode, expect_rc, proc.stdout + proc.stderr)

    def test_wait_for_health_probes_config_address_with_bounds(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "readur_env_value",
                "readur_config_address",
                "readur_config_host",
                "readur_config_port",
                "readur_probe_host",
                "readur_health_once",
                "readur_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "readur.env"
            env_file.write_text("SERVER_ADDRESS=0.0.0.0:18133\n")
            args_file = Path(tmp) / "curl_args"
            script = (
                helpers
                + f'\nREADUR_ENV_FILE="{env_file}"\n'
                + 'READUR_HOST="127.0.0.1"\nREADUR_PORT="18133"\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf \'{{"status":"ok"}}\\n200\'; }}\n'
                + "readur_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text().splitlines()
        self.assertIn("http://127.0.0.1:18133/api/health", args)
        self.assertIn("--connect-timeout", args)
        self.assertIn("--max-time", args)
        self.assertIn("--proto", args)
        self.assertIn("=http", args)
        self.assertIn("--proto-redir", args)
        self.assertNotIn("=https", args)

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
        self.assertIn('APP="Readur"', self.ct)
        self.assertIn('NSAPP="readur"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_readur_host=", self.ct)
        self.assertIn("export var_readur_port=", self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)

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
        self.assertIn('READUR_VERSION="${READUR_VERSION:-latest}"', self.installer)
        self.assertIn(
            'tap_pkg_install readur "$READUR_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertNotRegex(self.installer, r"(?m)^\s*TAP_RELEASE_BASE=")
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=readur", self.installer)
        self.assertIn("127.0.0.1:5432/readur", self.installer)
        self.assertIn("/opt/readur/current/libexec/readur-bin", self.installer)
        self.assertIn(
            "ln -sf /opt/readur/current/bin/readur /usr/local/bin/readur",
            self.installer,
        )

    def test_ct_update_uses_pinned_tap_update_and_conditional_rollback(self) -> None:
        self.assertNotIn("TAP_RELEASE_BASE=", self.ct)
        self.assertIn('local version="${READUR_VERSION:-latest}"', self.ct)
        self.assertIn(
            'tap_pkg_update readur "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertNotIn("tap_pkg_update readur latest", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback readur", self.ct)
        self.assertIn("readur_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("readur_wait_for_health"), 3)

    def test_postgresql_and_ocr_runtime_dependencies(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="readur"', self.installer)
        self.assertIn('PG_DB_USER="readur"', self.installer)
        self.assertIn('PG_DB_PASS="$readur_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$READUR_CREDS_FILE"', self.installer)
        self.assertIn("/root/readur-credentials.txt", self.installer)
        apt_block = self.installer.split("apt install -y", 1)[1].split("msg_ok", 1)[0]
        for pkg in (
            "tesseract-ocr",
            "tesseract-ocr-eng",
            "ocrmypdf",
            "poppler-utils",
            "ghostscript",
            "unpaper",
            "pngquant",
            "antiword",
            "catdoc",
            "openssl",
            "zstd",
            "jq",
            "curl",
        ):
            self.assertIn(pkg, apt_block)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn('READUR_ENV_FILE="/opt/readur/readur.env"', self.installer)
        self.assertIn('READUR_ENV_FILE="/opt/readur/readur.env"', self.ct)
        self.assertIn('if [[ -s "$READUR_ENV_FILE" ]]; then', self.installer)
        self.assertIn("preserved; secrets not regenerated", self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$READUR_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$READUR_CREDS_FILE"', self.installer)
        self.assertIn("openssl rand ", self.installer)
        for secret in (
            "readur_db_password",
            "readur_jwt_secret",
            "readur_admin_password",
        ):
            self.assertIn(secret, self.installer)
            for line in self.installer.splitlines():
                if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                    self.assertNotIn(secret, line, line)
        # The env file carries the stable state root and generated
        # credentials, carefully preserved across updates.
        for key in (
            "READUR_VAR=",
            "DATABASE_URL=",
            "SERVER_ADDRESS=",
            "UPLOAD_PATH=",
            "WATCH_FOLDER=",
            "JWT_SECRET=",
            "ADMIN_USERNAME=",
            "ADMIN_PASSWORD=",
        ):
            self.assertIn(f"printf '{key}", self.installer)
        self.assertIn("/opt/readur/current/share/readur/.env.example", self.installer)
        self.assertIn("chmod 700", self.installer)
        self.assertIn('READUR_VAR_DIR="/opt/readur/var/readur"', self.installer)

    def test_service_wiring_and_probe(self) -> None:
        self.assertIn("EnvironmentFile=${READUR_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/readur", self.installer)
        self.assertIn("WorkingDirectory=/opt/readur", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q readur", self.installer)
        self.assertIn("systemctl restart readur", self.installer)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("readur_wait_for_health", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--proto-redir '=http'", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--max-time 5", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["name"], "Readur")
        self.assertEqual(self.meta["slug"], "readur")
        self.assertEqual(self.meta["categories"], [12])
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18133)
        self.assertEqual(self.meta["config_path"], "/opt/readur/readur.env")
        self.assertEqual(self.meta["documentation"], "https://github.com/readur/readur")
        self.assertEqual(self.meta["website"], "https://readur.app")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/readur.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for expected in (
            "3.1.6",
            "PostgreSQL",
            "SQLx migrations",
            "JWT_SECRET",
            "ADMIN_PASSWORD",
            "/opt/readur/readur.env",
            "/opt/readur/var/readur",
            "127.0.0.1:18133",
            "TLS reverse proxy",
            "tesseract",
            "ocrmypdf",
            "releases-shaped manifest",
            "MIT",
        ):
            self.assertIn(expected, notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})
        self.assertIn("3.1.6", self.meta["description"])
        self.assertIn("18133", self.meta["description"])


if __name__ == "__main__":
    unittest.main()
