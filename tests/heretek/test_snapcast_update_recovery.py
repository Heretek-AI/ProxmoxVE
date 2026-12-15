"""Regression tests for Snapcast update preflight/backup (PR #683 review).

Behavioural: run the extracted ``update_script`` from ``ct/snapcast.sh`` with
stubbed core helpers. The release lookup, package download and a mandatory
config backup must complete before Snapserver is stopped; a failed install
after the stop must restart the service; a stale ``.bak`` from an earlier run
must never be restored over the current configuration.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "snapcast.sh"


def extract_update_script() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start : end + 3]


class SnapcastUpdateRecoveryTests(unittest.TestCase):
    def run_update(self, *, stale_backup=False, **env_extra):
        sandbox = Path(tempfile.mkdtemp(prefix="snapcast-test-"))
        self.addCleanup(
            lambda: subprocess.run(["rm", "-rf", str(sandbox)], check=False)
        )
        conf = sandbox / "etc" / "snapserver.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("ORIGINAL\n", encoding="utf-8")
        if stale_backup:
            Path(str(conf) + ".bak").write_text("STALE\n", encoding="utf-8")
        (sandbox / "tmp").mkdir(parents=True, exist_ok=True)
        (sandbox / "os-release").write_text(
            "ID=debian\nVERSION_CODENAME=trixie\n", encoding="utf-8"
        )
        log = sandbox / "calls.log"
        log.touch()

        bindir = sandbox / "bin"
        bindir.mkdir()
        stubs = {
            "snapserver": "#!/usr/bin/env bash\nexit 0\n",
            "dpkg": "#!/usr/bin/env bash\necho amd64\n",
            "apt-get": (
                "#!/usr/bin/env bash\n"
                'echo "APT $*" >> "$LOG"\n'
                'if [[ "${FAKE_APT_EXIT:-0}" != "0" ]]; then exit "$FAKE_APT_EXIT"; fi\n'
                "printf 'PACKAGE_DEFAULT\\n' > \"$CONF\"\n"
            ),
            "cp": (
                "#!/usr/bin/env bash\n"
                'if [[ "${FAKE_CP_FAIL:-0}" == "1" && "$1" == *snapserver.conf && "$2" == *snapserver.conf.bak ]]; then exit 1; fi\n'
                'exec /bin/cp "$@"\n'
            ),
        }
        for name, body in stubs.items():
            path = bindir / name
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)

        extracted = (
            extract_update_script()
            .replace("/etc/os-release", str(sandbox / "os-release"))
            .replace("/etc/snapserver.conf", str(conf))
            .replace('"/tmp/', f'"{sandbox}/tmp/')
        )
        harness = sandbox / "harness.sh"
        harness.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env bash",
                    "set -Eeuo pipefail",
                    "trap 'exit 1' ERR",
                    f'export LOG="{log}"',
                    f'export CONF="{conf}"',
                    'STD=""',
                    'APP="Snapcast"',
                    "header_info() { :; }",
                    "check_container_storage() { :; }",
                    "check_container_resources() { :; }",
                    'msg_info() { echo "INFO $*"; }',
                    'msg_ok() { echo "OK $*"; }',
                    'msg_error() { echo "ERROR $*"; }',
                    'systemctl() { echo "SYSTEMCTL $*" >> "$LOG"; }',
                    'curl_with_retry() { printf \'{"tag_name":"v0.29.0"}\\n\'; }',
                    "jq() { cat >/dev/null; printf 'v0.29.0\\n'; }",
                    'curl_download() { echo "DOWNLOAD $*" >> "$LOG"; if [[ "${FAKE_DOWNLOAD_FAIL:-0}" == "1" ]]; then return 1; fi; : > "$1"; }',
                    extracted,
                    "update_script",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        env = dict(
            os.environ,
            PATH=f"{bindir}:{os.environ['PATH']}",
            **{k: str(v) for k, v in env_extra.items()},
        )
        result = subprocess.run(
            ["/bin/bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )
        return result, log.read_text(encoding="utf-8"), conf

    def test_download_failure_never_stops_service(self):
        result, calls, conf = self.run_update(FAKE_DOWNLOAD_FAIL=1)
        self.assertNotEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertNotIn("SYSTEMCTL stop snapserver", calls)
        self.assertEqual(conf.read_text(encoding="utf-8"), "ORIGINAL\n")

    def test_backup_failure_aborts_without_stale_restore(self):
        result, calls, conf = self.run_update(stale_backup=True, FAKE_CP_FAIL=1)
        self.assertNotEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertNotIn("SYSTEMCTL stop snapserver", calls)
        self.assertEqual(conf.read_text(encoding="utf-8"), "ORIGINAL\n")

    def test_install_failure_after_stop_restarts_service(self):
        result, calls, _conf = self.run_update(FAKE_APT_EXIT=1)
        self.assertNotEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertIn("SYSTEMCTL stop snapserver", calls)
        self.assertIn("SYSTEMCTL start snapserver", calls)
        self.assertLess(
            calls.index("SYSTEMCTL stop snapserver"),
            calls.index("SYSTEMCTL start snapserver"),
        )

    def test_successful_update_restores_fresh_backup(self):
        result, calls, conf = self.run_update()
        self.assertEqual(result.returncode, 0, calls + result.stdout + result.stderr)
        self.assertIn("SYSTEMCTL stop snapserver", calls)
        self.assertIn("APT install", calls)
        self.assertIn("SYSTEMCTL start snapserver", calls)
        self.assertLess(
            calls.index("SYSTEMCTL stop snapserver"), calls.index("APT install")
        )
        self.assertEqual(conf.read_text(encoding="utf-8"), "ORIGINAL\n")
        self.assertFalse(Path(str(conf) + ".bak").exists())


if __name__ == "__main__":
    unittest.main()
