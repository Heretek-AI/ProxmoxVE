#!/usr/bin/env python3
"""Regression tests for the LinuxGSM LXC installer (issue #445).

Covers the contract this native installer keeps:
  * the ct script's first three lines stay fixed and NSAPP is pinned,
  * installation fetches GameServerManagers/LinuxGSM directly via
    ``fetch_and_deploy_gh_release`` (no tap-pkg.func / homebrew-tap),
  * LinuxGSM is a CLI tool, not a daemon: no systemd unit is created, no
    socket is bound, and no application secrets/credentials are generated
    or printed; state lives at /opt/linuxgsm/var/linuxgsm owned by the
    dedicated linuxgsm user, outside /opt/linuxgsm/src,
  * the launcher wrapper defaults LINUXGSM_VAR to that state directory
    and execs /opt/linuxgsm/bin/linuxgsm,
  * version/user validators reject malformed values, the bounded local
    launcher probe checks version + serverlist output, and the updater
    uses check_for_gh_release, probes, and rolls back on failure,
  * catalog metadata matches the ct defaults and documents first-run,
    no-service/port, secrets, and licensing.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "linuxgsm-install.sh"
CT = REPO_ROOT / "ct" / "linuxgsm.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "linuxgsm.json"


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


class LinuxgsmInstallerTests(unittest.TestCase):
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

    # --- behavioral: version / user validators -----------------------

    def test_version_validation_allows_valid_tags_and_latest(self) -> None:
        fn = _extract_function(self.installer, "linuxgsm_version_valid")
        valid = ["latest", "26.6.0", "v26.6.0", "26.6.0-rc1", "1.0"]
        invalid = [
            "",
            "26..6",
            "../26.6.0",
            "26.6.0;rm",
            "26 6 0",
            "-26.6.0",
            "26.6.0/x",
            "a" * 66,
        ]
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if linuxgsm_version_valid "$v"; then echo "OK:$v"; else echo "BAD:$v"; fi\n'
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
            self.assertIn(f"OK:{version}", lines)
        for version in invalid:
            self.assertIn(f"BAD:{version}", lines)

    def test_user_validation(self) -> None:
        fn = _extract_function(self.installer, "linuxgsm_user_valid")
        valid = ["linuxgsm", "_gsm", "gsm-1", "gsm_user"]
        invalid = ["Root", "bad user", "1gsm", "gsm;rm", "../x", "", "a" * 33]
        script = fn + (
            "\nwhile IFS= read -r u; do\n"
            '  if linuxgsm_user_valid "$u"; then echo "OK:$u"; else echo "BAD:$u"; fi\n'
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
        for user in valid:
            self.assertIn(f"OK:{user}", lines)
        for user in invalid:
            self.assertIn(f"BAD:{user}", lines)

    # --- behavioral: bounded local launcher probe --------------------

    def _run_probe(self, source: str, launcher_body: str, executable: bool = True):
        fn = _extract_function(source, "linuxgsm_probe")
        with tempfile.TemporaryDirectory() as tmp:
            launcher = Path(tmp) / "linuxgsm"
            launcher.write_text(
                "#!/usr/bin/env bash\n" + launcher_body, encoding="utf-8"
            )
            if executable:
                launcher.chmod(0o755)
            script = (
                fn + "\nLINUXGSM_PROBE_TIMEOUT=15\n" + f'linuxgsm_probe "{launcher}"\n'
            )
            return self.run_bash(script)

    def test_probe_accepts_version_and_serverlist(self) -> None:
        good = (
            'if [[ "${1:-}" == "--version" ]]; then\n'
            '  echo "linuxgsm 26.6.0 (upstream GameServerManagers/LinuxGSM 26.6.0)"\n'
            "else\n"
            '  echo "cs2server Counter-Strike 2"\n'
            "fi\n"
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                result = self._run_probe(source, good)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_probe_rejects_wrong_version_missing_serverlist_or_non_executable(
        self,
    ) -> None:
        cases = {
            "wrong version": (
                'if [[ "${1:-}" == "--version" ]]; then echo "other 1.0"; '
                'else echo "cs2server Counter-Strike 2"; fi\n'
            ),
            "missing serverlist": (
                'if [[ "${1:-}" == "--version" ]]; then '
                'echo "linuxgsm 26.6.0 (upstream GameServerManagers/LinuxGSM 26.6.0)"; '
                'else echo "empty"; fi\n'
            ),
            "empty output": "exit 0\n",
        }
        for label, body in cases.items():
            with self.subTest(case=label):
                result = self._run_probe(self.installer, body)
                self.assertNotEqual(result.returncode, 0)
        result = self._run_probe(self.installer, "echo ok\n", executable=False)
        self.assertNotEqual(result.returncode, 0)

    def test_probe_is_bounded_by_timeout(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            self.assertIn("LINUXGSM_PROBE_TIMEOUT=15", text, name)
            self.assertGreaterEqual(
                text.count('timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher"'), 2, name
            )

    # --- behavioral: rollback helper ---------------------------------

    def test_rollback_helper_restores_backup_then_probes(self) -> None:
        fn = _extract_function(self.ct, "linuxgsm_rollback_and_probe")
        markers_fn = _extract_function(self.ct, "linuxgsm_restore_markers")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            src_dir = tmp / "src"
            src_dir.mkdir()
            (src_dir / "linuxgsm.sh").write_text("new-src")
            version_file = tmp / ".linuxgsm"
            version_file.write_text("26.7.0\n")
            app_version_file = tmp / "VERSION"
            app_version_file.write_text("26.7.0\n")
            backup = tmp / "backup"
            (backup / "src").mkdir(parents=True)
            (backup / "src" / "linuxgsm.sh").write_text("old-src")
            (backup / "version").write_text("26.6.0\n")
            (backup / "app-version").write_text("26.6.0\n")
            script = (
                f'LINUXGSM_SRC_DIR="{src_dir}"\n'
                f'LINUXGSM_VERSION_FILE="{app_version_file}"\n'
                'LINUXGSM_LAUNCHER="/usr/local/bin/linuxgsm"\n'
                'APP="LinuxGSM"\n'
                'linuxgsm_probe() { echo "probe:$1"; return 0; }\n'
                'msg_error() { echo "error:$*"; }\n'
                + markers_fn.replace("${HOME:-/root}/.linuxgsm", str(version_file))
                + "\n"
                + fn.replace("${HOME:-/root}/.linuxgsm", str(version_file))
                + f'\nlinuxgsm_rollback_and_probe "{backup}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual((src_dir / "linuxgsm.sh").read_text(), "old-src")
            self.assertEqual(version_file.read_text(), "26.6.0\n")
            self.assertEqual(app_version_file.read_text(), "26.6.0\n")
            self.assertIn("probe:/usr/local/bin/linuxgsm", proc.stdout)
            self.assertIn("Rolled back to the previous", proc.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_slug_and_defaults(self) -> None:
        self.assertIn('APP="LinuxGSM"', self.ct)
        self.assertIn('NSAPP="linuxgsm"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_no_tap_pkg_references(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg.func", text, name)
            self.assertNotIn("tap_pkg_install", text, name)
            self.assertNotIn("tap_pkg_update", text, name)
            self.assertNotIn("tap_pkg_rollback", text, name)
            self.assertNotIn("homebrew-tap", text, name)

    def test_no_agent_ready_or_banner_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
        self.assertNotIn("wait -n", self.installer)
        self.assertNotIn("wait -n", self.ct)

    # --- structural: installer ---------------------------------------

    def test_native_gh_release_install(self) -> None:
        self.assertIn('LINUXGSM_VERSION="${LINUXGSM_VERSION:-latest}"', self.installer)
        self.assertIn(
            'fetch_and_deploy_gh_release "linuxgsm" "GameServerManagers/LinuxGSM" "tarball"',
            self.installer,
        )
        self.assertIn('LINUXGSM_BIN="/opt/linuxgsm/bin/linuxgsm"', self.installer)
        self.assertIn('LINUXGSM_SRC_DIR="/opt/linuxgsm/src"', self.installer)
        self.assertIn('LINUXGSM_VERSION_FILE="/opt/linuxgsm/VERSION"', self.installer)
        self.assertIn('LINUXGSM_VERSION_FILE="/opt/linuxgsm/VERSION"', self.ct)
        self.assertIn('chmod 0755 "$stage_dir"', self.ct)
        self.assertIn('install -m 0644 "$LINUXGSM_VERSION_FILE"', self.ct.replace('"${HOME:-/root}/.linuxgsm" ', ''))

    def test_ct_update_uses_native_gh_release_and_rollback(self) -> None:
        self.assertIn(
            'check_for_gh_release "linuxgsm" "GameServerManagers/LinuxGSM"',
            self.ct,
        )
        self.assertIn(
            'fetch_and_deploy_gh_release "linuxgsm" "GameServerManagers/LinuxGSM" "tarball" "latest" "$stage_dir"',
            self.ct,
        )
        self.assertIn("linuxgsm_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("linuxgsm_probe"), 3)

    def test_cli_only_no_service_no_socket_no_generated_secrets(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            self.assertNotIn("systemctl enable", text, name)
            self.assertNotIn("systemctl restart", text, name)
            self.assertNotIn("/etc/systemd/system/", text, name)
            self.assertNotIn("openssl rand", text, name)
            self.assertNotIn("setup_postgresql", text, name)
            self.assertNotIn("LINUXGSM_ENV_FILE", text, name)
            self.assertNotIn("http://", text, name)
        self.assertIn('LINUXGSM_STATE_DIR="/opt/linuxgsm/var/linuxgsm"', self.installer)
        self.assertIn("no systemd service", self.ct)
        self.assertIn("no systemd unit", self.installer)

    def test_dedicated_user_state_dir_and_launcher_wrapper(self) -> None:
        self.assertIn('LINUXGSM_USER="${LINUXGSM_USER:-linuxgsm}"', self.installer)
        self.assertIn("useradd --system --user-group --create-home", self.installer)
        self.assertIn('--home-dir "$LINUXGSM_STATE_DIR"', self.installer)
        self.assertIn('--shell /bin/bash "$LINUXGSM_USER"', self.installer)
        self.assertIn(
            'chown "$LINUXGSM_USER:$LINUXGSM_USER" "$LINUXGSM_STATE_DIR"',
            self.installer,
        )
        self.assertIn('chmod 0700 "$LINUXGSM_STATE_DIR"', self.installer)
        self.assertIn('LINUXGSM_LAUNCHER="/usr/local/bin/linuxgsm"', self.installer)
        self.assertIn(
            'export LINUXGSM_VAR="\\${LINUXGSM_VAR:-${LINUXGSM_STATE_DIR}}"',
            self.installer,
        )
        self.assertIn('exec ${LINUXGSM_BIN} "\\$@"', self.installer)
        self.assertIn('linuxgsm_probe "$LINUXGSM_LAUNCHER"', self.installer)

    def test_installer_uses_guest_functions_contract(self) -> None:
        self.assertTrue(
            re.search(
                r"source\s+/dev/stdin\s+<<<\"\$FUNCTIONS_FILE_PATH\"", self.installer
            )
        )
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "linuxgsm")
        self.assertEqual(self.meta["name"], "LinuxGSM")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertIsNone(self.meta["interface_port"])
        self.assertEqual(self.meta["config_path"], "/opt/linuxgsm/var/linuxgsm")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertEqual(self.meta["categories"], [24])
        self.assertRegex(self.meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/linuxgsm.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("no systemd unit", notes)
        self.assertIn("TLS", notes)
        self.assertIn("secrets", notes.lower())
        self.assertIn("0600", notes)
        self.assertIn("check_for_gh_release", notes)
        self.assertIn("MIT", notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})
        description = self.meta["description"]
        self.assertIn("linuxgsm", description)
        self.assertIn("no systemd unit", description)


if __name__ == "__main__":
    unittest.main()
