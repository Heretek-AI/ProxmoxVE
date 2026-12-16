#!/usr/bin/env python3
"""Regression tests for the SteVe LXC installer (issue #353).

SteVe is a source-only, database-coupled build: a Homebrew-tap formula
was assessed and rejected as a blocker (homebrew-tap PR 238,
docs/steve-assessment.md) because Flyway migrations and jOOQ codegen
run during the Maven generate-sources phase against a live database and
the resulting WAR contains no migration SQL or Flyway runtime. This
installer therefore implements the assessment's ProxmoxVE alternative:
upstream's own Docker Compose layout (MariaDB 10.11.16 + eclipse-temurin
25-jdk, both pinned by tag and digest) inside an unprivileged LXC,
building the pinned steve-3.15.0 source tree against the live database.

Covers:
  * ct header/NSAPP/slug, resource defaults, exported ALL_CAPS overrides
    and exported variables, and updater hand-off;
  * host/port validation, env parsing, and application-docker.properties
    patching (behavioral extraction + bash execution);
  * pinned source tarball sha256, pinned base image digests, no
    published MariaDB port, healthcheck and named volume;
  * secret-file generation/preservation, mode 0600, never printed;
  * updater ordering (download/patch before stop), pin rewrite, snapshot,
    previous-source retention, bounded sign-in probe and rollback;
  * catalog metadata and E2E waiver fields, plus syntax checks.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "steve-install.sh"
CT = REPO_ROOT / "ct" / "steve.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "steve.json"
WAIVERS = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"

PROPERTIES_FIXTURE = """\
# Just to be backwards compatible with previous versions.
context.path = steve

db.ip = mariadb
db.port = 3306
db.schema = stevedb
db.user = steve
db.password = changeme

auth.user = admin
auth.password = 1234

webapi.key = STEVE-API-KEY
webapi.value =

