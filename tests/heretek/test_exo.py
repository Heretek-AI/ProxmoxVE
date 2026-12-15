#!/usr/bin/env python3
"""Static regression tests for the EXO LXC installer (issue #605).

Pins the CR-class invariants for this pair:
1. NSAPP/var_install are set AFTER variables() so core always resolves
   install/exo-install.sh regardless of how variables() derives the
   slug from APP="EXO" (#662/#704 pattern, cf. ct/mira.sh).
2. The updater downloads, verifies, extracts and builds the dashboard
   BEFORE stopping the service, and every post-stop failure rolls back
   to the previous source tree and restarts it (an explicit stop is not
   recovered by Restart=on-failure).
3. The pending-update marker lives in root-owned /etc/exo, is written
   before the swap (after a symlink guard) and cleared only after the
   service is healthy; the fast-path "no update" exit requires its
   absence.
4. /opt/exo stays root-owned (the exo user only reads/executes it);
   only /var/lib/exo is exo-writable, and the entry point is probed
   as the exo user.
5. Frontend JSON: resources.os is "Debian" and interface_port is the
   upstream dashboard/API port 52415.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "exo.sh"
INSTALL_PATH = REPO_ROOT / "install" / "exo-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "exo.json"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


class ExoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    # -- 1: NSAPP slug after variables() ----------------------------------
    def test_var_install_set_after_variables(self):
        variables_at = line_no(self.ct, r"^variables$")
        nsapp_at = line_no(self.ct, r'^NSAPP="exo"$')
        install_at = line_no(self.ct, r'^var_install="\$\{NSAPP\}-install"$')
        self.assertGreater(nsapp_at, variables_at)
        self.assertGreater(install_at, variables_at)
        self.assertTrue(INSTALL_PATH.exists())

    def test_first_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertIn("Heretek-AI/ProxmoxVE/refs/heads/main", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])

    # -- 2: fetch-before-stop + rollback ----------------------------------
    def test_download_verify_build_before_stopping_service(self):
        download_at = line_no(self.ct, r"archive/refs/tags/\$\{LATEST\}\.tar\.gz")
        checksum_at = line_no(self.ct, r"sha256sum -c")
        build_at = line_no(self.ct, r"npm run build")
        stop_at = line_no(self.ct, r"systemctl stop exo")
        self.assertLess(download_at, checksum_at)
        self.assertLess(checksum_at, stop_at)
        self.assertLess(build_at, stop_at)
        self.assertIn("service left running on previous version", self.ct)

    def test_post_stop_failures_roll_back_and_restart_previous(self):
        self.assertIn("rollback_update()", self.ct)
        self.assertIn("mv /opt/exo/src.prev /opt/exo/src", self.ct)
        self.assertIn("systemctl start exo || true", self.ct)
        # Every post-stop failure branch goes through rollback.
        self.assertGreaterEqual(self.ct.count("rollback_update\n"), 3)

    def test_https_only_external_curls(self):
        # ct hoists the https-only proto into CURL_HTTPS_PROTO (Sonar S1192);
        # pin its value so the variable form cannot weaken the restriction.
        self.assertIn('CURL_HTTPS_PROTO="=https"', self.ct)
        for text in (self.ct, self.install):
            # Join backslash continuations so multi-line curls are one unit.
            logical = text.replace("\\\n", " ")
            for line in logical.splitlines():
                stripped = line.strip()
                if re.search(r"\bcurl\s+-", stripped) and "127.0.0.1" not in stripped:
                    self.assertTrue(
                        "--proto '=https'" in stripped
                        or '--proto "${CURL_HTTPS_PROTO}"' in stripped,
                        stripped,
                    )

    # -- 3: pending marker -------------------------------------------------
    def test_pending_marker_guards_no_update_exit_and_cleared_after_health(self):
        pending_check_at = line_no(self.ct, r'! -f "\$PENDING_FILE"')
        noupdate_at = line_no(self.ct, r'msg_ok "No update required\.')
        self.assertLess(pending_check_at, noupdate_at)
        healthy_at = line_no(self.ct, r"EXO is healthy")
        clear_at = line_no(self.ct, r'rm -f "\$PENDING_FILE"')
        self.assertGreater(clear_at, healthy_at)
        self.assertIn('local PENDING_FILE="/etc/exo/.update-pending"', self.ct)
        guard_at = line_no(self.ct, r'\[\[ -L "\$PENDING_FILE" \]\]')
        write_at = line_no(self.ct, r'>"\$PENDING_FILE"')
        self.assertLess(guard_at, write_at)
        self.assertIn("Refusing to follow symlink", self.ct)

    # -- 4: ownership ------------------------------------------------------
    def test_opt_exo_root_owned_service_user_cannot_write(self):
        self.assertIn('install -d -m 0755 "$APP_DIR" "$ENV_DIR"', self.install)
        self.assertIn('install -d -o exo -g exo -m 0750 "$DATA_HOME"', self.install)
        for line in self.install.splitlines():
            if "/opt/exo" in line and "chown" in line:
                self.assertNotIn("exo", line.split("chown", 1)[1], line)
        self.assertNotIn("chown -R exo", self.install)
        self.assertIn("runuser -u exo -- env HOME=/var/lib/exo", self.ct)

    def test_native_uv_venv_and_mlxcpu_extra(self):
        self.assertIn("uv sync --project", self.install)
        self.assertIn("--extra mlx-cpu", self.install)
        self.assertIn("UV_PROJECT_ENVIRONMENT", self.install)
        self.assertIn('VENV_DIR="${APP_DIR}/.venv"', self.install)
        self.assertIn("ExecStart=${VENV_DIR}/bin/exo", self.install)

    # -- 5: frontend JSON ----------------------------------------------------
    def test_json_resources_and_port(self):
        self.assertEqual(self.data["slug"], "exo")
        self.assertEqual(self.data["type"], "ct")
        self.assertEqual(self.data["interface_port"], 52415)
        resources = self.data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertEqual(self.data["install_methods"][0]["script"], "ct/exo.sh")


if __name__ == "__main__":
    unittest.main()
