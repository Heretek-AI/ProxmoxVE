#!/usr/bin/env python3
"""Regression tests for the native Koha LXC installer.

Covers the contract the installer and updater must keep:
  * ct/koha.sh first three lines stay fixed and NSAPP/var_install pin koha,
  * native installation fetches Koha directly from
    https://download.koha-community.org/ without tap-pkg, provisions Debian's
    koha-perldeps Perl module closure, starman, MariaDB and idzebra-2.0,
  * host/port validation, env-file parsing and bounded HTTP probe helpers
    behave deterministically,
  * the mode-0600 env file is seeded once, preserved byte-for-byte on
    reinstall, never prints secrets, and init-db/create-admin run cleanly,
  * the native updater stages before stop, refreshes config, restarts,
    gates on /opac/opac-main.pl, records version after probe, and rolls
    back on failure.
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


def _extract_function(text: str, name: str) -> str:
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
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-30}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_no_tap_pkg_banner_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("tap_pkg", text, name)
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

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
        self.assertIn("download.koha-community.org", note_text)
        self.assertIn("GPL-3.0-or-later", note_text)
        self.assertIn("Zebra", note_text)

    def test_native_installer_dependencies_and_download(self) -> None:
        self.assertIn(
            'KOHA_DOWNLOAD_INDEX="https://download.koha-community.org/"', self.installer
        )
        self.assertIn('KOHA_ENV_FILE="/opt/koha/koha.env"', self.installer)
        self.assertIn('KOHA_VAR_DIR="/opt/koha/var/koha"', self.installer)
        self.assertIn('KOHA_CREDS_FILE="/root/koha-credentials.txt"', self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        self.assertIn("koha_stage_templates", self.installer)
        self.assertIn("koha_write_runtime_files", self.installer)
        self.assertIn("setup_mariadb", self.installer)
        self.assertIn('MARIADB_DB_NAME="koha" MARIADB_DB_USER="koha"', self.installer)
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
        self.assertIn(
            'KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /usr/local/bin/koha setup',
            self.installer,
        )
        self.assertIn("/usr/local/bin/koha init-db", self.installer)
        self.assertIn(
            'KOHA_ADMIN_PASSWORD="$koha_admin_password" /usr/local/bin/koha create-admin "$KOHA_ADMIN_USER" MAIN S',
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/koha serve", self.installer)
        self.assertIn("Environment=KOHA_VAR=${KOHA_VAR_DIR}", self.installer)
        self.assertIn("Environment=KOHA_ENV_FILE=${KOHA_ENV_FILE}", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("After=network-online.target mariadb.service", self.installer)
        self.assertIn("systemctl enable -q koha", self.installer)
        self.assertIn("systemctl restart koha", self.installer)
        self.assertIn("koha_wait_for_health", self.installer)
        self.assertIn("/opac/opac-main.pl", self.installer)
        self.assertIn('chmod 600 "$KOHA_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$KOHA_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$KOHA_DB_CREDS_FILE"', self.installer)
        self.assertIn("unset koha_db_password koha_zebra_password", self.installer)
        self.assertIn("unset koha_admin_password", self.installer)
        self.assertNotRegex(
            self.installer,
            r"msg_(info|ok|error)[^\n]*\$(koha_db_password|koha_encryption_key|koha_api_secret|koha_zebra_password|koha_admin_password|koha_bcrypt_settings)",
        )
        self.assertIn('if [[ -s "$KOHA_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            "Existing ${KOHA_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )

    def test_ct_updater_stages_before_stop_and_rolls_back(self) -> None:
        self.assertIn("koha_resolve_latest_version", self.ct)
        self.assertIn("koha_rollback_and_probe", self.ct)
        self.assertIn("koha_wait_for_health", self.ct)
        self.assertIn(
            'KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /usr/local/bin/koha setup',
            self.ct,
        )
        self.assertIn("systemctl restart koha", self.ct)
        self.assertNotIn("wait -n", self.installer + self.ct)
        self.assertNotRegex(self.ct, r"http://\$\{IP\}:18118")
        self.assertIn("%s:18118", self.ct)
        self.assertIn('"${IP}"', self.ct)
        body = _extract_function(self.ct, "update_script")
        self.assertLess(body.index("curl -fsSL"), body.index("systemctl stop koha"))
        self.assertLess(
            body.index("koha_wait_for_health"), body.index('>"$KOHA_VERSION_FILE"')
        )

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

    def _config_helpers(self, source: str, env_content: str) -> dict[str, str]:
        helper_names = (
            "koha_env_value",
            "koha_probe_host",
            "koha_health_once",
        )
        if "koha_env_host()" in source:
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
            names += ["koha_host_valid", "koha_env_host", "koha_env_port"]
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

    def test_health_probe_accepts_only_200_and_is_shared(self) -> None:
        for source_name, source in (("install", self.installer), ("ct", self.ct)):
            for code in ("200",):
                with self.subTest(source=source_name, code=code):
                    proc = self._run_health(source, code, wait=True)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertIn("HEALTH_OK", proc.stdout)
            for code in ("000", "301", "302", "303", "404", "500", "503"):
                with self.subTest(source=source_name, code=code):
                    proc = self._run_health(source, code, wait=False)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertIn("HEALTH_BAD", proc.stdout)
            self.assertIn("/opac/opac-main.pl", source)
            self.assertIn("--proto '=http' --proto-redir '=http'", source)
            self.assertIn("--max-time 5", source)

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
            second = self.run_bash(
                script.replace("dbpass1", "OTHERPASS").replace(
                    "KOHA_DB_PASS=dbpass1", "KOHA_DB_PASS=OTHERPASS"
                )
            )
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(env_file.read_text(encoding="utf-8"), content)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_runtime_binaries_checked(self) -> None:
        self.assertIn("command -v perl", self.installer)
        self.assertIn("command -v starman", self.installer)


    def test_database_upgrade_and_template_rendering_repair(self) -> None:
        for text in (self.ct, self.installer):
            self.assertIn('[[ "$code" == "200" ]]', text)
        self.assertIn("/usr/local/bin/koha upgrade-db", self.ct)
        self.assertIn("needs_update.pl", self.installer)
        self.assertIn("updatedatabase.pl", self.installer)
        self.assertIn("mysqldump", self.installer)
        self.assertIn("database restored from %s", self.installer)
        self.assertIn("koha_repair_koha_conf", self.installer)
        self.assertIn("/usr/share/koha/intranet/cgi-bin|${KOHA_SRC}", self.installer)
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index("koha upgrade-db"),
            update.index("systemctl restart koha"),
        )

if __name__ == "__main__":
    unittest.main()
