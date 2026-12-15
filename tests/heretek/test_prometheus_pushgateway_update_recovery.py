"""Regression tests for Pushgateway update recovery (PR #684 review).

Behavioural: run the extracted ``update_script`` from
``ct/prometheus-pushgateway.sh`` with stubbed core helpers; when the release
deploy fails, the service must be restarted with the previous binary instead
of being left stopped. Static: the catalogue must not advertise the
unsupported ``/-/reload`` endpoint, must describe authentication as disabled
by default, and must include ``honor_labels: true`` in the scrape guidance.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "prometheus-pushgateway.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "prometheus-pushgateway.json"


def extract_update_script() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start : end + 3]


class PushgatewayUpdateRecoveryTests(unittest.TestCase):
    def run_update(self, fake_fetch_exit: int):
        sandbox = Path(tempfile.mkdtemp(prefix="pushgateway-test-"))
        self.addCleanup(
            lambda: subprocess.run(["rm", "-rf", str(sandbox)], check=False)
        )
        log = sandbox / "calls.log"
        log.touch()
        install_dir = sandbox / "opt" / "prometheus_pushgateway"
        install_dir.mkdir(parents=True)
        (install_dir / "pushgateway").write_text(
            "#!/usr/bin/env bash\nexit 0\n", encoding="utf-8"
        )

        extracted = extract_update_script().replace(
            "/opt/prometheus_pushgateway", str(install_dir)
        )
        harness = sandbox / "harness.sh"
        harness.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env bash",
                    "set -Eeuo pipefail",
                    "trap 'exit 1' ERR",
                    f'export LOG="{log}"',
                    'APP="Prometheus Pushgateway"',
                    "header_info() { :; }",
                    "check_container_storage() { :; }",
                    "check_container_resources() { :; }",
                    'msg_info() { echo "INFO $*"; }',
                    'msg_ok() { echo "OK $*"; }',
                    'msg_error() { echo "ERROR $*"; }',
                    'systemctl() { echo "SYSTEMCTL $*" >> "$LOG"; }',
                    "check_for_gh_release() { return 0; }",
                    "arch_resolve() { echo amd64; }",
                    'fetch_and_deploy_gh_release() { echo "FETCH $*" >> "$LOG"; return "${FAKE_FETCH_EXIT:-0}"; }',
                    extracted,
                    "update_script",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        env = dict(os.environ, FAKE_FETCH_EXIT=str(fake_fetch_exit))
        result = subprocess.run(
            ["/bin/bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )
        return result, log.read_text(encoding="utf-8")

    def test_failed_deploy_restarts_service_and_exits_nonzero(self):
        result, calls = self.run_update(fake_fetch_exit=22)
        self.assertIn("FETCH prometheus-pushgateway", calls)
        self.assertNotEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertIn("SYSTEMCTL start prometheus-pushgateway", calls)
        self.assertLess(
            calls.index("FETCH"),
            calls.index("SYSTEMCTL start prometheus-pushgateway"),
        )

    def test_successful_deploy_starts_service(self):
        result, calls = self.run_update(fake_fetch_exit=0)
        self.assertEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertIn("SYSTEMCTL start prometheus-pushgateway", calls)


class PushgatewayCatalogTests(unittest.TestCase):
    def setUp(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.notes = "\n".join(note["text"] for note in catalog["notes"])

    def test_no_unsupported_reload_endpoint(self):
        self.assertNotIn("-/reload", self.notes)
        self.assertIn("-/quit", self.notes)

    def test_authentication_described_as_disabled_by_default(self):
        self.assertNotIn("has no built-in authentication", self.notes)
        self.assertIn("authentication disabled by default", self.notes)

    def test_scrape_instructions_include_honor_labels(self):
        self.assertIn("honor_labels: true", self.notes)


if __name__ == "__main__":
    unittest.main()