server.host = 0.0.0.0
http.enabled = true
http.port = 8180
https.enabled = false
https.port = 8443
"""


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


def _heredoc_body(text: str, opener: str, delimiter: str) -> str:
    match = re.search(
        re.escape(opener) + r"\n(.*?)\n" + re.escape(delimiter) + r"\n",
        text,
        flags=re.DOTALL,
    )
    if match is None:
        raise AssertionError(f"heredoc {delimiter} not found after {opener!r}")
    return match.group(1)


class SteveInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))
        cls.updater = _heredoc_body(
            cls.install,
            "cat <<'SUPDATE' >/usr/local/bin/steve-update",
            "SUPDATE",
        )
        cls.entrypoint = _heredoc_body(
            cls.install,
            "cat <<'PEOF' >\"${STEVE_ENTRYPOINT_FILE}\"",
            "PEOF",
        )
        cls.compose = _heredoc_body(
            cls.install,
            "cat <<'CEOF' >\"${STEVE_COMPOSE_FILE}\"",
            "CEOF",
        )

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
        )

    # --- behavioral: host / port validation ---------------------------

    def test_ipv4_host_and_port_validation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.install, name)
            for name in ("steve_is_ipv4", "steve_validate_host", "steve_validate_port")
        )
        script = (
            helpers
            + "\n"
            + 'for h in 127.0.0.1 0.0.0.0 192.168.31.10 10.0.0.256 example.com "host name" 1.2.3 "1.2.3.4.5" ""; do\n'
            + '  if steve_validate_host TEST "$h" 2>/dev/null; then echo "HOST_OK $h"; else echo "HOST_BAD $h"; fi\n'
            + "done\n"
            + 'for p in 18150 1 65535 0 65536 99999 abc "18 150" ""; do\n'
            + '  if steve_validate_port TEST "$p" 2>/dev/null; then echo "PORT_OK $p"; else echo "PORT_BAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(0, proc.returncode, proc.stderr)
        out = proc.stdout.splitlines()
        for host in ("127.0.0.1", "0.0.0.0", "192.168.31.10"):
            self.assertIn(f"HOST_OK {host}", out)
        for host in (
            "10.0.0.256",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "",
        ):
            self.assertIn(f"HOST_BAD {host}", out)
        for port in ("18150", "1", "65535"):
            self.assertIn(f"PORT_OK {port}", out)
        for port in ("0", "65536", "99999", "abc", "18 150", ""):
            self.assertIn(f"PORT_BAD {port}", out)

    # --- behavioral: env parsing and probe host -----------------------

    def test_env_parsing_and_probe_host(self) -> None:
        helpers = "\n".join(
            _extract_function(self.install, name)
            for name in (
                "steve_env_value",
                "steve_publish_host",
                "steve_publish_port",
                "steve_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / ".env"
            env_file.write_text(
                "STEVE_VERSION=3.15.0\n"
                "STEVE_PUBLISH=0.0.0.0:18150\n"
                "STEVE_DB_PASSWORD=" + "a" * 64 + "\n",
                encoding="utf-8",
            )
            script = (
                helpers
                + f'\nSTEVE_ENV_FILE="{env_file}"\n'
                + 'printf "version=%s\\n" "$(steve_env_value STEVE_VERSION)"\n'
                + 'printf "host=%s\\n" "$(steve_publish_host)"\n'
                + 'printf "port=%s\\n" "$(steve_publish_port)"\n'
                + 'printf "probe=%s\\n" "$(steve_probe_host "$(steve_publish_host)")"\n'
                + 'printf "probe_lan=%s\\n" "$(steve_probe_host 192.168.31.10)"\n'
            )
            proc = self.run_bash(script)
        self.assertEqual(0, proc.returncode, proc.stderr)
        self.assertIn("version=3.15.0", proc.stdout)
        self.assertIn("host=0.0.0.0", proc.stdout)
        self.assertIn("port=18150", proc.stdout)
        self.assertIn("probe=127.0.0.1", proc.stdout)
        self.assertIn("probe_lan=192.168.31.10", proc.stdout)

    # --- behavioral: application-docker.properties patch --------------

    def _run_patch(
        self, fn: str, func_name: str = "steve_patch_properties"
    ) -> tuple[int, str, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / "app"
            props = (
                app_dir / "src" / "main" / "resources" / "application-docker.properties"
            )
            props.parent.mkdir(parents=True)
            props.write_text(PROPERTIES_FIXTURE, encoding="utf-8")
            script = fn + f'\n{func_name} "$1" onlinepassword adminpassword\n'
            proc = subprocess.run(
                ["bash", "-c", script, "bash", str(app_dir)],
                capture_output=True,
                text=True,
                timeout=60,
            )
            content = props.read_text(encoding="utf-8")
            mode = stat.S_IMODE(props.stat().st_mode)
        return proc.returncode, content, f"{mode:o}", proc.stderr

    def test_install_patch_properties(self) -> None:
        fn = _extract_function(self.install, "steve_patch_properties")
        rc, content, mode, stderr = self._run_patch(fn)
        self.assertEqual(0, rc, stderr)
        self.assertEqual("600", mode)
        self.assertIn("db.ip = db", content)
        self.assertIn("db.port = 3306", content)
        self.assertIn("db.schema = stevedb", content)
        self.assertIn("db.user = steve", content)
        self.assertIn("db.password = onlinepassword", content)
        self.assertIn("auth.user = admin", content)
        self.assertIn("auth.password = adminpassword", content)
        self.assertIn("server.host = 0.0.0.0", content)
        self.assertIn("http.port = 8180", content)
        self.assertNotIn("changeme", content)
        self.assertNotIn("auth.password = 1234", content)
        self.assertIn("webapi.value =", content)

    def test_install_patch_properties_fails_closed_on_missing_key(self) -> None:
        fn = _extract_function(self.install, "steve_patch_properties")
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / "app"
            props = (
                app_dir / "src" / "main" / "resources" / "application-docker.properties"
            )
            props.parent.mkdir(parents=True)
            broken = PROPERTIES_FIXTURE.replace("db.password = changeme\n", "")
            props.write_text(broken, encoding="utf-8")
            script = fn + '\nsteve_patch_properties "$1" onlinepassword adminpassword\n'
            proc = subprocess.run(
                ["bash", "-c", script, "bash", str(app_dir)],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertNotEqual(0, proc.returncode)
            self.assertIn("db.password", proc.stderr)
            self.assertEqual(broken, props.read_text(encoding="utf-8"))

    def test_updater_patch_properties_matches(self) -> None:
        fn = _extract_function(self.updater, "patch_properties")
        rc, content, mode, stderr = self._run_patch(fn, "patch_properties")
        self.assertEqual(0, rc, stderr)
        self.assertEqual("600", mode)
        self.assertIn("db.password = onlinepassword", content)
        self.assertIn("auth.password = adminpassword", content)
        self.assertNotIn("changeme", content)

    def test_updater_env_set_preserves_mode_and_only_changes_key(self) -> None:
        fn = _extract_function(self.updater, "env_set")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / ".env"
            env_file.write_text(
                "STEVE_VERSION=3.14.0\nSTEVE_DB_PASSWORD=" + "b" * 64 + "\n",
                encoding="utf-8",
            )
            env_file.chmod(0o600)
            script = (
                fn + f'\nENV_FILE="{env_file}"\n' + "env_set STEVE_VERSION 3.15.0\n"
            )
            proc = self.run_bash(script)
            content = env_file.read_text(encoding="utf-8")
            mode = stat.S_IMODE(env_file.stat().st_mode)
        self.assertEqual(0, proc.returncode, proc.stderr)
        self.assertEqual("600", f"{mode:o}")
        self.assertIn("STEVE_VERSION=3.15.0", content)
        self.assertIn("STEVE_DB_PASSWORD=" + "b" * 64, content)

    # --- ct and installer contracts -----------------------------------

    def test_ct_first_three_lines_and_slug(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(
            ztnet.splitlines()[:3],
            self.ct.splitlines()[:3],
            "ct/steve.sh first three lines must match ct/ztnet.sh",
        )
        self.assertIn('APP="SteVe"', self.ct)
        self.assertIn('NSAPP="steve"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(self.ct.index("\nvariables\n"), self.ct.index('NSAPP="steve"'))
        self.assertIn("export VAR_STEVE_VERSION=", self.ct)
        self.assertIn("export VAR_STEVE_HOST=", self.ct)
        self.assertIn("export VAR_STEVE_PORT=", self.ct)
        self.assertNotIn("export var_steve_", self.ct)
        self.assertIn(
            '/usr/local/bin/steve-update "${VAR_STEVE_VERSION:-latest}"', self.ct
        )

    def test_install_guest_contract_and_header(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertLess(
            self.install.index("COMMUNITY_SCRIPTS_URL="),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for call in (
            "color\n",
            "verb_ip6\n",
            "catch_errors\n",
            "setting_up_container\n",
            "network_check\n",
            "update_os\n",
        ):
            self.assertIn(call, self.install)
        self.assertNotIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', CT.read_text())
        self.assertNotIn("source <(curl", self.install)
        self.assertIn("setup_docker", self.install)
        self.assertEqual(1, self.install.count("\nsetup_docker\n"))

    def test_tap_blocker_is_documented_and_no_tap_pkg_install(self) -> None:
        self.assertIn("homebrew-tap PR 238", self.install)
        self.assertIn("docs/steve-assessment.md", self.install)
        self.assertIn("Docker Compose", self.install)
        self.assertNotIn("tap_pkg_install", self.install)
        self.assertNotIn("TAP_RELEASE_BASE", self.install)

    def test_pinned_source_and_image_digests(self) -> None:
        self.assertIn('STEVE_VERSION="3.15.0"', self.install)
        self.assertIn(
            "40b8f20c2d2f3b42e81ee8b8202b6f1faa705f43799f24ef607ea9c743b82fed",
            self.install,
        )
        self.assertIn(
            "eclipse-temurin:25-jdk@sha256:"
            "a3004be8af9de358fb952d3535a3c3475d16d32430b9dff29f91a6fb8f9c8677",
            self.install,
        )
        self.assertIn(
            "mariadb:10.11.16@sha256:"
            "8a99982dced50264560fd8ada91aa34c276636bc02713f01f252c540930f9915",
            self.install,
        )
        self.assertIn(
            "https://github.com/steve-community/steve/archive/refs/tags/steve-",
            self.install,
        )
        self.assertIn("sha256sum ", self.install)
        self.assertIn("INSTALL_TARBALL_SHA256", self.install)
        # Every compose image line must carry a literal digest pin.
        image_lines = [
            line.strip()
            for line in self.compose.splitlines()
            if line.lstrip().startswith("image:")
        ]
        self.assertEqual(2, len(image_lines), image_lines)
        for line in image_lines:
            self.assertRegex(line, r"@sha256:[0-9a-f]{64}$")

    def test_compose_topology_and_port(self) -> None:
        self.assertIn('      - "${STEVE_PUBLISH:-0.0.0.0:18150}:8180"', self.compose)
        self.assertIn('MYSQL_DATABASE: "stevedb"', self.compose)
        self.assertIn('MYSQL_USER: "steve"', self.compose)
        self.assertIn("${STEVE_DB_PASSWORD:?is required", self.compose)
        self.assertIn("--default-time-zone=+00:00", self.compose)
        self.assertIn("healthcheck.sh", self.compose)
        self.assertIn("condition: service_healthy", self.compose)
        self.assertIn("db-data:/var/lib/mysql", self.compose)
        self.assertIn("maven-repo:/root/.m2", self.compose)
        self.assertIn("./app:/code", self.compose)
        self.assertIn(
            "./steve-entrypoint.sh:/usr/local/bin/steve-entrypoint.sh:ro", self.compose
        )
        self.assertNotIn("3306:", self.compose)
        self.assertNotIn("changeme", self.compose)
        self.assertNotIn("1234", self.compose)

    def test_install_defaults_and_validation(self) -> None:
        self.assertIn('STEVE_DEFAULT_HOST="0.0.0.0"', self.install)
        self.assertIn('STEVE_DEFAULT_PORT="18150"', self.install)
        self.assertIn('STEVE_CONTAINER_PORT="8180"', self.install)
        self.assertIn("steve_validate_host VAR_STEVE_HOST", self.install)
        self.assertIn("steve_validate_port VAR_STEVE_PORT", self.install)
        self.assertIn("STEVE_REQUESTED_PUBLISH", self.install)
        self.assertIn("Invalid VAR_STEVE_VERSION", self.install)

    def test_secret_generation_preservation_and_permissions(self) -> None:
        self.assertIn("openssl rand -hex 32", self.install)
        self.assertIn("umask 077", self.install)
        self.assertIn('chmod 0600 "${STEVE_ENV_FILE}"', self.install)
        self.assertIn('chmod 0600 "${STEVE_CREDS_FILE}"', self.install)
        self.assertIn('if [[ -e "${STEVE_ENV_FILE}" ]]; then', self.install)
        self.assertIn(
            "Existing ${STEVE_ENV_FILE} preserved; secrets and version pins not regenerated",
            self.install,
        )
        self.assertIn("refusing to overwrite or regenerate it", self.install)
        self.assertIn('if [[ ! -e "${STEVE_CREDS_FILE}" ]]; then', self.install)
        # Generated secrets must never be echoed or printed.
        for line in self.install.splitlines():
            if re.search(r"\b(echo|printf)\b", line) and re.search(
                r"steve_(db|admin)_password|db_password|admin_password", line
            ):
                self.fail(f"secret printed in installer line: {line!r}")
        self.assertNotIn("echo ${steve_db_password", self.install)
        self.assertNotIn("echo ${steve_admin_password", self.install)

    def test_entrypoint_build_cache_and_no_defaults(self) -> None:
        self.assertIn("build_id=", self.entrypoint)
        self.assertIn("target/.steve-build-id", self.entrypoint)
        self.assertIn(
            "/bin/sh ./mvnw -B -Dmaven.javadoc.skip=true clean package -Pdocker,mariadb",
            self.entrypoint,
        )
        self.assertIn(
            "exec java -XX:MaxRAMPercentage=85 -jar target/steve.war", self.entrypoint
        )
        self.assertNotIn("changeme", self.entrypoint)
        self.assertNotIn("1234", self.entrypoint)

    def test_updater_structure_and_order(self) -> None:
        u = self.updater
        self.assertIn('exec 9>"/var/lock/steve-update.lock"', u)
        self.assertIn("flock -n 9", u)
        self.assertIn("releases/latest", u)
        self.assertIn("^steve-[0-9]+\\.[0-9]+\\.[0-9]+$", u)
        self.assertIn("refusing to downgrade", u)
        self.assertIn("sort -V", u)
        self.assertIn("compose pull", u)
        self.assertIn('cp -a "${ENV_FILE}" "${backup_dir}/.env"', u)
        self.assertIn('cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"', u)
        self.assertIn(
            'cp -a "${ENTRYPOINT_FILE}" "${backup_dir}/steve-entrypoint.sh"', u
        )
        self.assertIn('mv "${APP_DIR}" "${PREVIOUS_APP_DIR}"', u)
        self.assertIn('env_set STEVE_VERSION "${version}"', u)
        self.assertIn('env_set STEVE_TARBALL_SHA256 "${new_sha}"', u)
        self.assertIn("systemctl stop steve", u)
        self.assertIn("systemctl restart steve", u)
        self.assertIn("wait_for_health", u)
        self.assertIn("rollback()", u)
        self.assertIn("trap ", u)
        # Ordering: download/extract and patch happen before the first stop.
        stop = u.index("systemctl stop steve")
        self.assertLess(u.index("curl -fsSL"), stop)
        self.assertLess(u.index("tar -xzf"), stop)
        self.assertLess(u.index("patch_properties "), stop)
        self.assertLess(u.index("compose pull"), stop)
        # Secret values are never printed by the updater.
        for line in u.splitlines():
            stripped = line.strip()
            if stripped.startswith("#"):
                continue
            if (
                re.search(r"\b(echo|printf)\b", stripped)
                and re.search(r"(db_password|admin_password)\b", stripped)
                and "never printed" not in stripped
            ):
                # env_get/printf helpers that return values are not prints;
                # allow only the env_get value pipeline.
                if "printf '%s'" not in stripped:
                    self.fail(f"secret printed in updater line: {line!r}")
        self.assertNotIn("db.password = changeme", u)
        self.assertNotIn("auth.password = 1234", u)

    def test_updater_probe_and_fail_closed_checks(self) -> None:
        u = self.updater
        self.assertIn("/steve/manager/signin", u)
        self.assertIn("--proto '=http'", u)
        self.assertIn("--connect-timeout 2 --max-time 5", u)
        self.assertIn('"${code}" == "200"', u)
        self.assertIn("SECONDS + 1200", u)
        self.assertIn("refusing to update blind", u)
        self.assertIn("cannot create update staging directory", u)
        self.assertIn("failed to download", u)
        self.assertIn("failed to extract", u)
        self.assertIn("rolling SteVe source and pins back", u)
        self.assertIn("steve_db-data volume was preserved", u)
        self.assertIn("restore the volume from your own pre-update backup", u)
        self.assertIn("cleanup_stage", u)

    def test_install_probe_bounded_and_health_path(self) -> None:
        self.assertIn("steve_wait_for_health()", self.install)
        self.assertIn("http://${probe_host}:${port}/steve/manager/signin", self.install)
        self.assertIn("--proto '=http' --connect-timeout 2 --max-time 5", self.install)
        self.assertIn("SECONDS + 1200", self.install)
        self.assertIn('"${code}" == "200"', self.install)

    # --- catalog metadata / waiver ------------------------------------

    def test_catalog_metadata(self) -> None:
        m = self.meta
        self.assertEqual("SteVe", m["name"])
        self.assertEqual("steve", m["slug"])
        self.assertEqual("ct", m["type"])
        self.assertIs(True, m["updateable"])
        self.assertIs(False, m["privileged"])
        self.assertEqual(18150, m["interface_port"])
        self.assertEqual("2026-12-16", m["date_created"])
        self.assertEqual("/opt/steve/.env", m["config_path"])
        self.assertEqual("https://github.com/steve-community/steve", m["documentation"])
        self.assertIsNone(m["logo"])
        method = m["install_methods"][0]
        self.assertEqual("default", method["type"])
        self.assertEqual("ct/steve.sh", method["script"])
        self.assertEqual(
            {"cpu": 2, "ram": 4096, "hdd": 16, "os": "Debian", "version": "13"},
            method["resources"],
        )
        self.assertEqual({"username": None, "password": None}, m["default_credentials"])
        notes = "\n".join(n["text"] for n in m["notes"])
        for needle in (
            "homebrew-tap PR 238",
            "Flyway",
            "MariaDB",
            "18150",
            "VAR_STEVE_HOST",
            "/steve/manager",
            "/steve/services/CentralSystemService",
            "/steve/websocket/CentralSystemService",
            "steve_db-data",
            "steve-update",
            "GPL-3.0",
            "E2E waiver",
        ):
            self.assertIn(needle, notes)
        self.assertIn("Homebrew-tap formula", m["description"])
        self.assertIn("rejected as a blocker", m["description"])

    def test_e2e_waiver_registry_matches_catalog_note(self) -> None:
        registry = json.loads(WAIVERS.read_text(encoding="utf-8"))
        entries = {w["app"]: w for w in registry["waivers"]}
        self.assertIn("steve", entries)
        entry = entries["steve"]
        waiver_notes = [
            n["text"] for n in self.meta["notes"] if "E2E waiver" in n["text"]
        ]
        self.assertEqual(1, len(waiver_notes))
        self.assertEqual(waiver_notes[0], entry["waiver_note"])
        self.assertEqual("ct/steve.sh", entry["script"])
        self.assertEqual("ct", entry["type"])
        self.assertEqual("docker-nesting", entry["reason_class"])

    # --- syntax -------------------------------------------------------

    def test_syntax_and_extracted_scripts(self) -> None:
        for path in (CT, INSTALL):
            proc = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(0, proc.returncode, f"{path}: {proc.stderr}")
        for name, body in (
            ("steve-update", self.updater),
            ("steve-entrypoint.sh", self.entrypoint),
        ):
            with tempfile.TemporaryDirectory() as tmp:
                script = Path(tmp) / name
                script.write_text(body + "\n", encoding="utf-8")
                proc = subprocess.run(
                    ["bash", "-n", str(script)], capture_output=True, text=True
                )
                self.assertEqual(0, proc.returncode, f"{name}: {proc.stderr}")


if __name__ == "__main__":
    unittest.main()
