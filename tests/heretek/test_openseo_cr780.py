"""Regression tests for OpenSEO CodeRabbit remediation (PR #780).

Covers: reinstall deriving the public bind from the preserved
``BETTER_AUTH_URL`` in ``.env``, Compose-compatible unquoting of
``OPENSEO_IMAGE``/``PORT``/``BETTER_AUTH_URL`` in the embedded updater,
and EXIT-trap rollback covering the ``.env``/compose writes.
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = ROOT / "install" / "openseo-install.sh"


class OpenSeoCr780Tests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_reinstall_derives_bind_from_preserved_env(self):
        self.assertIn("OPENSEO_EFFECTIVE_PUBLIC_URL", self.install)
        self.assertIn("OPENSEO_PRESERVED_AUTH_URL", self.install)
        self.assertLess(
            self.install.index("OPENSEO_EFFECTIVE_PUBLIC_URL"),
            self.install.index("sed -i 's|127.0.0.1:${PORT:-3001}:80|"),
        )

    def test_updater_unquotes_env_values(self):
        self.assertIn("env_value()", self.install)
        self.assertIn('current_image="$(env_value OPENSEO_IMAGE)"', self.install)
        self.assertIn('health_port="$(env_value PORT)"', self.install)
        self.assertIn('auth_url="$(env_value BETTER_AUTH_URL)"', self.install)
        # The operator-editable file must never be sourced as shell code.
        self.assertNotIn('source "$ENV_FILE"', self.install)
        self.assertNotIn('. "$ENV_FILE"', self.install)

    def test_exit_trap_rollback_covers_config_writes(self):
        self.assertIn("rollback_pending=1", self.install)
        self.assertIn("trap on_exit EXIT", self.install)
        self.assertLess(
            self.install.index("rollback_pending=1"),
            self.install.index("install -m 0644"),
        )
        self.assertIn("rollback_pending=0", self.install)


if __name__ == "__main__":
    unittest.main()
