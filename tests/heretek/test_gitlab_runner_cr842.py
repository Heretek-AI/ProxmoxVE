#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #842 (GitLab Runner).

Threads covered:
- Update path must report a failed ``systemctl restart`` instead of
  ``|| true`` followed by success messages.
- Guest installer keeps the ``COMMUNITY_SCRIPTS_URL`` default.
- Instance URL validation accepts trailing slash / deployment path.
- Routable runner tokens (with dots, e.g. ``.01.``) are accepted.
- ``docker+machine`` (in the allowlist) is not rejected by an earlier
  preliminary executor regex.
- ``--tag-list`` is never passed with an authentication token
  (GitLab rejects server-side options for token registration).
- Executor-specific required settings are supplied
  (``--docker-image`` for docker-autoscaler/docker+machine,
  ``--ssh-host`` for ssh); executors needing host-specific settings
  fall back to an explicit manual registration path.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "gitlab-runner-install.sh"
CT = REPO_ROOT / "ct" / "gitlab-runner.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "gitlab-runner.json"


def bash_regex_accepts(pattern: str, values: list[str]) -> dict[str, bool]:
    env = dict(os.environ)
    env["PAT"] = pattern
    script = (
        'for v in "$@"; do if [[ "$v" =~ $PAT ]]; then echo "ACCEPT"; '
        'else echo "REJECT"; fi; done\n'
    )
    result = subprocess.run(
        ["bash", "-c", script, "bash", *values],
        capture_output=True,
        text=True,
        check=False,
        env=env,
    )
    assert result.returncode == 0, result.stderr
    lines = result.stdout.splitlines()
    assert len(lines) == len(values), (lines, values)
    return dict(zip(values, (line == "ACCEPT" for line in lines)))


def extract_regex(text: str, var: str) -> str:
    m = re.search(rf'"\$var_{var}" =~ (\S+)', text)
    assert m, var
    return m.group(1)


class GitlabRunnerCr842Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_community_scripts_url_default_before_functions_load(self) -> None:
        default_at = self.install.index(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
        )
        source_at = self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, source_at)

    def test_ct_restart_failure_reported(self) -> None:
        self.assertNotIn("systemctl restart gitlab-runner || true", self.ct)
        self.assertIn("if ! systemctl restart gitlab-runner; then", self.ct)
        guard = self.ct.index("if ! systemctl restart gitlab-runner; then")
        started = self.ct.index('msg_ok "Started Service"', guard)
        segment = self.ct[guard:started]
        self.assertIn("msg_error", segment)
        self.assertIn("exit 1", segment)

    def test_url_regex_accepts_trailing_slash_and_path(self) -> None:
        pattern = extract_regex(self.install, "gitlab_runner_url")
        result = bash_regex_accepts(
            pattern,
            [
                "https://gitlab.com",
                "https://gitlab.com/",
                "https://gitlab.example.com/gitlab/",
                "https://gitlab.example.com:8443/gitlab",
                "http://gitlab.com",
                "gitlab.com",
                "https://",
                "https://git lab.com",
                "https://gitlab.com:abc",
            ],
        )
        for ok in (
            "https://gitlab.com",
            "https://gitlab.com/",
            "https://gitlab.example.com/gitlab/",
            "https://gitlab.example.com:8443/gitlab",
        ):
            self.assertTrue(result[ok], ok)
        for bad in (
            "http://gitlab.com",
            "gitlab.com",
            "https://",
            "https://git lab.com",
            "https://gitlab.com:abc",
        ):
            self.assertFalse(result[bad], bad)

    def test_token_regex_accepts_routable_tokens(self) -> None:
        pattern = extract_regex(self.install, "gitlab_runner_token")
        result = bash_regex_accepts(
            pattern,
            [
                "glrt-abc123_XYZ",
                "glrt-abc123.01.def456",
                "glrt-",
                "glrt-has space",
                "not-a-token",
            ],
        )
        self.assertTrue(result["glrt-abc123_XYZ"])
        self.assertTrue(result["glrt-abc123.01.def456"])
        self.assertFalse(result["glrt-"])
        self.assertFalse(result["glrt-has space"])
        self.assertFalse(result["not-a-token"])

    def test_executor_allowlist_not_preempted_by_preliminary_regex(self) -> None:
        self.assertNotIn("=~ ^[a-z][a-z0-9-]*$", self.install)
        self.assertIn("docker+machine", self.install)

    def test_no_tag_list_with_auth_token(self) -> None:
        # No register invocation may pass --tag-list (comments/warnings
        # explaining why are fine).
        for line in self.install.splitlines():
            if "gitlab-runner register" in line or "register_runner" in line:
                self.assertNotIn("--tag-list", line)
        self.assertNotIn('--tag-list "$var_gitlab_runner_tags"', self.install)
        self.assertIn("Configure tags on the runner in GitLab", self.install)

    def test_executor_specific_required_settings(self) -> None:
        branch = self.install.index("docker-autoscaler | docker+machine)")
        call = self.install.index("register_runner --docker-image", branch)
        self.assertLess(branch, call)
        self.assertIn('--ssh-host "$var_gitlab_runner_ssh_host"', self.install)
        # ssh without a host fails validation before registration.
        ssh_guard = self.install.index('var_gitlab_runner_executor" == "ssh"')
        register = self.install.index("register_runner --ssh-host")
        self.assertLess(ssh_guard, register)
        self.assertIn("requires var_gitlab_runner_ssh_host", self.install)
        # Executors needing host-specific settings take the manual path.
        self.assertIn("skipping automatic registration", self.install)

    def test_scripts_syntax_and_json(self) -> None:
        for script in (INSTALL, CT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
