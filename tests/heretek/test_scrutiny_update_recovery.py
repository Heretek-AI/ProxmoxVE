"""Regression tests for Scrutiny update failure recovery (PR #681 review).

Behavioural: run the extracted ``update_script`` from ``ct/scrutiny.sh`` with
stubbed core helpers; a failing binary download must restart the services
(an ERR trap must not leave them stopped). The failure message must not
claim the previous version is restored: the install helper replaces both
binaries before extracting the frontend, so a frontend failure leaves
new binaries with the old frontend/markers — no rollback happens here.
Static: the installer must not emit the InfluxDB 1.x ``bind-address`` key,
must move the frontend ``dist/`` contents (not ``dist/.`` itself), must write
the ``$HOME/.scrutiny`` marker the release checker reads, and must wait for
the web API port before starting the collector.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "scrutiny.sh"
INSTALL_SCRIPT = ROOT / "install" / "scrutiny-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "scrutiny.json"


def extract_update_script() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start : end + 3]


class ScrutinyUpdateRecoveryTests(unittest.TestCase):
    def run_update(self, fake_install_exit: int):
        sandbox = Path(tempfile.mkdtemp(prefix="scrutiny-test-"))
        self.addCleanup(
            lambda: subprocess.run(["rm", "-rf", str(sandbox)], check=False)
        )
        log = sandbox / "calls.log"
        log.touch()
        # Guard paths: pretend an existing installation lives in the sandbox.
        opt = sandbox / "opt" / "scrutiny"
        (opt / "bin").mkdir(parents=True)
        (opt / "config").mkdir(parents=True)
        for name in ("scrutiny-web", "scrutiny-collector-metrics"):
            binary = opt / "bin" / name
            binary.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            binary.chmod(binary.stat().st_mode | stat.S_IEXEC)
        fake_install = sandbox / "fake-install-binaries"
        fake_install.write_text(
            '#!/usr/bin/env bash\necho "INSTALL $*" >> "$LOG"\nexit "${FAKE_INSTALL_EXIT:-0}"\n',
            encoding="utf-8",
        )
        fake_install.chmod(0o755)

        extracted = (
            extract_update_script()
            .replace("/usr/local/bin/scrutiny-install-binaries", str(fake_install))
            .replace("/opt/scrutiny", str(opt))
        )
        harness = sandbox / "harness.sh"
        harness.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env bash",
                    "set -Eeuo pipefail",
                    "trap 'exit 1' ERR",
                    f'export LOG="{log}"',
                    'STD=""',
                    'APP="Scrutiny"',
                    "header_info() { :; }",
                    "check_container_storage() { :; }",
                    "check_container_resources() { :; }",
                    'msg_info() { echo "INFO $*"; }',
                    'msg_ok() { echo "OK $*"; }',
                    'msg_error() { echo "ERROR $*"; }',
                    'systemctl() { echo "SYSTEMCTL $*" >> "$LOG"; }',
                    'check_for_gh_release() { CHECK_UPDATE_RELEASE="v0.11.0"; return 0; }',
                    extracted,
                    "update_script",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        env = dict(os.environ, FAKE_INSTALL_EXIT=str(fake_install_exit))
        result = subprocess.run(
            ["/bin/bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )
        return result, log.read_text(encoding="utf-8")

    def test_failure_message_does_not_claim_previous_version(self):
        # The helper installs the new binaries before the frontend
        # extraction that can fail (e.g. ENOSPC), and this branch
        # restores neither — claiming "previous version" would lie.
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("with the previous version", text)
        self.assertIn('restarting services."', text)
        result, _calls = self.run_update(fake_install_exit=1)
        output = result.stdout + result.stderr
        self.assertIn("restarting services.", output)
        self.assertNotIn("previous version", output)

    def test_failed_download_restarts_services_and_exits_nonzero(self):
        result, calls = self.run_update(fake_install_exit=1)
        self.assertIn("INSTALL 0.11.0", calls)
        self.assertNotEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        # Recovery: both units are started again after the failed install.
        self.assertIn("SYSTEMCTL start scrutiny-web", calls)
        self.assertIn("SYSTEMCTL start scrutiny-collector.timer", calls)
        self.assertLess(
            calls.index("INSTALL"),
            calls.index("SYSTEMCTL start scrutiny-web"),
        )

    def test_successful_download_starts_services(self):
        result, calls = self.run_update(fake_install_exit=0)
        self.assertEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertIn("SYSTEMCTL start scrutiny-web", calls)
        self.assertIn("SYSTEMCTL start scrutiny-collector.timer", calls)


class ScrutinyInstallStaticTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_no_influxdb_1x_bind_address(self):
        self.assertNotIn("\nbind-address =", self.install)
        self.assertIn('http-bind-address = "127.0.0.1:8086"', self.install)

    def test_frontend_dist_contents_moved_not_dist_dot(self):
        self.assertNotIn("mv /opt/scrutiny/web.new/dist/.", self.install)
        self.assertIn(
            "cp -a /opt/scrutiny/web.new/dist/. /opt/scrutiny/web.new/", self.install
        )

    def test_version_marker_written_where_checker_reads(self):
        self.assertIn('>"${HOME:-/root}/.scrutiny"', self.install)

    def test_web_api_readiness_wait_before_collector_start(self):
        self.assertIn("/dev/tcp/127.0.0.1/8080", self.install)
        self.assertLess(
            self.install.index("/dev/tcp/127.0.0.1/8080"),
            self.install.rindex("systemctl start scrutiny-collector.service"),
        )

    def test_catalog_note_does_not_overstate_sata_smart(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        text = "\n".join(note["text"] for note in catalog["notes"])
        self.assertNotIn("so pass the host disks through to see host SMART data", text)
        self.assertIn("user namespace", text)
        self.assertIn("EPERM", text)


if __name__ == "__main__":
    unittest.main()
