#!/usr/bin/env python3
"""Regression tests for the shift-left CI items (Phase 1, items 5+7+8).

Covered, with the actual shipped scripts executed (not copies):

* Static gates hermetically reruns the heretek suite under
  ``env -i`` with ``TMPDIR=/tmp`` (an i2pd harness bug passed locally,
  where TMPDIR is outside /tmp, but failed in CI for weeks).
* The lefthook ``typos`` job fails closed by default when typos is
  missing (``LEFTHOOK_STRICT`` unset or ``!=0``, which also covers
  ``CI=true`` and ``LEFTHOOK_STRICT=1``), skips with WARN only under the
  explicit local opt-out ``LEFTHOOK_STRICT=0``, and invokes typos when
  it is present. CI installs a pinned, checksum-verified typos +
  lefthook (heretek-pr-checks.yml) so the fail-closed branch cannot
  fire on a missing binary in CI.
* ``main-health.yml`` is an hourly + dispatch alerter on main using only
  GITHUB_TOKEN, least-privilege permissions, and a single deduped
  tracking issue (label ``main-health`` + title marker): comment on
  repeat failure, create when absent, close on green. The
  open/update/close block is executed here against a fake ``gh``.
* ``heretek-upstream-workflows.yml`` exempts main-health.yml from the
  workflow disabler, or it would disable itself after merging.
"""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"

HERMETIC_COMMAND = (
    'env -i PATH="$PATH" HOME="$HOME" TMPDIR=/tmp '
    "python3 -B -m unittest discover -s tests/heretek"
)


def extract_run_block(text: str, marker: str) -> str:
    """Return the dedented ``run: |`` block following ``marker``."""
    start = text.index(marker)
    run_at = text.index("run: |", start)
    lines = text[run_at:].splitlines()[1:]
    indent = None
    for line in lines:
        if line.strip():
            indent = len(line) - len(line.lstrip(" "))
            break
    if indent is None:
        raise AssertionError(f"empty run block after {marker!r}")
    collected = []
    for line in lines:
        if not line.strip():
            collected.append("")
            continue
        if len(line) - len(line.lstrip(" ")) < indent:
            break
        collected.append(line[indent:])
    return "\n".join(collected).rstrip("\n") + "\n"


def write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


FAKE_GH = f"""#!{sys.executable}
import os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write("gh " + " ".join(args) + "\\n")
if args[:1] == ["label"]:
    sys.exit(0)
if args[:2] == ["issue", "list"]:
    existing = os.environ.get("FAKE_EXISTING", "")
    if existing:
        print(existing)
    sys.exit(0)
sys.exit(0)
"""

FAKE_GIT = f"""#!{sys.executable}
import sys
if sys.argv[1:] == ["rev-parse", "HEAD"]:
    print("abc123deadbeef")
    sys.exit(0)
sys.exit(0)
"""

FAKE_TYPOS = f"""#!{sys.executable}
import os, sys
with open(os.environ["FAKE_TYPOS_LOG"], "a", encoding="utf-8") as fh:
    fh.write("typos " + " ".join(sys.argv[1:]) + "\\n")
print("fake typos ok")
"""


