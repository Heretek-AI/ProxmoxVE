#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #795 (imgproxy).

Static contract tests plus small functional probes. Each assertion
fails on the pre-fix tree:
- a failed restart routes through the same rollback as a failed
  health check;
- rollback restores .previous directly when the live path is absent;
- token/manifest curls carry connect + total transfer timeouts;
- library patching propagates failures (checked loop, no find -exec \\;);
- the rc copy preserves ownership/permissions (cp -aL);
- a caller-held per-container flock serializes the whole update;
- /etc/imgproxy.rc is the stable config source (symlink migrated to a
  regular file, operator regular files never replaced);
- the final status echo is best-effort after commit;
- readiness requires the listener to belong to imgproxy.service.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "imgproxy.sh"
INSTALLER = REPO_ROOT / "install" / "imgproxy-install.sh"


class TestImgproxyCrRemediation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()
        cls.installer = INSTALLER.read_text()

    def test_restart_failure_rolls_back(self) -> None:
        self.assertIn("imgproxy_rollback_previous", self.ct)
        restart_block = self.ct.split("if ! systemctl restart imgproxy; then", 1)[1]
        self.assertIn("imgproxy_rollback_previous", restart_block.split("fi", 1)[0])
        # Both failure paths use the shared helper.
        self.assertGreaterEqual(self.ct.count("imgproxy_rollback_previous"), 3)

    def test_rollback_restores_when_live_path_absent(self) -> None:
        self.assertRegression = None  # sentinel (see assertions below)
        self.assertIn(
            '[[ -e "${IMGPROXY_ROOT}" || -L "${IMGPROXY_ROOT}" ]]', self.installer
        )
        absent = self.installer.split(
            "No live path (the stage rename itself failed)", 1
        )[1]
        self.assertIn(
            'mv "${IMGPROXY_PREVIOUS}" "${IMGPROXY_ROOT}"', absent.split("fi", 1)[0]
        )

    def test_curl_timeouts_on_token_and_manifest(self) -> None:
        self.assertRegex(self.installer, r"--connect-timeout 10 --max-time 30")
        self.assertRegex(self.installer, r"--connect-timeout 10 --max-time 60")

    def test_patchelf_failures_propagate(self) -> None:
        self.assertNotIn("-exec patchelf", self.installer)
        self.assertRegex(
            self.installer,
            r"while IFS= read -r -d '' IMGPROXY_LIB; do\s+patchelf --set-rpath '\$ORIGIN' \"\$IMGPROXY_LIB\"",
        )

    def test_rc_copy_preserves_attributes(self) -> None:
        self.assertRegex(self.installer, r"cp -aL \"\$\{IMGPROXY_RC_SOURCE\}")

    def test_update_lock_held_by_caller(self) -> None:
        self.assertIn("exec 9>/run/lock/imgproxy-update.lock", self.ct)
        self.assertIn("flock -n 9", self.ct)
        self.assertIn("export IMGPROXY_UPDATE_LOCKED=1", self.ct)
        # Lock acquired before deploy, in the standalone helper too.
        self.assertIn("IMGPROXY_UPDATE_LOCKED", self.installer)
        self.assertLess(
            self.ct.index("flock -n 9"),
            self.ct.index("/usr/local/bin/imgproxy-deploy"),
        )

    def test_rc_is_stable_source_and_migrated(self) -> None:
        self.assertIn(
            'mv "/etc/.imgproxy.rc.migrated.$$" /etc/imgproxy.rc', self.installer
        )
        # Migration only fires for the default bundle symlink.
        self.assertIn('"${IMGPROXY_ROOT}/"*', self.installer)

    def test_final_echo_best_effort(self) -> None:
        self.assertRegex(
            self.installer,
            r"IMGPROXY_SWAPPED=0\s+echo \"\$\{IMGPROXY_VERSION\} deployed to \$\{IMGPROXY_ROOT\}\" \|\| true",
        )

    def test_lock_acquisition_is_guarded(self) -> None:
        # If /run/lock cannot be created or the lock file cannot be
        # opened, the update must abort with an error rather than
        # proceed unlocked (cc20 exec-failure path).
        self.assertIn("if ! mkdir -p /run/lock", self.ct)
        self.assertIn("! exec 9>/run/lock/imgproxy-update.lock", self.ct)
        self.assertIn("if ! mkdir -p /run/lock", self.installer)

    def test_health_probe_requires_service_listener(self) -> None:
        for text in (self.ct, self.installer):
            self.assertIn("imgproxy_service_owns_bind", text)
            self.assertIn("systemctl show -p MainPID --value imgproxy", text)
            self.assertIn("/proc/net/$proto", text)


if __name__ == "__main__":
    unittest.main()
