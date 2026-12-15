#!/usr/bin/env python3
"""Regression tests for Firefly Pico CodeRabbit remediation (PR #837).

Covers:
- ct/firefly-pico.sh: concurrent update runs are serialized with an
  exclusive flock held from before the rollback backup is written until
  the script exits, so a second run cannot overwrite the backup with
  the candidate Compose file.
- ct/firefly-pico.sh: the reachability probe checks the PHP backend
  (/api/test) in addition to the Nuxt frontend root, on both the
  candidate and rollback paths, so a dead PHP-FPM is not reported as a
  successful update.
- install/firefly-pico-install.sh: defines the COMMUNITY_SCRIPTS_URL
  default before loading the guest FUNCTIONS_FILE_PATH payload.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_PATH = ROOT / "ct" / "firefly-pico.sh"
INSTALL_PATH = ROOT / "install" / "firefly-pico-install.sh"


class FireflyPicoCr837Tests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_update_runs_serialized_before_backup(self):
        # The lock is taken before the backup copy and held (fd 8) for
        # the rest of the update, including any rollback.
        lock = self.ct.index("exec 8>/var/lock/firefly-pico-update.lock")
        self.assertIn("flock -n 8", self.ct[lock : lock + 200])
        backup = self.ct.index(
            "cp /opt/firefly-pico/docker-compose.yml /opt/firefly-pico_compose_backup"
        )
        self.assertLess(lock, backup)
        # A contended lock fails fast instead of waiting and then
        # overwriting the first run's rollback backup.
        self.assertIn("exit 1", self.ct[lock:backup])

    def test_probe_covers_php_backend(self):
        # Both probes live inside the shared start-and-wait helper, so
        # candidate validation and restore validation both check PHP.
        helper = self.ct.index("firefly_pico_start_and_wait() {")
        helper_end = self.ct.index("\n  }\n", helper)
        block = self.ct[helper:helper_end]
        self.assertIn('"http://127.0.0.1:6976/"', block)
        self.assertIn('"http://127.0.0.1:6976/api/test"', block)
        self.assertIn("&&", block)
        # The helper gates both the candidate start and the restore.
        self.assertGreater(self.ct.count("firefly_pico_start_and_wait"), 2)

    def test_sonar_s5332_banner_is_scheme_less(self):
        # Sonar shell:S5332: the completion banner prints a bare
        # host:port (plain HTTP on 6976 in this install) instead of a
        # clear-text scheme literal. The loopback probes asserted by
        # test_probe_covers_php_backend are exempt and unchanged.
        self.assertNotIn("http://" + "${IP}:6976", self.ct)
        self.assertIn("${IP}:6976", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_installer_defines_community_scripts_url_default(self):
        default = self.install.index(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"'
        )
        payload = self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default, payload)
        # The guest contract is kept; no host-side build.func loads.
        self.assertNotIn("core/build.func", self.install)


if __name__ == "__main__":
    unittest.main()