class CiWorkflowMarkerTests(unittest.TestCase):
    def test_static_gates_has_hermetic_rerun_after_normal_run(self):
        text = (WORKFLOWS / "heretek-script-test.yml").read_text(encoding="utf-8")
        normal = "python3 -B -m unittest discover -s tests/heretek -p 'test_*.py' -v"
        self.assertIn(normal, text)
        self.assertIn(HERMETIC_COMMAND, text)
        self.assertGreater(text.index(HERMETIC_COMMAND), text.index(normal))

    def test_pr_checks_installs_pinned_typos_and_runs_lefthook_job(self):
        text = (WORKFLOWS / "heretek-pr-checks.yml").read_text(encoding="utf-8")
        for marker in (
            "TYPOS_VERSION: v1.53.0",
            "TYPOS_SHA256: e9f7ad767336661a22b4977e929bdb8fef3d3d1ddb630e0cace651058e762681",
            "LEFTHOOK_VERSION: v2.2.4",
            "sha256sum -c -",
            "--proto '=https'",
            "typos --version",
            "lefthook --version",
            "lefthook run pre-commit --job typos",
            "--diff-filter=AMR",
            # NUL-delimited filenames: quoted (non-ASCII/quote) names from
            # a plain --name-only would fail the `-f` test and be dropped.
            "--name-only -z",
            "mapfile -d '' -t changed",
            # Full-version comment for the pinned checkout SHA (v5.1.0)
            # and no persisted credentials (this job never pushes).
            "actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0",
            "persist-credentials: false",
            "HEAD^2",
            "HEAD^1",
            'git merge-base "$BASE_SHA" HEAD',
        ):
            self.assertIn(marker, text)
        # Independent-fork rewrite retires the upstream-files lockout.
        self.assertNotIn("name: Upstream files untouched", text)

    def test_main_health_shape_and_token_only(self):
        text = (WORKFLOWS / "main-health.yml").read_text(encoding="utf-8")
        for marker in (
            'cron: "17 * * * *"',
            "workflow_dispatch:",
            "contents: read",
            "issues: write",
            "secrets.GITHUB_TOKEN",
            "actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0",
            "persist-credentials: false",
            "ref: main",
            "python3 -B -m unittest discover -s tests/heretek",
            "main-health: main is red",
            'label="main-health"',
            "gh issue list",
            "gh issue comment",
            "gh issue create",
            "gh issue close",
            "FAIL|ERROR",
        ):
            self.assertIn(marker, text)
        # The word may appear in a comment explaining it is NOT used; the
        # secret itself must never be referenced.
        self.assertNotIn("secrets.PAT_WORKFLOW", text)

    def test_upstream_workflow_disabler_exempts_main_health(self):
        # The detached fork removed the upstream workflow disabler and the
        # inherited upstream workflows; only Heretek-owned workflows remain.
        self.assertFalse((WORKFLOWS / "heretek-upstream-workflows.yml").exists())
        self.assertTrue((WORKFLOWS / "main-health.yml").is_file())
        for path in WORKFLOWS.glob("*.y*ml"):
            self.assertTrue(
                path.name.startswith("heretek-") or path.name == "main-health.yml",
                path.name,
            )


