#!/usr/bin/env python3
"""Regression tests for the Koha LXC installer (ProxmoxVE issue #460).

Covers the contract the installer must keep:
  * ct/koha.sh first three lines stay fixed, NSAPP/var_install pin the
    koha slug after variables(), and the configured resources match the
    catalog entry;
  * the installer consumes the homebrew-tap standalone koha package
    through tap_pkg_install with the exact pinned version 26.11.00 and
    the per-package koha-latest release base, failing closed until the
    artifact is published;
  * host/port validation, env-file parsing and probe helpers behave
    deterministically, and the bounded HTTP probe shares the same
    200/301/302/303 acceptance logic in install and update;
  * the mode-0600 env file is seeded from generated secrets exactly once,
    is preserved byte-for-byte on reinstall, never prints secret values,
    and the installer provisions the Debian Perl module closure,
    starman, MariaDB and idzebra-2.0, then renders config, runs the
    idempotent init-db/create-admin steps, and supervises koha.service;
  * the updater swaps via tap_pkg_update, refreshes config, restarts,
    gates on the OPAC probe and rolls back on post-swap failure.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the ct script,
installer, systemd unit text, and JSON metadata. Requires: bash,
python3.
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
INSTALLER = REPO_ROOT / "install" / "koha-install.sh"
CT = REPO_ROOT / "ct" / "koha.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "koha.json"
README_ROOT = REPO_ROOT
PINS = REPO_ROOT / ".." / "koha-tap" / ".github" / "upstream-pins.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class KohaInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, **kwargs) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            **kwargs,
        )

    # --- structural: ct header, pin, metadata ------------------------

    def test_ct_header_and_slug_pin(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('APP="Koha"', self.ct)
        self.assertIn('NSAPP="koha"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertGreater(
            self.ct.index('\nNSAPP="koha"'), self.ct.index("\nvariables\n")
        )
        self.assertIn('export var_koha_host="${var_koha_host:-}"', self.ct)
        self.assertIn('export var_koha_port="${var_koha_port:-}"', self.ct)
        # Resource defaults match the catalog JSON (contract test also
        # enforces this globally).
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-30}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_metadata_fields(self) -> None:
        self.assertEqual(self.meta["name"], "Koha")
        self.assertEqual(self.meta["slug"], "koha")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18118)
        self.assertEqual(self.meta["config_path"], "/opt/koha/koha.env")
        self.assertIn("GPL-3.0-or-later", json.dumps(self.meta))
        methods = self.meta["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["type"], "default")
        self.assertEqual(methods[0]["script"], "ct/koha.sh")
        self.assertEqual(
            methods[0]["resources"],
            {
                "cpu": 2,
                "ram": 4096,
                "hdd": 30,
                "os": "Debian",
                "version": "13",
            },
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        note_text = "\n".join(note["text"] for note in self.meta["notes"])
        self.assertIn("/opt/koha/koha.env", note_text)
        self.assertIn("/opt/koha/var/koha/etc", note_text)
        self.assertIn("/root/koha-credentials.txt", note_text)
        self.assertIn("mode 0600", note_text)
        self.assertIn("127.0.0.1:18118", note_text)
        self.assertIn("TLS reverse proxy", note_text)
        self.assertIn("26.11.00", note_text)
        self.assertIn("koha-latest", note_text)
        self.assertIn("GPL-3.0-or-later", note_text)
        self.assertIn("Zebra", note_text)

    # --- structural: installer pin/fail-closed/service ----------------

    def test_installer_pin_and_fail_closed(self) -> None:
        self.assertIn('KOHA_VERSION="${KOHA_VERSION:-26.11.00}"', self.installer)
        self.assertIn('KOHA_ENV_FILE="/opt/koha/koha.env"', self.installer)
        self.assertIn('KOHA_VAR_DIR="/opt/koha/var/koha"', self.installer)
        self.assertIn('KOHA_CREDS_FILE="/root/koha-credentials.txt"', self.installer)
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/koha-latest"',
            self.installer,
        )
        self.assertIn(
            'if ! tap_pkg_install koha "$KOHA_VERSION" "$TAP_ARCH"; then',
            self.installer,
        )
        self.assertIn(
            "Tap install of koha failed (nothing was activated)", self.installer
        )
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func",
            self.installer,
        )
        self.assertIn("setup_mariadb", self.installer)
        self.assertIn('MARIADB_DB_NAME="koha" MARIADB_DB_USER="koha"', self.installer)
        # The huge Perl closure includes representative mandatory
        # packages from upstream koha-perldeps + starman.
        for pkg in (
            "libdbd-mysql-perl",
            "libmodule-cpanfile-perl",
            "libmojolicious-perl",
            "libyaml-libyaml-perl",
            "libdbix-runsql-perl",
            "libcrypt-eksblowfish-perl",
            "starman",
        ):
            self.assertIn(f"  {pkg}\n", self.installer)
        self.assertIn("idzebra-2.0", self.installer)
        self.assertIn("apache2-utils", self.installer)

    def test_installer_config_bootstrap_and_service(self) -> None:
        # Config is rendered through the tap launcher, then init-db and
        # create-admin run through the same launcher/env before systemd
        # start; env and generated creds stay outside the versioned keg.
        self.assertIn(
            'KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /opt/koha/current/bin/koha setup',
            self.installer,
        )
        self.assertIn("/opt/koha/current/bin/koha init-db", self.installer)
        self.assertIn(
            'KOHA_ADMIN_PASSWORD="$koha_admin_password" /opt/koha/current/bin/koha create-admin "$KOHA_ADMIN_USER" MAIN S',
            self.installer,
        )
        self.assertIn("ExecStart=/opt/koha/current/bin/koha serve", self.installer)
        self.assertIn("Environment=KOHA_VAR=${KOHA_VAR_DIR}", self.installer)
        self.assertIn("Environment=KOHA_ENV_FILE=${KOHA_ENV_FILE}", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("After=network-online.target mariadb.service", self.installer)
        self.assertIn("systemctl enable -q koha", self.installer)
        self.assertIn("systemctl restart koha", self.installer)
        self.assertIn("koha_wait_for_health", self.installer)
        self.assertIn("/opac/opac-main.pl", self.installer)
        # Secrets are never printed; the generated admin password is
        # read back from the mode-0600 credentials file, used via env,
        # then unset.
        self.assertIn('chmod 600 "$KOHA_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$KOHA_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$KOHA_DB_CREDS_FILE"', self.installer)
        self.assertIn("unset koha_db_password koha_zebra_password", self.installer)
        self.assertIn("unset koha_admin_password", self.installer)
        self.assertIn("never printed", self.installer)
        # No secret value is echoed to stdout/stderr.
        self.assertNotRegex(
            self.installer,
            r"msg_(info|ok|error)[^\n]*\$(koha_db_password|koha_encryption_key|koha_api_secret|koha_zebra_password|koha_admin_password|koha_bcrypt_settings)",
        )
        # The installer refuses to regenerate over an existing env file
        # and preserves it byte-for-byte.
        self.assertIn('if [[ -s "$KOHA_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            "Existing ${KOHA_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )

    def test_ct_updater_pin_and_rollback(self) -> None:
        self.assertIn('local version="26.11.00"', self.ct)
        self.assertIn(
            'tap_pkg_update koha "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/koha-latest"',
            self.ct,
        )
        self.assertIn("tap_pkg_rollback koha", self.ct)
        self.assertIn("koha_rollback_and_probe", self.ct)
        self.assertIn("koha_wait_for_health", self.ct)
        self.assertIn(
            'KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /opt/koha/current/bin/koha setup',
            self.ct,
        )
        self.assertIn("systemctl restart koha", self.ct)
        self.assertNotIn("wait -n", self.installer + self.ct)
        self.assertNotRegex(self.ct, r"http://\$\{IP\}:18118")
        # Footer is scheme-less and prints port 18118 through the IP arg.
        self.assertIn("%s:18118", self.ct)
        self.assertIn('"${IP}"', self.ct)
        # The update flow should not stop the service before the tap
        # download/swaps; the first top-level stop/restart is post-swap.
        body = _extract_function(self.ct, "update_script")
        self.assertLess(
            body.index("tap_pkg_update koha"), body.index("systemctl restart koha")
        )

    # --- behavioral: validators --------------------------------------

    def test_host_and_port_validators(self) -> None:
        fn_host = _extract_function(self.installer, "koha_host_valid")
        fn_port = _extract_function(self.installer, "koha_port_valid")
        script = (
            'msg_error() { printf "ERR:%s\\n" "$*"; }\n'
            + fn_host
            + "\n"
            + fn_port
            + """
