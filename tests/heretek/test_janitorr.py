#!/usr/bin/env python3
"""Regression tests for the native Janitorr LXC installer (ProxmoxVE issue #411).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation fetches ``Schaka/janitorr`` directly from GitHub,
    builds ``janitorr.jar`` with Gradle ``bootJar`` without tap-pkg.func,
  * Java 25 (Temurin) is provisioned through setup_java and verified
    before the service is enabled,
  * Janitorr binds no socket, so the installer and updater gate on a
    bounded process probe rather than a fake HTTP curl,
  * the editable config lives at the stable path
    ``/opt/janitorr/var/janitorr/application.yml``, is seeded mode 0600
    from the sample with logging and leaving-soon paths rewritten under
    the state tree, and is never overwritten once it exists,
  * the service env file ``/opt/janitorr/janitorr.env`` is mode 0600,
    pins JANITORR_VAR and preserves existing content; no daemon secret
    is generated and nothing secret is printed,
  * update builds in staging before stopping the service, backs up the
    existing jar, probes health, writes the version marker only after
    probe success, and rolls back on failure,
  * catalog metadata is honest (interface_port null, resources match
    the ct defaults, notes cover config, no listening port, dry-run,
    external services, Java, and native update).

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
INSTALLER = REPO_ROOT / "install" / "janitorr-install.sh"
CT = REPO_ROOT / "ct" / "janitorr.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "janitorr.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{")
        or re.match(rf"\s*function\s+{re.escape(name)}\s*\(\)\s*\{{", line)
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class JanitorrInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(
        self, script: str, env: dict | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
            check=False,
        )

    # --- behavioral: Java major + config seeding ---------------------

    def test_java_major_parser(self) -> None:
        fn = _extract_function(self.installer, "janitorr_java_major")
        for version, expected in (
            ('openjdk version "25.0.1" 2026-01-20', "25"),
            ('openjdk version "25.0.5.1" 2026-04-21', "25"),
            ('openjdk version "17.0.2" 2022-01-18', "17"),
            ('java version "21.0.1" 2023-10-17', "21"),
            ("garbage", ""),
        ):
            script = (
                "java() { printf '%s\\n' "
                + repr(version)
                + " >&2; }\n"
                + fn
                + "\njanitorr_java_major\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), expected, version)

    _SAMPLE = """# template
logging:
  file:
    name: "/logs/janitorr.log"
file-system:
  access: true
  leaving-soon-dir: "/data/media/leaving-soon"
  media-server-leaving-soon-dir: "/data/media/leaving-soon"
application:
  dry-run: true
clients:
  sonarr:
    enabled: false
  radarr:
    enabled: false