class LefthookTyposBehaviourTests(unittest.TestCase):
    """Execute the shipped lefthook typos run block under controlled env."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        lefthook_text = (REPO_ROOT / "lefthook.yml").read_text(encoding="utf-8")
        block = extract_run_block(lefthook_text, "- name: typos")
        self.staged = self.root / "staged.txt"
        self.staged.write_text("clean wording\n", encoding="utf-8")
        self.script = self.root / "typos-job.sh"
        self.script.write_text(
            block.replace("{staged_files}", str(self.staged)), encoding="utf-8"
        )
        self.empty_bin = self.root / "empty-bin"
        self.empty_bin.mkdir()
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        write_executable(self.bin_dir / "typos", FAKE_TYPOS)
        self.typos_log = self.root / "typos.log"
        self.typos_log.write_text("", encoding="utf-8")

    def run_job(self, env):
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def assert_missing_typos_fails_closed(self, env):
        result = self.run_job(env)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, output)
        self.assertIn("WARN: typos not installed", output)
        self.assertIn("ERROR: required tool missing", output)
        self.assertIn("LEFTHOOK_STRICT=0", output)

    def test_missing_typos_fails_closed_by_default_without_ci(self):
        # Fleet-sync (Heretek-AI/.github@d83e83a) flipped the missing-tool
        # policy: fail closed by default, local skip only via the explicit
        # LEFTHOOK_STRICT=0 opt-out. Regression for #1389.
        self.assert_missing_typos_fails_closed(
            {"PATH": str(self.empty_bin), "HOME": str(self.root)}
        )

    def test_missing_typos_fails_closed_in_ci(self):
        self.assert_missing_typos_fails_closed(
            {
                "PATH": str(self.empty_bin),
                "HOME": str(self.root),
                "CI": "true",
            }
        )

    def test_missing_typos_fails_closed_in_strict_mode_without_ci(self):
        self.assert_missing_typos_fails_closed(
            {
                "PATH": str(self.empty_bin),
                "HOME": str(self.root),
                "LEFTHOOK_STRICT": "1",
            }
        )

    def test_missing_typos_skips_locally_with_strict_opt_out(self):
        env = {
            "PATH": str(self.empty_bin),
            "HOME": str(self.root),
            "LEFTHOOK_STRICT": "0",
        }
        result = self.run_job(env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("WARN: typos not installed", result.stdout + result.stderr)
        self.assertNotIn("ERROR: required tool missing", result.stdout + result.stderr)

    def test_present_typos_runs_in_ci(self):
        env = {
            "PATH": str(self.bin_dir),
            "HOME": str(self.root),
            "CI": "true",
            "FAKE_TYPOS_LOG": str(self.typos_log),
        }
        result = self.run_job(env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(str(self.staged), self.typos_log.read_text(encoding="utf-8"))


class MainHealthAlerterTests(unittest.TestCase):
    """Execute the shipped alerter block against a fake gh/git."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        workflow_text = (WORKFLOWS / "main-health.yml").read_text(encoding="utf-8")
        block = extract_run_block(
            workflow_text, "- name: Open or update tracking issue"
        )
        self.script = self.root / "alerter.sh"
        self.script.write_text(block, encoding="utf-8")
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        write_executable(self.bin_dir / "gh", FAKE_GH)
        write_executable(self.bin_dir / "git", FAKE_GIT)
        self.gh_log = self.root / "gh.log"
        self.gh_log.write_text("", encoding="utf-8")
        (self.root / "test-output.log").write_text(
            "....F\n"
            "======================================================================\n"
            "FAIL: test_red (test_example.ExampleTests)\n"
            "----------------------------------------------------------------------\n"
            "Ran 5 tests in 1.0s\n"
            "FAILED (failures=1)\n",
            encoding="utf-8",
        )

    def run_alerter(self, status, existing=""):
        env = {
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
            "HOME": str(self.root),
            "TEST_STATUS": status,
            "FAKE_GH_LOG": str(self.gh_log),
            "FAKE_EXISTING": existing,
            "GITHUB_SERVER_URL": "https://github.example",
            "GITHUB_REPOSITORY": "Heretek-AI/ProxmoxVE",
            "GITHUB_RUN_ID": "999",
        }
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            env=env,
            cwd=str(self.root),
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_failure_creates_issue_when_absent(self):
        result = self.run_alerter("fail")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        log = self.gh_log.read_text(encoding="utf-8")
        self.assertIn("issue create", log)
        self.assertIn("--label main-health", log)
        self.assertNotIn("issue close", log)
        body = (self.root / "issue-body.md").read_text(encoding="utf-8")
        self.assertIn("FAIL: test_red (test_example.ExampleTests)", body)
        self.assertIn("actions/runs/999", body)
        self.assertIn("abc123deadbeef", body)

    def test_failure_comments_existing_issue_instead_of_duplicating(self):
        result = self.run_alerter("fail", existing="42")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        log = self.gh_log.read_text(encoding="utf-8")
        self.assertIn("issue comment 42", log)
        self.assertNotIn("issue create", log)
        self.assertNotIn("issue close", log)

    def test_success_closes_existing_issue(self):
        result = self.run_alerter("pass", existing="42")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        log = self.gh_log.read_text(encoding="utf-8")
        self.assertIn("issue comment 42", log)
        self.assertIn("issue close 42", log)
        self.assertNotIn("issue create", log)

    def test_success_without_issue_is_quiet_noop(self):
        result = self.run_alerter("pass")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        log = self.gh_log.read_text(encoding="utf-8")
        self.assertNotIn("issue create", log)
        self.assertNotIn("issue comment", log)
        self.assertNotIn("issue close", log)


if __name__ == "__main__":
    unittest.main()
