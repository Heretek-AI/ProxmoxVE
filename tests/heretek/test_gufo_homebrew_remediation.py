#!/usr/bin/env python3
"""Regression tests for PR #48 remediation (CodeRabbit threads)."""
from __future__ import annotations
import re, unittest
from pathlib import Path
REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "gufo-install.sh"
CT = REPO_ROOT / "ct" / "gufo.sh"

class HomebrewRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")

    def test_homebrew_branch_requires_gufo_package_installed(self):
        self.assertIn("brew list heretek-ai/tap/gufo", self.ct)
        guard = self.ct.index("brew list heretek-ai/tap/gufo")
        self.assertLess(guard, self.ct.index("Updating ${APP} via Homebrew"))
        # legacy gufo-build path still reachable after the brew guard
        self.assertLess(guard, self.ct.index("gufo-build"))

    def test_brew_update_failure_not_swallowed(self):
        brew_block = self.ct[self.ct.index("brew list"):self.ct.index("Restarting Service")]
        self.assertNotRegex(brew_block, r"brew update.*\|\| true|brew upgrade.*\|\| true")
        self.assertIn("msg_error", brew_block)
        self.assertIn("exit 1", brew_block)

    def test_render_group_clash_fails_loudly(self):
        # existing render group with different GID must error, not || true swallow
        self.assertNotRegex(self.install, r"groupadd.*\|\| true")
        self.assertIn("getent group render", self.install)
        render_block = self.install[self.install.index("renderD128"):self.install.index("Installing Homebrew")]
        self.assertIn("msg_error", render_block)
        self.assertIn("exit 1", render_block)

    def test_both_qwen_shards_downloaded(self):
        self.assertIn("00002-of-00002.gguf", self.install)
        self.assertIn("GUFO_MODEL_URL2", self.install)
        fetch = self.install[self.install.index("gufo-model-fetch"):]
        self.assertIn("GUFO_MODEL", fetch)
        self.assertIn("GUFO_MODEL_URL2", fetch)

if __name__ == "__main__":
    unittest.main()
