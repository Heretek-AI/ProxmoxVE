#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #761 (FileRise).

1. ct/filerise.sh used check_for_gh_release, which reads $HOME/.filerise,
   while filerise-update only wrote /var/www/filerise/VERSION: every run
   treated FileRise as uninstalled and re-downloaded the same release.
   The ct script must seed the release-check file from VERSION.
2. A bare `exit` after the if-condition turned check failures (e.g. 250
   unknown pin) into exit 0. Status 1 is the normal no-update result;
   other statuses must propagate.
3. frontend documentation URL must end at wiki/install-setup (the
   Installation-Setup path redirects to the wiki home).
4. install/filerise-install.sh gained the Heretek installer bootstrap
   header (COMMUNITY_SCRIPTS_URL before the guest source line).
5. filerise-update had no serialization: overlapping invocations could
   both succeed with only one release active. An flock (fd 9,
   non-blocking) must guard it before any state is read.
6. Failures after moving the working tree (config restore, VERSION
   write) exited via set -e with the rollback branch skipped, leaving
   Apache on the new tree without the previous config. The preserved
   config is restored into staging BEFORE the swap, and the EXIT-trap
   rollback covers every failure after the swap.
7. The vhost set no LimitRequestBody, so Apache's 1 GiB default rejected
   uploads the PHP settings advertise as 5G (413 before PHP). The vhost
   must allow at least the advertised size.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "filerise.sh"
INSTALL_PATH = REPO_ROOT / "install" / "filerise-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "filerise.json"


def extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start)
    return text[start:end]


def extract_helper(text: str) -> str:
    start = text.index(">/usr/local/bin/filerise-update\n") + len(
        ">/usr/local/bin/filerise-update\n"
    )
    end = text.index("\nEOF\nchmod +x /usr/local/bin/filerise-update", start)
    return text[start:end] + "\n"


class FileriseCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.update = extract_update_script(cls.ct)
        cls.helper = extract_helper(cls.install)

    def test_release_check_seeded_from_version_file(self):
        seed_at = self.update.index("/var/www/filerise/VERSION")
        self.assertIn('"$HOME/.filerise"', self.update[seed_at:])
        check_at = self.update.index("check_for_gh_release")
        self.assertLess(seed_at, check_at)

    def test_release_check_failures_propagate(self):
        self.assertIn("update_rc", self.update)
        self.assertIn('exit "${update_rc}"', self.update)
        # Status 1 (no update) must not be treated as failure.
        self.assertIn('"${update_rc}" -ne 1', self.update)

    def test_documentation_url_points_at_install_setup(self):
        self.assertEqual(
            self.meta["documentation"],
            "https://github.com/error311/FileRise/wiki/install-setup",
        )

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            header,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("core/build.func", self.install)

    def test_updater_serialized_with_flock_before_state_reads(self):
        self.assertIn("exec 9>", self.helper)
        self.assertIn("flock -n 9", self.helper)
        lock_at = self.helper.index("flock -n 9")
        # State reads (preserved config) and the service stop come later.
        self.assertLess(lock_at, self.helper.index("preserved_config="))
        self.assertLess(lock_at, self.helper.index("systemctl stop apache2"))

    def test_config_restored_in_staging_before_swap(self):
        staging_config = self.helper.index(
            'install -m 0644 "${preserved_config}" "${staging}/config/config.php"'
        )
        stop_at = self.helper.index("systemctl stop apache2")
        self.assertLess(staging_config, stop_at)

    def test_exit_trap_rolls_back_every_post_swap_failure(self):
        self.assertIn("swapped=0", self.helper)
        self.assertIn("swapped=1", self.helper)
        self.assertIn("restoring previous FileRise installation", self.helper)
        # Rollback is armed from the swap until commit (old_dir removal).
        swap_at = self.helper.index('mv "${staging}" "${install_root}"')
        self.assertLess(swap_at, self.helper.index("swapped=1"))
        self.assertLess(
            self.helper.index("swapped=1"),
            self.helper.index('rm -rf "${old_dir}"\necho "Installed FileRise'),
        )

    def test_vhost_allows_advertised_upload_size(self):
        self.assertIn("LimitRequestBody 5368709120", self.install)
        # Advertised PHP limit is 5G on both settings.
        self.assertIn("upload_max_filesize = 5G", self.install)
        self.assertIn("post_max_size = 5G", self.install)

    def test_sonar_findings_cleared(self):
        # shell:S7684: the exported version env var is ALL_CAPS in both
        # the ct script and the install script. shell:S5332: FileRise
        # is served over plain HTTP, so the footer address is printed
        # scheme-less. shell:S1192: the footer is built with printf -v
        # and CL_RESET hoisted, so no empty string literal repeats.
        self.assertIn(
            'export VAR_FILERISE_VERSION="${VAR_FILERISE_VERSION:-}"', self.ct
        )
        self.assertIn("VAR_FILERISE_VERSION:-latest", self.install)
        self.assertNotIn("var_filerise_version", self.ct)
        self.assertNotIn("var_filerise_version", self.install)
        self.assertNotIn("http://${IP}", self.ct)
        self.assertIn("'%s%s%s%s%s'", self.ct)
        self.assertEqual(self.ct.count("${CL}"), 1)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_scripts_are_syntactically_valid(self):
        for p in (CT_PATH, INSTALL_PATH):
            r = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{p}: {r.stderr}")
        with tempfile.TemporaryDirectory() as td:
            h = Path(td) / "filerise-update"
            h.write_text(self.helper, encoding="utf-8")
            r = subprocess.run(["bash", "-n", str(h)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