"""

    def _run_seed(
        self, tmp: Path, sample_text: str | None
    ) -> tuple[subprocess.CompletedProcess, Path]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "janitorr_sed_escape",
                "janitorr_patch_config",
                "janitorr_seed_config",
            )
        )
        var_dir = tmp / "var" / "janitorr"
        config = var_dir / "application.yml"
        sample = tmp / "sample.yml"
        if sample_text is not None:
            sample.write_text(sample_text, encoding="utf-8")
        script = (
            "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
            "msg_info() { printf '%s\\n' \"$*\"; }\n"
            "msg_ok() { printf '%s\\n' \"$*\" >&2; }\n"
            + helpers
            + f'\nJANITORR_VAR_DIR="{var_dir}"\n'
            + f'JANITORR_CONFIG_FILE="{config}"\n'
            + f'JANITORR_SAMPLE_FILE="{sample}"\n'
            + "janitorr_seed_config\n"
        )
        return self.run_bash(script), config

    def test_seed_patches_paths_and_sets_modes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            proc, config = self._run_seed(tmp, self._SAMPLE)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertTrue(config.is_file())
            text = config.read_text(encoding="utf-8")
            self.assertIn(f'name: "{tmp}/var/janitorr/log/janitorr.log"', text)
            self.assertIn(f'leaving-soon-dir: "{tmp}/var/janitorr/leaving-soon"', text)
            self.assertIn(
                f'media-server-leaving-soon-dir: "{tmp}/var/janitorr/leaving-soon"',
                text,
            )
            self.assertNotIn("/logs/janitorr.log", text)
            self.assertNotIn("/data/media/leaving-soon", text)
            self.assertEqual(config.stat().st_mode & 0o777, 0o600)
            var_dir = config.parent
            self.assertEqual(var_dir.stat().st_mode & 0o777, 0o700)
            self.assertTrue((var_dir / "log").is_dir())
            self.assertTrue((var_dir / "leaving-soon").is_dir())

    def test_seed_preserves_existing_config_untouched(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            var_dir = tmp / "var" / "janitorr"
            var_dir.mkdir(parents=True)
            config = var_dir / "application.yml"
            config.write_text("# operator edit\n", encoding="utf-8")
            config.chmod(0o644)
            proc, config = self._run_seed(tmp, self._SAMPLE)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(config.read_text(encoding="utf-8"), "# operator edit\n")
            self.assertEqual(config.stat().st_mode & 0o777, 0o600)
            self.assertIn("preserved", proc.stdout)

    def test_seed_missing_sample_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            proc, config = self._run_seed(Path(td), None)
            self.assertNotEqual(proc.returncode, 0)
            self.assertFalse(config.exists())
            self.assertIn("sample config", proc.stderr)

    def test_path_patch_escapes_special_characters(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            var_dir = tmp / "var&|dir"
            config = tmp / "application.yml"
            sample = tmp / "sample.yml"
            sample.write_text(self._SAMPLE, encoding="utf-8")
            helpers = "\n".join(
                _extract_function(self.installer, name)
                for name in ("janitorr_sed_escape", "janitorr_patch_config")
            )
            script = (
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nJANITORR_VAR_DIR="{var_dir}"\n'
                + f'JANITORR_CONFIG_FILE="{config}"\n'
                + f'JANITORR_SAMPLE_FILE="{sample}"\n'
                + 'cp "$JANITORR_SAMPLE_FILE" "$JANITORR_CONFIG_FILE"\n'
                + "janitorr_patch_config\n"
                + 'cat "$JANITORR_CONFIG_FILE"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn(f'name: "{var_dir}/log/janitorr.log"', proc.stdout)
            self.assertIn(f'leaving-soon-dir: "{var_dir}/leaving-soon"', proc.stdout)

    # --- behavioral: process probe + rollback ------------------------

    def test_process_probe_success_and_failure(self) -> None:
        fn = _extract_function(self.installer, "janitorr_wait_for_running")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_jar = tmp / "janitorr.jar"
            fake_jar.write_text("#!/usr/bin/env bash\nsleep 60\n", encoding="utf-8")
            fake_jar.chmod(0o755)
            child = subprocess.Popen(["bash", str(fake_jar)])
            try:
                config = tmp / "application.yml"
                env_file = tmp / "janitorr.env"
                config.write_text("dry-run: true\n", encoding="utf-8")
                env_file.write_text("JANITORR_VAR=/tmp/x\n", encoding="utf-8")
                script = (
                    "systemctl() {\n"
                    '  if [[ "$1" == "is-active" ]]; then return 0; fi\n'
                    '  if [[ "$1" == "show" ]]; then echo "'
                    + str(child.pid)
                    + '"; return 0; fi\n'
                    "  return 0\n"
                    "}\n"
                    "journalctl() { return 0; }\n"
                    "sleep() { :; }\n"
                    + fn
                    + f'\nJANITORR_CONFIG_FILE="{config}"\n'
                    + f'JANITORR_ENV_FILE="{env_file}"\n'
                    + "janitorr_wait_for_running\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
            finally:
                child.terminate()
                child.wait(timeout=10)

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            config = tmp / "application.yml"
            env_file = tmp / "janitorr.env"
            config.write_text("dry-run: true\n", encoding="utf-8")
            env_file.write_text("JANITORR_VAR=/tmp/x\n", encoding="utf-8")
            script = (
                "systemctl() { return 3; }\n"
                "journalctl() { return 1; }\n"
                "sleep() { SECONDS=99999; }\n"
                + fn
                + f'\nJANITORR_CONFIG_FILE="{config}"\n'
                + f'JANITORR_ENV_FILE="{env_file}"\n'
                + "if janitorr_wait_for_running; then exit 0; else exit 1; fi\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 1, proc.stderr)

    def test_rollback_restores_jar_restarts_and_probes(self) -> None:
        fn = _extract_function(self.ct, "janitorr_rollback_and_probe")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            live = tmp / "janitorr.jar"
            bak = tmp / "janitorr.jar.bak"
            live.write_text("broken-new", encoding="utf-8")
            bak.write_text("good-old", encoding="utf-8")
            script = (
                f'JANITORR_JAR="{live}"\n'
                'APP="Janitorr"\n'
                'systemctl() { echo "systemctl $*"; }\n'
                'janitorr_wait_for_running() { echo "probed"; return 0; }\n'
                'msg_error() { echo "msg_error $*"; }\n'
                + fn
                + f'\njanitorr_rollback_and_probe "{bak}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(live.read_text(encoding="utf-8"), "good-old")
            self.assertFalse(bak.exists())
            self.assertIn("systemctl restart janitorr", proc.stdout)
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
        self.assertIn('APP="Janitorr"', self.ct)
        self.assertIn('NSAPP="janitorr"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(
            self.ct.index("\nvariables\n"), self.ct.index('NSAPP="janitorr"')
        )

    def test_no_tap_pkg_banner_or_local_paths(self) -> None:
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

    def test_no_fake_http_probe_or_scheme_literal(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("http://", text, name)
            self.assertIn("janitorr_wait_for_running", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("janitorr.jar", text, name)
            self.assertIn("Started JanitorrApplicationKt", text, name)

    # --- structural: installer + updater -----------------------------

    def test_native_gradle_build_install(self) -> None:
        self.assertIn('JANITORR_VERSION="${JANITORR_VERSION:-latest}"', self.installer)
        self.assertIn('JANITORR_REPO="Schaka/janitorr"', self.installer)
        self.assertIn("./gradlew bootJar --no-daemon", self.installer)
        self.assertIn("application-template.yml", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )

    def test_java25_provisioned_and_checked(self) -> None:
        self.assertIn('JAVA_VERSION="25" setup_java', self.installer)
        self.assertIn("janitorr_java_major", self.installer)
        self.assertIn("{JANITORR_JAVA:-java}", self.installer)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("requires Java 25 or newer", text, name)

    def test_no_daemon_secret_generation_or_printed_secrets(self) -> None:
        self.assertNotIn("openssl rand", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertIsNone(
                    re.search(
                        r"\$(?:\{)?[A-Za-z0-9_]*(?:API_KEY|api_key|password|PASSWORD|secret|SECRET)",
                        line,
                    ),
                    line,
                )

    def test_config_and_env_stable_paths_modes_and_heredoc(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn('JANITORR_VAR_DIR="/opt/janitorr/var/janitorr"', text, name)
            self.assertIn(
                'JANITORR_CONFIG_FILE="${JANITORR_VAR_DIR}/application.yml"',
                text,
                name,
            )
            self.assertIn('JANITORR_ENV_FILE="/opt/janitorr/janitorr.env"', text, name)
        self.assertIn(
            'JANITORR_SAMPLE_FILE="/opt/janitorr/share/janitorr/application-template.yml"',
            self.installer,
        )
        self.assertIn('chmod 700 "$JANITORR_VAR_DIR"', self.installer)
        self.assertIn('chmod 600 "$JANITORR_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$JANITORR_ENV_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn('cat <<EOF >"$JANITORR_ENV_FILE"', self.installer)
        self.assertIn("JANITORR_VAR=${JANITORR_VAR_DIR}", self.installer)
        self.assertIn("JAVA_TOOL_OPTIONS=-Xms16m -Xmx256m", self.installer)
        self.assertIn("Existing ${JANITORR_CONFIG_FILE} preserved", self.installer)
        self.assertIn("Existing ${JANITORR_ENV_FILE} preserved", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${JANITORR_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/janitorr", self.installer)
        self.assertIn("WorkingDirectory=${JANITORR_VAR_DIR}", self.installer)
        self.assertIn("systemctl enable -q janitorr", self.installer)
        self.assertIn("systemctl restart janitorr", self.installer)
        self.assertIn("systemctl is-active --quiet janitorr", self.ct)
        self.assertIn("systemctl is-active --quiet janitorr", self.installer)

    def test_ct_update_builds_before_stop_and_rolls_back(self) -> None:
        body = _extract_function(self.ct, "update_script")
        self.assertIn("./gradlew bootJar --no-daemon", body)
        self.assertIn("systemctl stop janitorr", body)
        self.assertIn("janitorr_rollback_and_probe", body)
        self.assertIn("janitorr_wait_for_running", body)
        self.assertLess(body.index("curl -fsSL"), body.index("systemctl stop janitorr"))
        self.assertLess(
            body.index("janitorr_wait_for_running"),
            body.index('printf \'%s\\n\' "$target_ver" >"$JANITORR_VERSION_FILE"'),
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "janitorr")
        self.assertEqual(self.meta["name"], "Janitorr")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["categories"], [13, 14])
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertIsNone(self.meta["interface_port"])
        self.assertEqual(
            self.meta["config_path"], "/opt/janitorr/var/janitorr/application.yml"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/janitorr.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 1024)
        self.assertEqual(resources["hdd"], 8)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("no listening port", notes.lower())
        self.assertIn("dry-run", notes)
        self.assertIn("Java 25", notes)
        self.assertIn("application.yml", notes)
        self.assertIn("Gradle", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("no database", notes)
        self.assertIn("external", notes)
        self.assertNotIn("/home/john", META.read_text(encoding="utf-8"))

    def test_resources_match_ct_defaults(self) -> None:
        self.assertIn('var_cpu="${var_cpu:-1}"', self.ct)
        self.assertIn('var_ram="${var_ram:-1024}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)


    def test_native_guard_and_backup_before_stop(self) -> None:
        self.assertIn(
            'if [[ ! -s "$JANITORR_JAR" || ! -x /usr/local/bin/janitorr ]]; then',
            self.ct,
        )
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index('cp -a "$JANITORR_JAR" "$backup_jar"'),
            update.index("systemctl stop janitorr"),
        )

if __name__ == "__main__":
    unittest.main()
