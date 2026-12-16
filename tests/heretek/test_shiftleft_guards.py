#!/usr/bin/env python3
"""Tests for the shift-left lefthook guards in heretek/scripts/.

check_embedded_shell.sh extracts shell heredoc bodies (updaters) from
ct/install scripts and ShellChecks them line-aligned to the source.
check_sonar_patterns.sh approximates SonarQube S5332/S6506/S131/S7689
and bans suppression markers in staged additions. These tests run the
real scripts against fixture files in a temp directory (and a temp
git repo for the staged-diff guard); they never touch the real tree.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
EMBEDDED = REPO_ROOT / "heretek" / "scripts" / "check_embedded_shell.sh"
SONAR = REPO_ROOT / "heretek" / "scripts" / "check_sonar_patterns.sh"


def run_script(script: Path, args, *, cwd=None, extra_env=None):
    env = dict(os.environ)
    env.pop("SONAR_PATTERNS_NO_STAGED_DIFF", None)
    env.pop("SONAR_PATTERNS_ALLOWLIST", None)
    env.pop("LEFTHOOK_STRICT", None)
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [str(script), *[str(a) for a in args]],
        capture_output=True,
        text=True,
        cwd=cwd or REPO_ROOT,
        env=env,
        timeout=120,
    )


class EmbeddedShellTests(unittest.TestCase):
    def setUp(self):
        if not shutil.which("shellcheck") or not shutil.which("awk"):
            self.skipTest("shellcheck/awk not installed")
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)

    def write(self, name, text):
        path = self.dir / name
        path.write_text(text, encoding="utf-8")
        return path

    def test_flags_violation_in_embedded_updater_with_source_line(self):
        bad = self.write(
            "bad.sh",
            "#!/usr/bin/env bash\n"
            "cat >/usr/local/bin/bad-update <<'UPDATEEOF'\n"
            "#!/usr/bin/env bash\n"
            'fn() { local parts=(${1//./ }); echo "${parts[0]}"; }\n'
            "data=$(cat $(hostname))\n"
            "UPDATEEOF\n",
        )
        result = run_script(EMBEDDED, [bad])
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        # Line numbers map 1:1 back to the source file.
        self.assertIn(f"{bad}:4:", result.stdout)
        self.assertIn(f"{bad}:5:", result.stdout)
        self.assertIn("SC2206", result.stdout)
        self.assertIn("SC2046", result.stdout)

    def test_clean_embedded_updater_passes(self):
        good = self.write(
            "good.sh",
            "#!/usr/bin/env bash\n"
            "cat >/usr/local/bin/good-update <<'UPDATEEOF'\n"
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'name="$(cat /etc/hostname)"\n'
            "printf '%s\\n' \"${name}\"\n"
            "UPDATEEOF\n",
        )
        result = run_script(EMBEDDED, [good])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 embedded shell heredoc(s), 0 finding(s)", result.stdout)

    def test_non_shell_heredocs_are_ignored(self):
        mixed = self.write(
            "mixed.sh",
            "#!/usr/bin/env bash\n"
            "cat <<'PYEOF' >/usr/local/bin/tool\n"
            "x = $(not shell at all (((\n"
            "PYEOF\n"
            "cat <<'EOF' >/etc/systemd/system/tool.service\n"
            "[Unit]\n"
            "Description=not $(shell)\n"
            "EOF\n",
        )
        result = run_script(EMBEDDED, [mixed])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0 embedded shell heredoc(s), 0 finding(s)", result.stdout)

    def test_shebang_only_updater_is_detected(self):
        # No .sh/update destination: the shell shebang classifies it.
        via_shebang = self.write(
            "via-shebang.sh",
            "#!/usr/bin/env bash\n"
            "cat >/opt/helper/run <<'EOF'\n"
            "#!/bin/bash\n"
            "data=$(cat $(hostname))\n"
            "EOF\n",
        )
        result = run_script(EMBEDDED, [via_shebang])
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{via_shebang}:4:", result.stdout)

    def test_dash_heredoc_with_tab_indented_body(self):
        dash = self.write(
            "dash.sh",
            "#!/usr/bin/env bash\n"
            "cat >\"/usr/local/bin/dash-update\" <<-'UPDATEEOF'\n"
            "\t#!/usr/bin/env bash\n"
            "\tdata=$(cat $(hostname))\n"
            "\tUPDATEEOF\n",
        )
        result = run_script(EMBEDDED, [dash])
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{dash}:4:", result.stdout)
        self.assertIn("SC2046", result.stdout)


class SonarPatternTests(unittest.TestCase):
    def setUp(self):
        if not shutil.which("awk"):
            self.skipTest("awk not installed")
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.allowlist = self.dir / "allowlist.tsv"
        self.allowlist.write_text("", encoding="utf-8")

    def write(self, name, text):
        path = self.dir / name
        path.write_text(text, encoding="utf-8")
        return path

    def check(self, *paths):
        return run_script(
            SONAR,
            list(paths),
            extra_env={
                "SONAR_PATTERNS_NO_STAGED_DIFF": "1",
                "SONAR_PATTERNS_ALLOWLIST": str(self.allowlist),
            },
        )

    def test_s5332_flags_public_http_but_not_loopback_or_variable(self):
        bad = self.write(
            "bad.sh",
            "#!/usr/bin/env bash\n"
            "curl -s http://example.com/plain >/dev/null\n"
            "curl -s http://127.0.0.1:8080/health >/dev/null\n"
            'echo "http://${IP}:8080"\n'
            "echo http://localhost:3000\n",
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{bad}:2: S5332:", result.stdout)
        self.assertEqual(result.stdout.count("S5332:"), 1)

    def test_s5332_applies_to_json(self):
        bad = self.write(
            "bad.json",
            '{"text": "open http://example.com:8080 or http://localhost:3000"}\n',
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("S5332:", result.stdout)

    def test_s6506_requires_proto_restriction(self):
        bad = self.write(
            "bad.sh",
            "#!/usr/bin/env bash\n"
            "curl -fsSL https://example.com/install.sh | bash\n"
            "curl -fsSL --proto '=https' https://example.com/ok.sh | bash\n"
            'curl -fsSL "https://127.0.0.1:8443/" >/dev/null\n',
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{bad}:2: S6506:", result.stdout)
        self.assertEqual(result.stdout.count("S6506:"), 1)

    def test_s6506_allows_const_opts_array_and_var_default(self):
        ok = self.write(
            "ok.sh",
            "#!/usr/bin/env bash\n"
            'curl -fsSL --proto "${CURL_HTTPS_PROTO}" https://example.com/a\n'
            'curl -fsSL "${CURL_HTTPS_OPTS[@]}" https://example.com/b\n'
            'source <(curl -fsSL "${BOOT_URL:-https://example.com/c}")\n',
        )
        result = self.check(ok)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_s131_requires_default_arm(self):
        bad = self.write(
            "bad.sh",
            "#!/usr/bin/env bash\n"
            'case "${mode}" in\n'
            "  fast) echo fast ;;\n"
            "esac\n"
            'case "${other}" in\n'
            "  fast) echo fast ;;\n"
            "  *) echo other ;;\n"
            "esac\n",
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{bad}:2: S131:", result.stdout)
        self.assertEqual(result.stdout.count("S131:"), 1)

    def test_s7689_flags_backticks_in_comments_only(self):
        bad = self.write(
            "bad.sh",
            "#!/usr/bin/env bash\n"
            "# run the `fast` path first\n"
            "# shellcheck disable=SC2086 -- the `target` below is quoted\n"
            'echo "`date`"\n',
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{bad}:2: S7689:", result.stdout)
        self.assertEqual(result.stdout.count("S7689:"), 1)

    def test_allowlist_suppresses_only_with_justification(self):
        bad = self.write(
            "bad.sh",
            "#!/usr/bin/env bash\ncurl -s http://example.com/plain >/dev/null\n",
        )
        self.allowlist.write_text(
            "S5332\t*bad.sh\t" + "http://example\\.com/plain" + "\tverified reason\n",
            encoding="utf-8",
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 allowlisted", result.stdout)

        # Same entry without a justification must not suppress.
        self.allowlist.write_text(
            "S5332\t*bad.sh\t" + "http://example\\.com/plain" + "\n",
            encoding="utf-8",
        )
        result = self.check(bad)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("S5332:", result.stdout)

    def test_non_shell_args_still_run_clean(self):
        notes = self.write("notes.txt", "http://example.com\n")
        result = self.check(notes)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0 unallowlisted finding(s)", result.stdout)


class ForbiddenStagedDiffTests(unittest.TestCase):
    def setUp(self):
        if not shutil.which("git") or not shutil.which("awk"):
            self.skipTest("git/awk not installed")
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)

    def git(self, *args):
        subprocess.run(
            ["git", *args], cwd=self.repo, check=True, capture_output=True, text=True
        )

    def test_staged_suppression_marker_is_flagged(self):
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        marker = "NOSO" + "NAR"
        (self.repo / "app.py").write_text(f"x = 1  # {marker}\n", encoding="utf-8")
        self.git("add", "app.py")
        allowlist = self.repo / "empty.tsv"
        allowlist.write_text("", encoding="utf-8")
        result = run_script(
            SONAR,
            ["app.py"],
            cwd=self.repo,
            extra_env={"SONAR_PATTERNS_ALLOWLIST": str(allowlist)},
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("forbidden suppression marker", result.stdout)
        self.assertIn("1 forbidden staged addition(s)", result.stdout)

    def test_clean_staged_diff_passes(self):
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        (self.repo / "app.py").write_text("x = 1\n", encoding="utf-8")
        self.git("add", "app.py")
        allowlist = self.repo / "empty.tsv"
        allowlist.write_text("", encoding="utf-8")
        result = run_script(
            SONAR,
            ["app.py"],
            cwd=self.repo,
            extra_env={"SONAR_PATTERNS_ALLOWLIST": str(allowlist)},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class CiMarkerGateSelfTriggerTests(unittest.TestCase):
    def test_workflow_marker_gate_does_not_name_its_own_patterns_literally(self):
        # Regression: the CI forbidden-marker awk in heretek-script-test.yml
        # named the markers literally, so the gate flagged its own
        # definition line in the PR diff and Static gates went red on the
        # PR that introduced the gate. The workflow is not exempt by path,
        # so its marker literals must be split (as below).
        workflow = REPO_ROOT / ".github" / "workflows" / "heretek-script-test.yml"
        text = workflow.read_text(encoding="utf-8")
        markers = ["NOSO" + "NAR", "@ts-" + "ignore", ".sk" + "ip(", "xi" + "t("]
        for marker in markers:
            with self.subTest(marker="split"):
                self.assertNotIn(marker, text)


if __name__ == "__main__":
    unittest.main()
