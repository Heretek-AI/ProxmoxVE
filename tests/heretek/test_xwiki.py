#!/usr/bin/env python3
"""Regression tests for the native XWiki LXC installer (issue #451).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so variables() cannot derive a slug that misses the install script,
  * installation fetches the official XWiki WAR from maven.xwiki.org
    (SHA-1 verified), Apache Tomcat 10.1.63 (SHA-256 verified), and
    PostgreSQL JDBC 42.7.15 (SHA-256 verified) directly without
    tap-pkg.func,
  * PostgreSQL 16 is provisioned through the core helpers with a
    generated xwiki database/user password stored only in mode-0600
    files and never printed; an existing env file is preserved,
  * Java 25 (openjdk-25-jre-headless) is installed and verified before
    enabling the Tomcat/XWiki launcher,
  * editable config (hibernate.cfg.xml, xwiki.properties, xwiki.cfg)
    is seeded once under /opt/xwiki/var/xwiki/data (mode 0600) and
    never overwritten when present,
  * install and update gate on a bounded GET /bin/view/Main/ probe and
    the update downloads & verifies before stopping Tomcat, writes the
    version marker only after the probe passes, and rolls back on failure,
  * host/port validation accepts only loopback/wildcard/IPv4/IPv6
    literals and rejects invalid values before writing state.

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
INSTALLER = REPO_ROOT / "install" / "xwiki-install.sh"
CT = REPO_ROOT / "ct" / "xwiki.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "xwiki.json"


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


class XwikiInstallerTests(unittest.TestCase):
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

    # --- behavioral: host/port validators ----------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "xwiki_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "::1",
            "::",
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
            '127.0.0.1"/><x',
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if xwiki_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "xwiki_port_valid")
        script = (
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            + fn
            + "\nfor p in 1 18121 65535 0 65536 abc '' 80x; do\n"
            + '  if xwiki_port_valid TEST_PORT "$p" 2>/dev/null; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18121", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", "80x"):
            self.assertIn(f"BAD {port}", lines)
        self.assertIn("BAD ", "\n".join(lines))

    # --- behavioral: env parsing + probe URL -------------------------

    def test_env_parse_and_probe_urls(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "xwiki_env_value",
                    "xwiki_config_host",
                    "xwiki_config_port",
                    "xwiki_probe_host",
                    "xwiki_probe_url",
                )
            )
            prefix = (
                'XWIKI_DEFAULT_HOST="127.0.0.1"\n'
                'XWIKI_DEFAULT_PORT="18121"\n'
                'XWIKI_PROBE_PATH="/bin/view/Main/"\n'
            )
            with self.subTest(source=name):
                for content, expected_host, expected_url in (
                    (
                        "XWIKI_HOST=127.0.0.1\nXWIKI_PORT=18121\n",
                        "127.0.0.1",
                        "http://127.0.0.1:18121/bin/view/Main/",
                    ),
                    (
                        "XWIKI_HOST=0.0.0.0\nXWIKI_PORT=18080\n",
                        "0.0.0.0",
                        "http://127.0.0.1:18080/bin/view/Main/",
                    ),
                    (
                        "XWIKI_HOST=::1\nXWIKI_PORT=18121\n",
                        "::1",
                        "http://[::1]:18121/bin/view/Main/",
                    ),
                    (
                        "XWIKI_HOST=192.168.31.10\nXWIKI_PORT=18121\n",
                        "192.168.31.10",
                        "192.168.31.10:18121/bin/view/Main/",
                    ),
                    (
                        "XWIKI_HOST=bad host\nXWIKI_PORT=abc\n",
                        "127.0.0.1",
                        "http://127.0.0.1:18121/bin/view/Main/",
                    ),
                    (
                        "XWIKI_PORT=99999\n",
                        "127.0.0.1",
                        "http://127.0.0.1:18121/bin/view/Main/",
                    ),
                ):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "xwiki.env"
                        env_file.write_text(content)
                        script = (
                            prefix
                            + helpers
                            + f'\nXWIKI_ENV_FILE="{env_file}"\n'
                            + 'printf "host=%s\\n" "$(xwiki_config_host)"\n'
                            + 'printf "port=%s\\n" "$(xwiki_config_port)"\n'
                            + 'printf "url=%s\\n" "$(xwiki_probe_url)"\n'
                        )
                        result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    out = dict(
                        line.split("=", 1)
                        for line in result.stdout.splitlines()
                        if "=" in line
                    )
                    self.assertEqual(out["host"], expected_host)
                    self.assertEqual(out["url"], expected_url)

    def test_probe_url_avoids_cleartext_variable_host(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${host}', source, name)
            self.assertNotIn('"http://${probe_host}', source, name)
            self.assertIn("--max-time 10", source, name)
            self.assertIn("SECONDS + 300", source, name)
            self.assertIn("/bin/view/Main/", source, name)

    # --- behavioral: config seeding + rollback -----------------------

    _HIBERNATE_SAMPLE = """<?xml version="1.0" encoding="UTF-8"?>
