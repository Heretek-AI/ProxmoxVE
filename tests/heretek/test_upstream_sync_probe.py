#!/usr/bin/env python3
"""Regression tests for the CodeRabbit thread on PR #728 (sync probe).

The PAT_WORKFLOW probe in heretek-upstream-sync.yml captured neither
stdout nor stderr of the POST that creates a throwaway ref: on failure it
discarded the diagnostic and always claimed "git push would fail with
403" + token-replacement guidance, even for network/API errors. The
probe must keep the API diagnostic, report a generic probe failure
unless the response confirms a permission denial (HTTP 403 with a
permission-related message), and keep the token guidance only for
confirmed permission failures.
"""

from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "heretek-upstream-sync.yml"


def extract_probe_block(workflow_text: str) -> str:
    start = workflow_text.index("        run: |")
    end = workflow_text.index("      - uses: actions/checkout@")
    return workflow_text[start:end]


def dedent_block(block: str) -> str:
    lines = block.splitlines()
    lines = lines[1:]  # drop the 'run: |' line itself
    stripped = [ln[10:] if ln.startswith(" " * 10) else ln for ln in lines]
    return "\n".join(stripped) + "\n"


FAKE_GH = r"""#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
mode = os.environ.get("FAKE_GH_MODE", "ok")
with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write("gh " + " ".join(args) + "\n")
if args[:1] == ["api"] and "user" in args:
    print("testuser")
    sys.exit(0)
if args[:1] == ["api"] and "-X" in args:
    method = args[args.index("-X") + 1]
    if method == "POST":
        if mode == "ok":
            print('{"ref":"refs/heads/probe"}')
            sys.exit(0)
        if mode == "perm":
            sys.stderr.write(
                '{"message":"Resource not accessible by integration",'
                '"status":"403"}\n'
                "gh: Resource not accessible by integration (HTTP 403)\n"
            )
            sys.exit(1)
        if mode == "401":
            sys.stderr.write(
                '{"message":"Bad credentials","status":"401"}\n'
                "gh: Bad credentials (HTTP 401)\n"
            )
            sys.exit(1)
        if mode == "network":
            sys.stderr.write(
                "dial tcp: lookup api.github.com: no such host\n"
                "gh: timeout\n"
            )
            sys.exit(1)
        if mode == "403-other":
            sys.stderr.write(
                '{"message":"API rate limit exceeded","status":"403"}\n'
                "gh: API rate limit exceeded (HTTP 403)\n"
            )
            sys.exit(1)
    if method == "DELETE":
        sys.exit(0)
sys.exit(0)
"""


class UpstreamSyncProbeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        gh = self.bin_dir / "gh"
        gh.write_text(FAKE_GH, encoding="utf-8")
        gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
        self.log = root / "gh.log"
        self.log.write_text("", encoding="utf-8")
        block = dedent_block(
            extract_probe_block(WORKFLOW_PATH.read_text(encoding="utf-8"))
        )
        self.script = root / "probe.sh"
        self.script.write_text(block, encoding="utf-8")

    def run_probe(self, mode):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["PAT_WORKFLOW"] = "fake-token"
        env["FAKE_GH_MODE"] = mode
        env["FAKE_GH_LOG"] = str(self.log)
        env["GITHUB_REPOSITORY"] = "Heretek-AI/ProxmoxVE"
        env["GITHUB_RUN_ID"] = "12345"
        env["GITHUB_RUN_ATTEMPT"] = "1"
        env["GITHUB_SHA"] = "abc123"
        return subprocess.run(
            ["bash", str(self.script)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_success_path(self):
        result = self.run_probe("ok")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("can write refs", result.stdout + result.stderr)
        log = self.log.read_text(encoding="utf-8")
        self.assertIn("POST", log)
        self.assertIn("DELETE", log)

    def test_network_failure_preserves_diagnostic_without_403_claim(self):
        result = self.run_probe("network")
        self.assertNotEqual(result.returncode, 0)
        combined = result.stdout + result.stderr
        self.assertIn("no such host", combined)
        self.assertNotIn("403", combined)
        self.assertNotIn("Recreate the fine-grained token", combined)
        self.assertRegex(combined, r"probe failed|Probe failed")

    def test_bad_credentials_preserves_diagnostic_without_403_claim(self):
        result = self.run_probe("401")
        self.assertNotEqual(result.returncode, 0)
        combined = result.stdout + result.stderr
        self.assertIn("Bad credentials", combined)
        self.assertNotIn("git push would fail with 403", combined)
        self.assertNotIn("Recreate the fine-grained token", combined)

    def test_confirmed_permission_denial_keeps_token_guidance(self):
        result = self.run_probe("perm")
        self.assertNotEqual(result.returncode, 0)
        combined = result.stdout + result.stderr
        self.assertIn("403", combined)
        self.assertIn("permission", combined.lower())
        self.assertIn("Recreate the fine-grained token", combined)

    def test_403_without_permission_message_is_generic(self):
        result = self.run_probe("403-other")
        self.assertNotEqual(result.returncode, 0)
        combined = result.stdout + result.stderr
        self.assertIn("rate limit", combined)
        self.assertNotIn("git push would fail with 403", combined)
        self.assertNotIn("Recreate the fine-grained token", combined)


if __name__ == "__main__":
    unittest.main()
