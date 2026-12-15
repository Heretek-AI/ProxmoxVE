#!/usr/bin/env python3
"""Regression tests for the Mautic LXC installer (PR #735).

CodeRabbit threads covered:

- ``mautic:update:apply`` must carry ``--force`` in the noninteractive
  update flow: pinned Mautic 7.3.0 asks a confirmation question whose
  default is ``false`` before applying (ApplyUpdatesCommand
  ``startUpgrade``), and ``--no-interaction`` takes that default and
  aborts. The ``--finish`` call (``finishUpgrade``, no confirmation)
  must not gain ``--force``.
- Installer bootstrap header carries the Heretek
  ``COMMUNITY_SCRIPTS_URL`` default while retaining the guest
  ``FUNCTIONS_FILE_PATH`` contract (ct-style ``core/build.func`` loads
  must not be copied into the guest script).
- The cron log ``/var/log/mautic-cron.log`` must be created with
  ``www-data`` ownership before the cron file is written, or the
  redirection as ``www-data`` fails on root-owned ``/var/log`` and the
  jobs never run.
- Same-class fix as sibling installers: the ct missing-installation
  branch exits 1 instead of a bare ``exit`` after ``msg_error``.
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "mautic-install.sh"
CT_PATH = REPO_ROOT / "ct" / "mautic.sh"


def console_lines(ct_text: str) -> list[str]:
    return [l for l in ct_text.splitlines() if "bin/console" in l]


class MauticStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_apply_carries_force_finish_does_not(self):
        lines = console_lines(self.ct)
        apply_lines = [
            l for l in lines if "mautic:update:apply" in l and "--finish" not in l
        ]
        finish_lines = [l for l in lines if "mautic:update:apply --finish" in l]
        self.assertEqual(len(apply_lines), 1, lines)
        self.assertIn("--force", apply_lines[0])
        self.assertIn("--no-interaction", apply_lines[0])
        self.assertEqual(len(finish_lines), 1, lines)
        self.assertNotIn("--force", finish_lines[0])
        # Failure handler stays on the apply call.
        idx = self.ct.index(apply_lines[0])
        self.assertIn("Failed to apply", self.ct[idx : idx + 300])

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)
        # The guest-only FUNCTIONS_FILE_PATH load is the documented
        # installer exception to the host-side ct bootstrap rule, not an
        # oversight: build functions must not be sourced in the guest.
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_cron_log_created_www_data_before_cron_file(self):
        log_at = self.install.index("touch /var/log/mautic-cron.log")
        own_at = self.install.index("chown www-data:www-data /var/log/mautic-cron.log")
        cron_at = self.install.index("cat <<'EOF' >/etc/cron.d/mautic")
        self.assertLess(log_at, own_at)
        self.assertLess(own_at, cron_at)
        self.assertIn("chmod 640 /var/log/mautic-cron.log", self.install)

    def test_ct_bootstrap_header_is_fixed_three_lines(self):
        # AGENTS.md: first three lines after the shebang are fixed
        # (COMMUNITY_SCRIPTS_URL default, then the two core loads).
        # No ShellCheck directive may be interleaved between them;
        # CI excludes SC1090 for this dynamic-source pattern.
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="'), lines[2])
        self.assertIn("core/build.func", lines[2])
        self.assertTrue(lines[3].startswith('source "$_cs_boot"'), lines[3])

    def test_ct_missing_installation_exits_failure(self):
        block = self.ct.index("No ${APP} Installation Found!")
        snippet = self.ct[block : block + 200]
        self.assertIn("exit 1", snippet)
        self.assertNotRegex(snippet, r"(?m)^\s*exit\s*$")


class MauticCronLogBlockTests(unittest.TestCase):
    """Run the cron-log creation block against a temp log path.

    ``chown`` is stubbed: the default unit runner is non-root, so a real
    ``chown www-data:...`` cannot succeed there (and fails outright on
    hosts where www-data exists but the runner is unprivileged). The
    stub records its arguments so the test verifies the ownership
    command the installer issues without requiring root. Real
    cross-user ownership validation belongs in a privileged
    integration test, not this unit suite.
    """

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        start = cls.install.index("touch /var/log/mautic-cron.log")
        end = cls.install.index("# Required Mautic cron jobs", start)
        cls.block = cls.install[cls.install.rindex("\n", 0, start) + 1 : end]

    def test_block_issues_www_data_chown_without_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            log = tmp_path / "mautic-cron.log"
            chown_log = tmp_path / "chown.args"
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            stub = bin_dir / "chown"
            stub.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> ' + f"'{chown_log}'\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            body = self.block.replace("/var/log/mautic-cron.log", str(log))
            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            result = subprocess.run(
                ["bash", "-c", body],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(log.exists())
            self.assertEqual(
                chown_log.read_text(encoding="utf-8").strip(),
                f"www-data:www-data {log}",
            )
            self.assertEqual(log.stat().st_mode & 0o777, 0o640)
            # Append as the cron shell would (same owner) must succeed.
            with open(log, "a", encoding="utf-8") as fh:
                fh.write("probe\n")


if __name__ == "__main__":
    unittest.main()
