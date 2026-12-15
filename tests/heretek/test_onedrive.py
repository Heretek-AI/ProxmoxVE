#!/usr/bin/env python3
"""Regression tests for the OneDrive sync client LXC installer (issue #490).

Pins the load-bearing decisions: upstream (abraunegg/onedrive) publishes
no .deb assets on GitHub releases, so the installer must use the
maintainer OBS apt repository for Debian 13 with the Release key pinned
via signed-by (never apt-key, never the Debian archive package, never a
plain http download); Microsoft authorisation is an interactive manual
step, so the install must create the dedicated onedrive user (tokens in
its home, supplementary group users for the upstream
onedrive@.service template) and must NOT enable or start the service
before authorisation; the update path must come from the same OBS repo
and must only restart the service if it was already active. The catalog
documents the manual auth step and security handling with
``interface_port: null`` (no web UI).
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "onedrive.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "onedrive-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "onedrive.json"

OBS_BASE = (
    "https://download.opensuse.org/repositories/"
    "home:/npreining:/debian-ubuntu-onedrive/Debian_13"
)


def _update_function(text: str) -> str:
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start:end]


class OneDriveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = _update_function(cls.ct)

    def test_ct_first_lines_are_fixed_heretek_pattern(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("/refs/heads/main}", lines[1])
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("community-scripts/core/main", lines[3])
        self.assertIn("--proto '=https'", lines[3])

    def test_no_plaintext_http_anywhere(self) -> None:
        for text in (self.ct, self.install):
            self.assertNotIn("http://", text)
        # apt-key must not be executed (comments may mention it to warn against it).
        executed = [
            line
            for line in self.install.splitlines()
            if "apt-key" in line and not line.lstrip().startswith("#")
        ]
        self.assertEqual(executed, [])

    def test_install_uses_obs_repo_signed_by_keyring(self) -> None:
        self.assertIn(f'ONEDRIVE_OBS_BASE="{OBS_BASE}"', self.install)
        self.assertIn(
            'ONEDRIVE_KEYRING="/usr/share/keyrings/obs-onedrive.gpg"',
            self.install,
        )
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.install,
        )
        self.assertIn('"${ONEDRIVE_OBS_BASE}/Release.key"', self.install)
        self.assertIn("gpg --batch --yes --dearmor", self.install)
        self.assertIn("signed-by=%s", self.install)
        self.assertIn(
            "apt-get install -y --no-install-recommends --no-install-suggests onedrive",
            self.install,
        )

    def test_install_verifies_binary_and_upstream_template(self) -> None:
        self.assertIn("[[ ! -x /usr/bin/onedrive ]]", self.install)
        self.assertIn(
            "[[ ! -f /usr/lib/systemd/system/onedrive@.service ]]",
            self.install,
        )

    def test_install_never_enables_or_starts_service_before_auth(self) -> None:
        executed = [
            line
            for line in self.install.splitlines()
            if re.match(r"\$STD systemctl (enable|start|restart)\b", line)
        ]
        self.assertEqual(executed, [])
        # The manual post-auth step is documented, not executed.
        self.assertIn("Then start ongoing sync", self.ct)
        self.assertIn("systemctl enable --now onedrive@onedrive", self.ct)

    def test_install_creates_dedicated_user_and_preserves_config(self) -> None:
        self.assertIn("if ! id onedrive >/dev/null 2>&1; then", self.install)
        self.assertIn(
            "useradd --create-home --shell /bin/bash --groups users onedrive",
            self.install,
        )
        self.assertIn(
            'if [[ ! -f "$ONEDRIVE_CONFIG" ]]; then',
            self.install,
        )
        guard = self.install.index('if [[ ! -f "$ONEDRIVE_CONFIG" ]]; then')
        config_write = self.install.index(">/home/onedrive/.config/onedrive/config")
        self.assertLess(guard, config_write)
        self.assertIn('sync_dir = "/home/onedrive/OneDrive"', self.install)
        # The symlinked final config file stays refused, and symlinked
        # ancestors are rejected before any directory operation.
        self.assertIn('if [[ -L "$ONEDRIVE_CONFIG" ]]; then', self.install)
        ancestor_check = self.install.index(
            "reject_symlinked_components /home/onedrive /home/onedrive/.config"
        )
        mkdir_cmd = self.install.index(
            "mkdir -p /home/onedrive/.config/onedrive /home/onedrive/OneDrive"
        )
        self.assertLess(ancestor_check, mkdir_cmd)

    def test_update_uses_obs_apt_and_restarts_only_if_active(self) -> None:
        self.assertIn(
            "apt-get install -y --no-install-recommends --no-install-suggests onedrive",
            self.update,
        )
        active_check = self.update.index(
            'systemctl is-active --quiet "onedrive@onedrive"'
        )
        install = self.update.index("apt-get install -y")
        restart = self.update.index('systemctl restart "onedrive@onedrive"')
        self.assertLess(active_check, install)
        self.assertLess(install, restart)
        self.assertIn('if [[ "$WAS_ACTIVE" == "yes" ]]; then', self.update)
        self.assertNotIn("enable", self.update)
        self.assertIn("[[ ! -x /usr/bin/onedrive ]]", self.update)

    def test_catalog_documents_manual_auth_and_no_port(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertEqual(catalog["slug"], "onedrive")
        self.assertIsNone(catalog["interface_port"])
        resources = catalog["install_methods"][0]["resources"]
        self.assertEqual(
            resources,
            {"cpu": 2, "ram": 2048, "hdd": 8, "os": "Debian", "version": "13"},
        )
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("pct exec <CTID> -- su - onedrive", notes)
        self.assertIn("paste the full redirect URI", notes)
        self.assertIn("systemctl enable --now onedrive@onedrive", notes)
        self.assertIn("/home/onedrive/.config/onedrive", notes)
        self.assertNotIn("http://", notes)

    def test_scripts_syntax_and_catalog_valid_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


class OneDriveSymlinkAncestorTests(unittest.TestCase):
    """reject_symlinked_components refuses symlinked path components."""

    def _run(self, symlink_component: str | None) -> subprocess.CompletedProcess:
        import tempfile

        install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        start = install.index("reject_symlinked_components() {")
        end = install.index("\n}\n", start) + len("\n}\n")
        func = install[start:end]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            home = root / "home" / "onedrive"
            (home / ".config" / "onedrive").mkdir(parents=True)
            (home / "OneDrive").mkdir(parents=True)
            if symlink_component == ".config/onedrive":
                target = root / "target"
                target.mkdir()
                (home / ".config" / "onedrive").rmdir()
                (home / ".config" / "onedrive").symlink_to(target)
            elif symlink_component == ".config":
                target = root / "target"
                target.mkdir()
                import shutil

                shutil.rmtree(home / ".config")
                (home / ".config").symlink_to(target)
            elif symlink_component == "OneDrive":
                target = root / "target"
                target.mkdir()
                (home / "OneDrive").rmdir()
                (home / "OneDrive").symlink_to(target)
            harness = root / "h.sh"
            harness.write_text(
                "#!/usr/bin/env bash\nset -u\n"
                'msg_error() { echo "ERROR $*" >&2; }\n'
                + func
                + f'reject_symlinked_components "{home}" "{home}/.config" '
                f'"{home}/.config/onedrive" "{home}/OneDrive"\n'
                "echo OK\n",
                encoding="utf-8",
            )
            return subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True
            )

    def test_symlinked_config_dir_refused(self):
        result = self._run(".config/onedrive")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("symbolic link", result.stderr)

    def test_symlinked_config_parent_refused(self):
        result = self._run(".config")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("symbolic link", result.stderr)

    def test_symlinked_sync_dir_refused(self):
        result = self._run("OneDrive")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("symbolic link", result.stderr)

    def test_real_directories_accepted(self):
        result = self._run(None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("OK", result.stdout)


if __name__ == "__main__":
    unittest.main()
