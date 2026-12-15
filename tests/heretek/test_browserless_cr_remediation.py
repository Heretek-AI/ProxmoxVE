#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #856 (Browserless).

1. The catalog told operators to set DEFAULT_TIMEOUT, which
   Browserless v2.66.0 does not read (it reads TIMEOUT, then
   CONNECTION_TIMEOUT; the value is in milliseconds).
2. The update helper's no-op guard compared only the compose.yaml
   image reference plus endpoint health. An update that died after
   the compose edit but before the restart left the previous
   container serving, and a retry then reported the new version
   installed while the old one still ran. The guard must compare
   the running container's image reference with the requested one.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "browserless-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "browserless.json"

PINNED_DIGEST = (
    "sha256:8682b53d1709109055daa0a9f55e3d9253210c902749d696469ed90fcf357429"
)

HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
docker() {
  echo "docker $*" >>"$CALL_LOG"
  if [[ "${1:-}" == "inspect" ]]; then
    printf '%s\n' "${FAKE_RUNNING_IMAGE:-}"
    return 0
  fi
  return "${FAKE_PULL_RC:-0}"
}
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  if [[ "${1:-}" == "is-active" ]]; then return "${FAKE_ACTIVE_RC:-0}"; fi
  return 0
}
curl() {
  echo "curl $*" >>"$CALL_LOG"
  return "${FAKE_CURL_RC:-0}"
}
"""


def extract_helper(install_text: str) -> str:
    start = install_text.index("cat <<'UPDATE_EOF' >/usr/local/bin/browserless-update")
    end = install_text.index("\nUPDATE_EOF\n", start)
    lines = install_text[start:end].splitlines()
    # Drop the cat opener line; the rest is the helper script body.
    return "\n".join(lines[1:]) + "\n"


class HelperNoOpGuardTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.app_dir = base / "opt" / "browserless"
        self.app_dir.mkdir(parents=True)
        (self.app_dir / ".env").write_text(
            "TOKEN=unittest-fake-token\n", encoding="utf-8"
        )
        self.compose = self.app_dir / "compose.yaml"
        self.call_log = base / "calls.log"
        self.call_log.touch()
        helper = extract_helper(INSTALL_PATH.read_text(encoding="utf-8"))
        helper = helper.replace("/opt/browserless", str(self.app_dir))
        harness = HARNESS.replace("__CALL_LOG__", str(self.call_log))
        script = base / "browserless-update"
        script.write_text("#!/usr/bin/env bash\n" + harness + helper, encoding="utf-8")
        self.script = script

    def run_helper(self, version, compose_image, env_extra=None):
        self.compose.write_text(
            "services:\n  browserless:\n    image: " + compose_image + "\n",
            encoding="utf-8",
        )
        self.call_log.write_text("", encoding="utf-8")
        env = dict(os.environ)
        for key in (
            "FAKE_RUNNING_IMAGE",
            "FAKE_ACTIVE_RC",
            "FAKE_CURL_RC",
            "FAKE_PULL_RC",
        ):
            env.pop(key, None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["/bin/bash", str(self.script), version],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def test_retry_redeploys_when_running_image_is_previous_version(self):
        result = self.run_helper(
            "2.67.0",
            "ghcr.io/browserless/chromium:v2.67.0",
            {"FAKE_RUNNING_IMAGE": "ghcr.io/browserless/chromium:v2.66.0"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("already installed", result.stdout)
        self.assertIn("Updated Browserless to v2.67.0", result.stdout)
        calls = self.calls()
        self.assertIn("docker compose pull", calls)
        self.assertIn("systemctl restart browserless", calls)

    def test_noop_preserved_when_running_image_matches(self):
        result = self.run_helper(
            "2.67.0",
            "ghcr.io/browserless/chromium:v2.67.0",
            {"FAKE_RUNNING_IMAGE": "ghcr.io/browserless/chromium:v2.67.0"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already installed and healthy", result.stdout)
        self.assertNotIn("docker compose pull", self.calls())

    def test_noop_preserved_for_digest_pinned_running_image(self):
        result = self.run_helper(
            "2.66.0",
            f"ghcr.io/browserless/chromium:v2.66.0@{PINNED_DIGEST}",
            {
                "FAKE_RUNNING_IMAGE": (
                    f"ghcr.io/browserless/chromium:v2.66.0@{PINNED_DIGEST}"
                )
            },
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already installed and healthy", result.stdout)
        self.assertNotIn("docker compose pull", self.calls())

    def test_unknown_running_image_redeploys_instead_of_noop(self):
        result = self.run_helper(
            "2.67.0",
            "ghcr.io/browserless/chromium:v2.67.0",
            {"FAKE_RUNNING_IMAGE": ""},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("already installed", result.stdout)
        self.assertIn("docker compose pull", self.calls())


class CatalogTests(unittest.TestCase):
    def test_timeout_variable_is_the_supported_one(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(note["text"] for note in data["notes"])
        self.assertNotIn("DEFAULT_TIMEOUT", notes)
        self.assertIn("TIMEOUT", notes)
        self.assertIn("milliseconds", notes)


class SyntaxTests(unittest.TestCase):
    def test_installer_and_helper_parse(self):
        result = subprocess.run(
            ["/bin/bash", "-n", str(INSTALL_PATH)],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        helper = extract_helper(INSTALL_PATH.read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "helper.sh"
            script.write_text(helper, encoding="utf-8")
            result = subprocess.run(
                ["/bin/bash", "-n", str(script)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