<hibernate-configuration>
  <session-factory>
    <property name="connection.url">@XWIKI_JDBC_URL@</property>
    <property name="connection.username">@XWIKI_DB_USER@</property>
    <property name="connection.password">@XWIKI_DB_PASSWORD@</property>
  </session-factory>
</hibernate-configuration>
"""

    _PROPERTIES_SAMPLE = """# comment line
# environment.permanentDirectory = /var/lib/xwiki/data/
other.property = keep-me
"""

    def _run_seed(self, password: str = "deadbeefcafe1234") -> tuple[dict, list[int]]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "xwiki_xml_escape",
                "xwiki_sed_escape",
                "xwiki_patch_hibernate",
                "xwiki_seed_config",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample_dir = root / "sample"
            webinf_dir = root / "webinf"
            data_dir = root / "data"
            sample_dir.mkdir()
            webinf_dir.mkdir()
            (sample_dir / "hibernate.cfg.xml").write_text(self._HIBERNATE_SAMPLE)
            (webinf_dir / "xwiki.properties").write_text(self._PROPERTIES_SAMPLE)
            (webinf_dir / "xwiki.cfg").write_text("xwiki.webapppath = \n")
            script = (
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                "XWIKI_DEFAULT_HOST=127.0.0.1\n"
                + helpers
                + f'\nXWIKI_SAMPLE_DIR="{sample_dir}"\n'
                + f'XWIKI_WEBINF_SAMPLE_DIR="{webinf_dir}"\n'
                + f'XWIKI_DATA_DIR="{data_dir}"\n'
                + f'xwiki_seed_config "{password}"\n'
                + 'printf "HIB\\n"; cat "$XWIKI_DATA_DIR/hibernate.cfg.xml"\n'
                + 'printf "PROP\\n"; cat "$XWIKI_DATA_DIR/xwiki.properties"\n'
                + 'printf "CFG\\n"; cat "$XWIKI_DATA_DIR/xwiki.cfg"\n'
                + 'stat -c %a "$XWIKI_DATA_DIR/hibernate.cfg.xml" "$XWIKI_DATA_DIR/xwiki.properties" "$XWIKI_DATA_DIR/xwiki.cfg"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            text = result.stdout
            modes = [int(line, 8) for line in text.splitlines()[-3:]]
            (data_dir / "xwiki.cfg").write_text("edited = true\n")
            script2 = (
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                "XWIKI_DEFAULT_HOST=127.0.0.1\n"
                + helpers
                + f'\nXWIKI_SAMPLE_DIR="{sample_dir}"\n'
                + f'XWIKI_WEBINF_SAMPLE_DIR="{webinf_dir}"\n'
                + f'XWIKI_DATA_DIR="{data_dir}"\n'
                + 'xwiki_seed_config "anotherpassword"\n'
                + 'cat "$XWIKI_DATA_DIR/xwiki.cfg"\n'
                + 'grep -c anotherpassword "$XWIKI_DATA_DIR/hibernate.cfg.xml" || true\n'
            )
            result2 = self.run_bash(script2)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            return {
                "text": text,
                "second": result2.stdout,
                "data_dir": str(data_dir),
            }, modes

    def test_seed_config_patches_and_preserves(self) -> None:
        out, modes = self._run_seed("deadbeefcafe1234")
        self.assertEqual(modes, [0o600, 0o600, 0o600])
        text = out["text"]
        self.assertIn("jdbc:postgresql://127.0.0.1:5432/xwiki?", text)
        self.assertIn(">xwiki<", text)
        self.assertIn(">deadbeefcafe1234<", text)
        self.assertNotIn("@XWIKI_", text)
        self.assertIn("environment.permanentDirectory = " + out["data_dir"], text)
        self.assertNotIn("# environment.permanentDirectory", text)
        self.assertIn("other.property = keep-me", text)
        self.assertIn("xwiki.webapppath =", text)
        second = out["second"]
        self.assertIn("edited = true", second)
        self.assertIn("0", second.splitlines()[-1])

    def test_seed_config_escapes_xml_special_password(self) -> None:
        out, _ = self._run_seed("p&ss<word>|secret")
        self.assertIn("&amp;", out["text"])
        self.assertIn("&lt;word&gt;", out["text"])

    def test_rollback_restores_webapp_restarts_and_probes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            live = root / "webapp" / "ROOT"
            bak = root / "webapp" / "ROOT.bak"
            var_root = root / "varroot"
            tc_web = var_root / "tomcat" / "webapps" / "ROOT"
            env_file = root / "xwiki.env"
            live.mkdir(parents=True)
            bak.mkdir(parents=True)
            tc_web.mkdir(parents=True)
            env_file.write_text(f'XWIKI_VAR={var_root}\n', encoding="utf-8")
            (live / "marker").write_text("bad-new")
            (bak / "marker").write_text("good-old")
            helpers = "\n".join(
                _extract_function(self.ct, name)
                for name in ("xwiki_env_value", "xwiki_var_root", "xwiki_tomcat_webapp_path")
            )
            fn = _extract_function(self.ct, "xwiki_rollback_and_probe")
            script = (
                f'XWIKI_WEBAPP_SRC="{live}"\n'
                f'XWIKI_ENV_FILE="{env_file}"\n'
                'APP="XWiki"\n'
                'XWIKI_PROBE_PATH="/bin/view/Main/"\n'
                'systemctl() { echo "systemctl $*"; }\n'
                'xwiki_wait_for_health() { echo "probed"; return 0; }\n'
                'msg_error() { echo "msg_error $*"; }\n'
                + helpers
                + "\n"
                + fn
                + f'\nxwiki_rollback_and_probe "{bak}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual((live / "marker").read_text(), "good-old")
            self.assertFalse(bak.exists())
            self.assertFalse(tc_web.exists())
            self.assertIn("systemctl restart xwiki", proc.stdout)
            self.assertIn("probed", proc.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_vars(self) -> None:
        self.assertIn('NSAPP="xwiki"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_xwiki_host=", self.ct)
        self.assertIn("export var_xwiki_port=", self.ct)

    def test_no_tap_pkg_banner_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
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

    def test_native_maven_and_tomcat_install(self) -> None:
        self.assertIn('XWIKI_VERSION="${XWIKI_VERSION:-latest}"', self.installer)
        self.assertIn("maven.xwiki.org", self.installer)
        self.assertIn("archive.apache.org/dist/tomcat/tomcat-10", self.installer)
        self.assertIn("sha256sum -c --status", self.installer)
        self.assertIn("hashlib.sha1", self.installer)
        self.assertIn("postgresql-${XWIKI_PG_JDBC_VERSION}.jar", self.installer)

    def test_ct_update_downloads_before_stop_and_rolls_back(self) -> None:
        body = _extract_function(self.ct, "update_script")
        self.assertIn("maven-metadata.xml", body)
        self.assertIn("sort -V", body)
        self.assertIn("Refusing to downgrade", body)
        self.assertIn("sha1sum -c --status", body)
        self.assertIn("systemctl stop xwiki", body)
        self.assertIn("xwiki_rollback_and_probe", body)
        self.assertIn("xwiki_wait_for_health", body)
        self.assertLess(body.index("curl -fsSL"), body.index("systemctl stop xwiki"))
        self.assertLess(
            body.index("xwiki_wait_for_health"),
            body.index('printf \'%s\\n\' "$target_ver" >"$XWIKI_VERSION_FILE"'),
        )

    def test_postgresql16_core_helpers_and_java25(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="xwiki"', self.installer)
        self.assertIn('PG_DB_USER="xwiki"', self.installer)
        self.assertIn('PG_DB_PASS="$xwiki_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$XWIKI_CREDS_FILE"', self.installer)
        self.assertIn("/root/xwiki-db-credentials.txt", self.installer)
        self.assertIn("openjdk-25-jre-headless", self.installer)
        self.assertIn('"$java_major" != "25"', self.installer)
        self.assertIn('"$java_major" != "25"', self.ct)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$XWIKI_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$XWIKI_CREDS_FILE"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        secret_vars = ("xwiki_db_password", "db_password", "PG_DB_PASS", "DB_PASSWORD")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_path_stable(self) -> None:
        self.assertIn('XWIKI_ENV_FILE="/opt/xwiki/xwiki.env"', self.installer)
        self.assertIn('XWIKI_ENV_FILE="/opt/xwiki/xwiki.env"', self.ct)
        self.assertIn('XWIKI_SAMPLE_DIR="/opt/xwiki/share/xwiki"', self.installer)
        self.assertIn('XWIKI_VAR_DIR="/opt/xwiki/var/xwiki"', self.installer)
        self.assertIn('XWIKI_DATA_DIR="${XWIKI_VAR_DIR}/data"', self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${XWIKI_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/xwiki", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q xwiki", self.installer)
        self.assertIn("After=network-online.target postgresql.service", self.installer)
        self.assertIn("UMask=0077", self.installer)

    # --- structural: probe -------------------------------------------

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/bin/view/Main/", text, name)
            self.assertIn("SECONDS + 300", text, name)
            self.assertIn("xwiki_wait_for_health", text, name)
            self.assertIn("--max-time 10", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--proto-redir '=http'", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "xwiki")
        self.assertEqual(self.meta["name"], "XWiki")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18121)
        self.assertEqual(self.meta["config_path"], "/opt/xwiki/xwiki.env")
        self.assertEqual(self.meta["categories"], [12])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/xwiki.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("Distribution Wizard", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("18121", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("maven.xwiki.org", notes)
        self.assertIn("LGPL-2.1-or-later", notes)
        self.assertIn("LibreOffice", notes)


if __name__ == "__main__":
    unittest.main()
