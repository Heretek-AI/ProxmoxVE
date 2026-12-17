#!/usr/bin/env python3
"""Regression tests for the manual-only upstream sync workflow.

The detached fork retired the daily sync schedule and the inherited
PR probe; the workflow stays dispatch-only with a PAT_WORKFLOW preflight
so an unset secret fails before any checkout or upstream fetch.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "heretek-upstream-sync.yml"


class UpstreamSyncProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.text = WORKFLOW_PATH.read_text(encoding="utf-8")

    def test_manual_only_triggers(self):
        self.assertIn("workflow_dispatch:", self.text)
        self.assertIsNone(re.search(r"(?m)^\s*schedule:", self.text))
        self.assertIsNone(re.search(r"(?m)^\s*push:", self.text))
        self.assertIsNone(re.search(r"(?m)^\s*pull_request:", self.text))

    def test_pat_preflight_fails_closed(self):
        self.assertIn("PAT_WORKFLOW: ${{ secrets.PAT_WORKFLOW }}", self.text)
        self.assertIn('if [ -z "$PAT_WORKFLOW" ]; then', self.text)
        self.assertIn("The PAT_WORKFLOW secret is not set", self.text)

    def test_upstream_merge_is_manual_and_reviewable(self):
        self.assertIn("UPSTREAM: community-scripts/ProxmoxVE", self.text)
        self.assertIn("gh pr create --base main --head \"$SYNC_BRANCH\"", self.text)
        self.assertIn("git push --force origin \"$SYNC_BRANCH\"", self.text)


if __name__ == "__main__":
    unittest.main()
