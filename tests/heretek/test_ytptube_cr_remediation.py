#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #687 (ytptube).

Static contract tests over ct/ytptube.sh, install/ytptube-install.sh and
frontend/public/json/ytptube.json (the scripts only run inside a fresh
LXC). Each assertion fails on the pre-fix tree.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "ytptube.sh"
INSTALLER = REPO_ROOT / "install" / "ytptube-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "ytptube.json"


def _lines_before(text: str, needle: str) -> int:
    return text[: text.index(needle)].count("\n") + 1


class YtptubeCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT.read_text(encoding="utf-8")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    # --- thread PRRT_kwDOT3k7I87ESsAv: mktemp before stopping service ---
    def test_tmpdir_created_before_service_stop(self):
        mktemp_line = _lines_before(self.ct, 'YTPTUBE_TMP="$(mktemp -d)"')
        stop_line = _lines_before(self.ct, 'msg_info "Stopping Service"')
        self.assertLess(mktemp_line, stop_line)
        # Allocation failure must abort without having stopped the service.
        self.assertIn('mktemp -d)" ||', self.ct)

    # --- thread PRRT_kwDOT3k7I87ESsA8: keep previous app until start OK ---
    def test_previous_app_and_marker_committed_only_after_startup(self):
        start_pos = self.ct.index("\n  systemctl start ytptube || fail_update\n")
        active_pos = self.ct.index("systemctl is-active")
        marker_pos = self.ct.index(
            "printf '%s\\n' \"$RELEASE\" >/opt/ytptube/.installed-version"
        )
        backup_rm_pos = self.ct.index('rm -rf "$YTPTUBE_TMP" /opt/ytptube/app.previous')
        self.assertLess(start_pos, active_pos)
        self.assertLess(active_pos, marker_pos)
        self.assertLess(marker_pos, backup_rm_pos)
        # The old backup removal must not happen during the swap itself.
        swap_pos = self.ct.index("mv /opt/ytptube/app /opt/ytptube/app.previous")
        self.assertLess(swap_pos, backup_rm_pos)

    def test_startup_failure_rolls_back(self):
        # fail_update restores the previous app when a swap has happened...
        self.assertIn("/opt/ytptube/app.previous /opt/ytptube/app", self.ct)
        # ...and a failed is-active/start validation routes into it.
        self.assertIn("is-active", self.ct)
        self.assertIn("fail_update", self.ct)

    # --- round 2: staging mkdir guard + readiness before commit ---
    def test_staging_mkdir_failure_routes_through_fail_update(self):
        # Regression: the unguarded mkdir exited via the catch_errors
        # trap after the service stop, leaving YTPTube stopped with
        # the rollback path never run.
        self.assertIn('mkdir -p "$YTPTUBE_TMP/app" || fail_update', self.ct)

    def test_readiness_probe_gates_commit(self):
        # Type=simple + first is-active result must not commit the
        # update: an HTTP readiness probe on the service port must
        # succeed first, and the marker/backup removal must come after.
        # The probe must target upstream's public health endpoint
        # (/api/ping, curl -f — the same URL upstream's container
        # healthcheck uses), not the bare "/" route behind auth.
        self.assertIn('"http://127.0.0.1:8082/api/ping"', self.ct)
        self.assertNotIn(
            'curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:8082/"',
            self.ct,
        )
        probe_pos = self.ct.index("http://127.0.0.1:8082/api/ping")
        self.assertIn("seq 1 30", self.ct)
        self.assertIn("systemctl is-active --quiet ytptube", self.ct)
        marker_pos = self.ct.index(
            "printf '%s\\n' \"$RELEASE\" >/opt/ytptube/.installed-version"
        )
        backup_rm_pos = self.ct.index('rm -rf "$YTPTUBE_TMP" /opt/ytptube/app.previous')
        self.assertLess(probe_pos, marker_pos)
        self.assertLess(marker_pos, backup_rm_pos)

    # --- thread PRRT_kwDOT3k7I87ESsBF: editor OS name is "Debian" ---
    def test_catalog_os_name_matches_editor(self):
        resources = self.catalog["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    # --- thread PRRT_kwDOT3k7I87ESsBN: root-owned /opt/ytptube ---
    def test_opt_ytptube_root_owned_in_both_scripts(self):
        for source in (self.installer, self.ct):
            self.assertNotIn("chown ytptube:ytptube /opt/ytptube\n", source)
            self.assertNotIn("chown ytptube:ytptube /opt/ytptube ", source)
            self.assertIn("chown root:root /opt/ytptube", source)
        # Service keeps ownership only of storage/cache it must write.
        self.assertIn("chown -R ytptube:ytptube /opt/ytptube/config", self.installer)
        self.assertIn("chown -R ytptube:ytptube /opt/ytptube/config", self.ct)
        self.assertIn("/opt/ytptube/downloads", self.installer)

    def test_marker_recreated_safely_not_through_symlink(self):
        # Root-owned dir is primary defence; rm -f before writing also
        # repairs a pre-existing symlink without following it.
        for source in (self.installer, self.ct):
            self.assertRegex(
                source,
                r"rm -f /opt/ytptube/\.installed-version",
            )
            self.assertRegex(
                source,
                r"chown root:root /opt/ytptube/\.installed-version",
            )

    def test_service_writable_paths_narrowed(self):
        self.assertNotIn("ReadWritePaths=/opt/ytptube\n", self.installer)
        rw = re.search(r"ReadWritePaths=(.+)", self.installer)
        self.assertIsNotNone(rw)
        self.assertIn("/opt/ytptube/config", rw.group(1))
        self.assertIn("/opt/ytptube/downloads", rw.group(1))

    # --- thread PRRT_kwDOT3k7I87ESsBX: 8081 = auto-port upstream ---
    def test_fixed_port_8082_everywhere(self):
        self.assertEqual(self.catalog["interface_port"], 8082)
        self.assertIn("YTP_PORT=8082", self.installer)
        self.assertIn(":8082", self.ct)
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("<IP>:8082", notes)
        for source in (self.ct, self.installer):
            self.assertNotIn("8081", source)
        self.assertNotIn("8081", json.dumps(self.catalog))


if __name__ == "__main__":
    unittest.main()