while IFS= read -r h; do
  if koha_host_valid "$h"; then echo "HOST_OK $h"; else echo "HOST_BAD $h"; fi
done <<'EOF'
127.0.0.1
192.168.31.10
0.0.0.0
localhost
10.0.0.256
999.0.0.1
example.com
1.2.3
1.2.3.4.5
::1

EOF
while IFS= read -r p; do
  if koha_port_valid PORT "$p" 2>/dev/null; then echo "PORT_OK $p"; else echo "PORT_BAD $p"; fi
done <<'EOF'
18118
1
65535
0
65536
99999
abc
-1

EOF
"""
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in ("127.0.0.1", "192.168.31.10", "0.0.0.0", "localhost"):
            self.assertIn(f"HOST_OK {host}", lines)
        for host in (
            "10.0.0.256",
            "999.0.0.1",
            "example.com",
            "1.2.3",
            "1.2.3.4.5",
            "::1",
        ):
            self.assertIn(f"HOST_BAD {host}", lines)
        for port in ("18118", "1", "65535"):
            self.assertIn(f"PORT_OK {port}", lines)
        for port in ("0", "65536", "99999", "abc"):
            self.assertIn(f"PORT_BAD {port}", lines)

    # --- behavioral: config parsing (installer + ct) -----------------

    def _config_helpers(self, source: str, env_content: str) -> dict[str, str]:
        helper_names = (
            "koha_env_value",
            "koha_probe_host",
            "koha_health_once",
        )
        if "koha_env_host()" in source:
            names = helper_names + ("koha_env_host", "koha_env_port")
            if "koha_host_valid()" in source:
                names = helper_names + ("koha_host_valid", "koha_env_host", "koha_env_port")
        else:
            names = helper_names + ("koha_config_host", "koha_config_port")
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "koha.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nKOHA_ENV_FILE="{env_file}"\nKOHA_HOST="127.0.0.1"\nKOHA_PORT="18118"\n'
            )
            if "koha_env_host()" in source:
                script += (
                    'printf "host=%s\\n" "$(koha_env_host)"\n'
                    'printf "port=%s\\n" "$(koha_env_port)"\n'
                    'printf "probe=%s\\n" "$(koha_probe_host "$(koha_env_host)")"\n'
                )
            else:
                script += (
                    'printf "host=%s\\n" "$(koha_config_host)"\n'
                    'printf "port=%s\\n" "$(koha_config_port)"\n'
                    'printf "probe=%s\\n" "$(koha_probe_host "$(koha_config_host)")"\n'
                )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_config_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._config_helpers(
                    source,
                    "KOHA_HOST=127.0.0.1\nKOHA_PORT=18118\n",
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18118", "probe": "127.0.0.1"},
                )

    def test_env_config_parse_wildcard_and_lan_binds(self) -> None:
        out = self._config_helpers(
            self.installer, "KOHA_HOST=0.0.0.0\nKOHA_PORT=18119\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "18119")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._config_helpers(
            self.installer, "KOHA_HOST=192.168.31.10\nKOHA_PORT=18118\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_config_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "KOHA_PORT=abc\n",
                "KOHA_PORT=99999\n",
                "KOHA_PORT=0\n",
                "KOHA_HOST=not a host\nKOHA_PORT=18118\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._config_helpers(source, content)
                    self.assertEqual(out["port"], "18118")
                    if "not a host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: bounded health probe ----------------------------

    def _run_health(
        self, source: str, code: str, wait: bool = False
    ) -> subprocess.CompletedProcess:
        names = [
            "koha_env_value",
            "koha_probe_host",
            "koha_health_once",
            "koha_wait_for_health",
        ]
        if "koha_env_host()" in source:
            names += ["koha_env_host", "koha_env_port"]
        else:
            names += ["koha_config_host", "koha_config_port"]
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fakebin = root / "bin"
            fakebin.mkdir()
            fake_curl = fakebin / "curl"
            fake_curl.write_text(
                f'#!/bin/sh\nprintf "%s" "{code}"\n',
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            env_file = root / "koha.env"
            env_file.write_text(
                "KOHA_HOST=127.0.0.1\nKOHA_PORT=18118\n", encoding="utf-8"
            )
            script = (
                helpers
                + f'\nKOHA_ENV_FILE="{env_file}"\nKOHA_HOST="127.0.0.1"\nKOHA_PORT="18118"\n'
                + "if koha_wait_for_health; then echo HEALTH_OK; else echo HEALTH_BAD; fi\n"
            )
            env = {
                **os.environ,
                "PATH": f"{fakebin}:{os.environ.get('PATH', '')}",
                "KOHA_PROBE_TIMEOUT": "0" if not wait else "5",
            }
            return self.run_bash(script, env=env)

    def test_health_probe_accepts_expected_codes_and_is_shared(self) -> None:
        for source_name, source in (("install", self.installer), ("ct", self.ct)):
            for code in ("200", "301", "302", "303"):
                with self.subTest(source=source_name, code=code):
                    proc = self._run_health(source, code, wait=True)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertIn("HEALTH_OK", proc.stdout)
            for code in ("000", "404", "500", "503"):
                with self.subTest(source=source_name, code=code):
                    proc = self._run_health(source, code, wait=False)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertIn("HEALTH_BAD", proc.stdout)
            # The probe URL is the OPAC entry script and curl is bounded
            # with --proto/--proto-redir and --max-time in both scripts.
            self.assertIn("/opac/opac-main.pl", source)
            self.assertIn("--proto '=http' --proto-redir '=http'", source)
            self.assertIn("--max-time 5", source)

    # --- behavioral: env seeding / preservation / permissions --------

    def test_seed_env_file_once_preserves_existing_and_sets_mode(self) -> None:
        fn = _extract_function(self.installer, "koha_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "koha.env"
            script = (
                "msg_info() { printf 'INFO:%s\\n' \"$*\"; }\n"
                + fn
                + f'\nKOHA_ENV_FILE="{env_file}"\n'
                + 'KOHA_HOST="127.0.0.1"\nKOHA_PORT="18118"\n'
                + 'koha_db_password="dbpass1"\n'
                + 'koha_zebra_password="zebrapass1"\n'
                + 'koha_encryption_key="encryptkey1"\n'
                + 'koha_api_secret="apisecret1"\n'
                + "koha_bcrypt_settings='$2a$10$abcdefghijklmnopqrstuv'\n"
                + "koha_seed_env_file\n"
                + "echo AFTER_FIRST\n"
                + "koha_seed_env_file\n"
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertNotIn("dbpass1", first.stdout + first.stderr)
            self.assertIn("AFTER_FIRST", first.stdout)
            self.assertIn("INFO:Existing", first.stdout)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn("KOHA_DB_PASS=dbpass1\n", content)
            self.assertIn("KOHA_ZEBRA_PASS=zebrapass1\n", content)
            self.assertIn("KOHA_ENCRYPTION_KEY=encryptkey1\n", content)
            self.assertIn("KOHA_API_SECRET=apisecret1\n", content)
            self.assertIn(
                "KOHA_BCRYPT_SETTINGS=$2a$10$abcdefghijklmnopqrstuv\n", content
            )
            self.assertIn("KOHA_HOST=127.0.0.1\n", content)
            self.assertIn("KOHA_PORT=18118\n", content)
            # A second call with different secrets preserves the file.
            second = self.run_bash(
                script.replace("dbpass1", "OTHERPASS").replace(
                    "KOHA_DB_PASS=dbpass1", "KOHA_DB_PASS=OTHERPASS"
                )
            )
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(env_file.read_text(encoding="utf-8"), content)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_launcher_runtime_relocation_contract(self) -> None:
        # The installer fails closed if the standalone launcher was not
        # relocated (absolute nonexistent Perl path) and checks starman.
        self.assertIn('koha_launcher_perl="$(sed -n', self.installer)
        self.assertIn('s/^KOHA_PERL="\\(.*\\)"$/\\1/p', self.installer)
        self.assertIn("not relocated for this host yet", self.installer)
        self.assertIn("command -v starman", self.installer)


if __name__ == "__main__":
    unittest.main()
