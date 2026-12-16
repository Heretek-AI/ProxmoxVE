#!/usr/bin/env python3
"""Regression tests for the LinuxGSM LXC installer (issue #445).

Covers the contract this installer keeps:
  * the ct script's first three lines stay fixed and NSAPP is pinned,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install linuxgsm`` with an exact pinned default version
    (26.6.0) and the per-package ``linuxgsm-latest`` release base,
    failing closed until the artifact is published,
  * LinuxGSM is a CLI tool, not a daemon: no systemd unit is created, no
    socket is bound (tap port 18124 is reserved only), and no
    application secrets/credentials are generated or printed; state
    lives at the stable path /opt/linuxgsm/var/linuxgsm owned by the
    dedicated linuxgsm user, outside the versioned tap keg,
  * the launcher wrapper defaults LINUXGSM_VAR to that state directory
    and execs the active package,
  * version/user validators reject malformed values, the bounded local
    launcher probe checks version + serverlist output, and the updater
    pins the exact version, probes, and rolls back on failure,
  * catalog metadata matches the ct defaults and documents first-run,
    no-service/port, secrets, pin limitation and licensing.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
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

    def test_version_validation_allows_exact_only(self) -> None:
        fn = _extract_function(self.installer, "linuxgsm_version_valid")
        valid = ["26.6.0", "v26.6.0", "26.6.0-rc1", "1.0"]
        invalid = [
            "",
            "latest",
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

    def test_probe_accepts_pinned_version_and_serverlist(self) -> None:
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

    def test_rollback_helper_rolls_back_then_probes(self) -> None:
        fn = _extract_function(self.ct, "linuxgsm_rollback_and_probe")
        script = (
            fn
            + '\ntap_pkg_rollback() { echo "rollback:$1"; return 0; }\n'
            + 'linuxgsm_probe() { echo "probe:$1"; return 0; }\n'
            + 'msg_error() { echo "error:$*"; }\n'
            + "linuxgsm_rollback_and_probe\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("rollback:linuxgsm", proc.stdout)
        self.assertIn("probe:/usr/local/bin/linuxgsm", proc.stdout)
        self.assertIn("Rolled back to the previous", proc.stdout)

    def test_rollback_helper_reports_failed_rollback(self) -> None:
        fn = _extract_function(self.ct, "linuxgsm_rollback_and_probe")
        script = (
            fn
            + '\ntap_pkg_rollback() { echo "rollback:$1"; return 1; }\n'
            + 'linuxgsm_probe() { echo "probe"; return 0; }\n'
            + 'msg_error() { echo "error:$*"; }\n'
            + "linuxgsm_rollback_and_probe\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("rollback:linuxgsm", proc.stdout)
        self.assertNotIn("probe:", proc.stdout)
        self.assertIn("Rollback failed", proc.stdout)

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

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('LINUXGSM_VERSION="${LINUXGSM_VERSION:-26.6.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install linuxgsm "$LINUXGSM_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn('LINUXGSM_VERSION="${LINUXGSM_VERSION:-26.6.0}"', self.installer)
        self.assertIn("linuxgsm-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=linuxgsm", self.installer)

    def test_ct_update_uses_per_package_latest_base_and_pinned_version(self) -> None:
        self.assertIn("linuxgsm-latest", self.ct)
        self.assertIn('local version="26.6.0"', self.ct)
        self.assertIn(
            'tap_pkg_update linuxgsm "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback linuxgsm", self.ct)
        # Probe gates success and both rollback paths probe again.
        self.assertGreaterEqual(self.ct.count("linuxgsm_probe"), 3)

    def test_cli_only_no_service_no_socket_no_generated_secrets(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            self.assertNotIn("systemctl enable", text, name)
            self.assertNotIn("systemctl restart", text, name)
            self.assertNotIn("/etc/systemd/system/", text, name)
            self.assertNotIn("openssl rand", text, name)
            self.assertNotIn("setup_postgresql", text, name)
            self.assertNotIn("LINUXGSM_ENV_FILE", text, name)
            # No loopback HTTP probe literal or URL with credentials.
            self.assertNotIn("http://", text, name)
        self.assertIn('LINUXGSM_STATE_DIR="/opt/linuxgsm/var/linuxgsm"', self.installer)
        self.assertIn("18124 is reserved only", self.ct)
        self.assertIn("no systemd unit", self.installer)
        # No generated secret values interpolated into msg_* lines.
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("openssl rand", line)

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
        self.assertIn('exec /opt/linuxgsm/current/bin/linuxgsm "\\$@"', self.installer)
        self.assertIn('linuxgsm_probe "$LINUXGSM_LAUNCHER"', self.installer)
        # State dir must stay outside the versioned /opt/linuxgsm/versions keg.
        self.assertNotIn("/opt/linuxgsm/current/var", self.installer)
        self.assertNotIn("/opt/linuxgsm/current/var", self.ct)

    def test_installer_uses_https_bootstrap_and_helper_fetch(self) -> None:
        self.assertTrue(
            re.search(
                r"source\s+/dev/stdin\s+<<<\"\$FUNCTIONS_FILE_PATH\"", self.installer
            )
        )
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        self.assertIn("heretek/lib/tap-pkg.func", self.installer)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "linuxgsm")
        self.assertEqual(self.meta["name"], "LinuxGSM")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18124)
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
        self.assertIn("18124", notes)
        self.assertIn("TLS", notes)
        self.assertIn("secrets", notes.lower())
        self.assertIn("0600", notes)
        self.assertIn("26.6.0", notes)
        self.assertIn("releases-shaped", notes)
        self.assertIn("MIT", notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})
        description = self.meta["description"]
        self.assertIn("linuxgsm", description)
        self.assertIn("no systemd unit", description)
        self.assertIn("18124", description)


if __name__ == "__main__":
    unittest.main()
