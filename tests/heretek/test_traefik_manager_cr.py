#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #720 (Traefik Manager).

1. ct/traefik-manager.sh checked out "v${CHECK_UPDATE_RELEASE}", but the
   core check_for_gh_release already sets CHECK_UPDATE_RELEASE to the raw
   release tag (e.g. v1.2.4), so updates requested vv1.2.4 and could never
   deploy. The tag must be passed unchanged, and the recorded version
   marker must match the installer's format (leading v stripped).
2. TRAEFIK_API_URL/CONFIG_PATH are Environment= entries in the service
   unit; editing the unit and running only `systemctl restart` keeps the
   loaded unit definition. Instructions must say daemon-reload first.
3. On a fresh container the traefik-manager user cannot create
   /opt/traefik-manager under root-owned /opt, so the initial git clone
   failed with Permission denied. The installer must create the checkout
   directory owned by the service user before cloning as that user.
4. ct/traefik-manager.sh recorded the new version marker immediately
   after checkout, before dependencies, assets and the service restart.
   A failure in any of those steps left the marker at the new version,
   so the next run treated the unfinished update as already applied.
   The marker must only be written after the whole update succeeds.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "traefik-manager.sh"
INSTALL_PATH = REPO_ROOT / "install" / "traefik-manager-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "traefik-manager.json"


def extract_update_script(ct_text: str) -> str:
    match = re.search(r"(function update_script\(\) \{.*?\n\})", ct_text, re.S)
    if not match:
        raise AssertionError("update_script() not found in ct/traefik-manager.sh")
    return match.group(1)


HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
export ROOT="__ROOT__"
APP="Traefik Manager"
HOME="__HOME__"
CHECK_UPDATE_RELEASE=""
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO: $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
check_for_gh_release() {
  echo "check_for_gh_release $*" >>"$CALL_LOG"
  CHECK_UPDATE_RELEASE="v1.2.4"
  return 0
}
runuser() {
  echo "runuser $*" >>"$CALL_LOG"
  if [[ -n "${FAKE_FAIL:-}" && "$*" == *"$FAKE_FAIL"* ]]; then
    return 1
  fi
  return 0
}
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  if [[ -n "${FAKE_FAIL:-}" && "$*" == *"$FAKE_FAIL"* ]]; then
    return 1
  fi
  return 0
}
"""


class UpdateScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.root = base / "root"
        self.home = base / "home"
        self.home.mkdir()
        (self.root / "opt" / "traefik-manager" / ".git").mkdir(parents=True)
        self.call_log = base / "calls.log"
        self.call_log.touch()
        harness = (
            HARNESS.replace("__CALL_LOG__", str(self.call_log))
            .replace("__ROOT__", str(self.root))
            .replace("__HOME__", str(self.home))
        )
        body = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        body = body.replace("/opt/traefik-manager", f"{self.root}/opt/traefik-manager")
        script = base / "run-update.sh"
        script.write_text(
            "#!/usr/bin/env bash\nset -e\n"
            + harness
            + "\n"
            + body
            + "\nupdate_script\n",
            encoding="utf-8",
        )
        self.script = script

    def run_update(self, env_extra=None):
        env = dict(os.environ)
        env.pop("FAKE_FAIL", None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )

    def test_checkout_uses_raw_release_tag_without_extra_v(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.call_log.read_text(encoding="utf-8")
        self.assertIn("checkout --quiet v1.2.4", calls)
        self.assertNotIn("vv1.2.4", calls)

    def test_version_marker_matches_installer_format(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        marker = (self.home / ".traefik-manager").read_text(encoding="utf-8")
        self.assertEqual(marker, "1.2.4\n")

    def test_failed_dependency_install_keeps_previous_version_marker(self):
        marker = self.home / ".traefik-manager"
        marker.write_text("1.1.0\n", encoding="utf-8")
        result = self.run_update({"FAKE_FAIL": "pip install"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "checkout --quiet v1.2.4", self.call_log.read_text(encoding="utf-8")
        )
        self.assertEqual(marker.read_text(encoding="utf-8"), "1.1.0\n")

    def test_failed_service_restart_keeps_previous_version_marker(self):
        marker = self.home / ".traefik-manager"
        marker.write_text("1.1.0\n", encoding="utf-8")
        result = self.run_update({"FAKE_FAIL": "restart traefik-manager"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(marker.read_text(encoding="utf-8"), "1.1.0\n")


class InstallScriptTests(unittest.TestCase):
    def setUp(self):
        self.text = INSTALL_PATH.read_text(encoding="utf-8")

    def test_checkout_dir_created_for_service_user_before_clone(self):
        mkdir_at = self.text.index(
            "install -d -o traefik-manager -g traefik-manager /opt/traefik-manager"
        )
        clone_at = self.text.index("git clone", mkdir_at)
        self.assertLess(mkdir_at, clone_at)
        # The clone itself must stay unprivileged (run as the service user).
        clone_line = self.text[self.text.rindex("\n", 0, clone_at) : clone_at]
        self.assertIn("runuser -u traefik-manager", clone_line)


class CatalogTests(unittest.TestCase):
    def test_unit_edit_instructions_include_daemon_reload(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = [note["text"] for note in data["notes"]]
        joined = " ".join(notes)
        self.assertGreaterEqual(
            joined.count(
                "systemctl daemon-reload && systemctl restart traefik-manager"
            ),
            2,
        )
        for note in notes:
            if "systemctl restart traefik-manager" in note:
                self.assertIn("daemon-reload", note)

    def test_ct_completion_hint_includes_daemon_reload(self):
        text = CT_PATH.read_text(encoding="utf-8")
        self.assertIn(
            "systemctl daemon-reload && systemctl restart traefik-manager", text
        )


if __name__ == "__main__":
    unittest.main()
