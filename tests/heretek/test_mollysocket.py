#!/usr/bin/env python3
"""Regression tests for the MollySocket ct installer (PR #690 review).

Covers three CodeRabbit Minor threads:

* A failed release fetch must not leave the service stopped. The update
  previously stopped the service before ``fetch_and_deploy_gh_release``
  made its own (second) GitHub API call, so any fetch/download failure
  stranded a stopped service. The update now stages and verifies the
  binary before stopping, and restores the recorded version on abort.
* ``frontend/public/json/mollysocket.json`` must use ``"os": "Debian"``.
* Registration over plain HTTP cannot complete (Molly requires HTTPS and
  the QR code encodes the URL that was opened), so the JSON notes and the
  ct footer must present the HTTPS proxy as a blocking requirement and
  must not advertise the http:// endpoint as registerable.

The functional tests extract ``update_script`` from ``ct/mollysocket.sh``,
redirect ``/opt/mollysocket`` into a temp dir, stub the core helpers
(``systemctl``, ``fetch_and_deploy_gh_release``, ...) and drive the real
function. Requires: bash.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "mollysocket.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "mollysocket-install.sh"
JSON_FILE = REPO_ROOT / "frontend" / "public" / "json" / "mollysocket.json"


def _extract_update_script(source: str) -> str:
    lines = source.splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    # The function ends at the first closing brace in column 0.
    end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}")
    return "".join(lines[start : end + 1])


HARNESS_TEMPLATE = """\
#!/usr/bin/env bash
APP="MollySocket"
msg_info() { :; }
msg_ok() { :; }
msg_error() { echo "ERROR: $*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
create_backup() {
  echo "create_backup" >> "$LOG"
  # Mirror the real helper: on failure it exits the script itself.
  if [[ "${STUB_BACKUP_FAIL:-0}" == "1" ]]; then exit 1; fi
}
check_for_gh_release() { CHECK_UPDATE_RELEASE="9.9.9"; return 0; }
dpkg() { echo amd64; }
chown() { :; }
systemctl() { echo "systemctl $*" >> "$LOG"; return 0; }
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy" >> "$LOG"
  # Mirror the real helper: it records the new version before returning.
  echo "9.9.9" > "$HOME/.mollysocket"
  local target="$5"
  case "${STUB_FETCH_MODE:-ok}" in
    fail) return 22 ;;
    bad) printf '#!/bin/sh\\nexit 1\\n' > "$target/mollysocket"; chmod +x "$target/mollysocket"; return 0 ;;
    missing) return 0 ;;
    *) printf '#!/bin/sh\\necho "mollysocket 9.9.9"\\n' > "$target/mollysocket"; chmod +x "$target/mollysocket"; return 0 ;;
  esac
}
__UPDATE_SCRIPT__
( update_script )
echo "exit:$?" >> "$LOG"
"""


class MollySocketStaticTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct_source = CT_SCRIPT.read_text(encoding="utf-8")
        cls.json_data = json.loads(JSON_FILE.read_text(encoding="utf-8"))
        cls.notes = "\n".join(note["text"] for note in cls.json_data["notes"])

    def test_json_os_is_debian_capitalised(self) -> None:
        resources = self.json_data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")

    def test_json_notes_make_https_proxy_blocking(self) -> None:
        self.assertIn("BLOCKING REQUIREMENT", self.notes)
        self.assertIn("registration cannot complete over http://<IP>:8020", self.notes)
        self.assertIn("register Molly only via the https:// proxy URL", self.notes)
        self.assertIn("forwarding the Host and X-Original-URL headers", self.notes)

    def test_json_notes_do_not_advertise_http_registration(self) -> None:
        self.assertNotIn("open http://<IP>:8020 and scan", self.notes)
        self.assertIn("A QR code shown on the plain-HTTP", self.notes)
        self.assertIn("never used to register", self.notes)

    def test_ct_footer_makes_https_proxy_blocking(self) -> None:
        self.assertIn("BLOCKING: Molly rejects plain-HTTP endpoints", self.ct_source)
        self.assertIn("cannot complete registration", self.ct_source)
        self.assertIn("register Molly only via the https:// proxy URL", self.ct_source)
        self.assertIn("not directly registerable", self.ct_source)
        self.assertNotIn("Access it using the following URL", self.ct_source)

    def test_update_stages_and_verifies_before_stopping(self) -> None:
        update = _extract_update_script(self.ct_source)
        fetch_at = update.index("fetch_and_deploy_gh_release")
        verify_at = update.index('"$staged_dir/mollysocket" --version')
        stop_at = update.index("systemctl stop mollysocket")
        self.assertLess(fetch_at, stop_at)
        self.assertLess(verify_at, stop_at)
        # Match executable statements, not comments mentioning the helpers.
        executable = [
            line.strip()
            for line in update.splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        backup_at = next(
            i for i, line in enumerate(executable) if line.startswith("create_backup ")
        )
        stop_line = next(
            i
            for i, line in enumerate(executable)
            if line.startswith("systemctl stop mollysocket")
        )
        self.assertLess(backup_at, stop_line)
        # create_backup exits the script itself on failure, so the recorded
        # version must be restored from the EXIT cleanup until the swap.
        self.assertIn("restore_version_file", update)
        trap_line = next(line for line in executable if line.startswith("trap '"))
        self.assertIn("EXIT", trap_line)
        self.assertIn("restore_version_file", trap_line)
        self.assertIn("binary_swapped", trap_line)
        self.assertIn("binary_swapped=1", update)

    def test_scripts_pass_bash_syntax_check(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            proc = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")


class MollySocketUpdateFlowTest(unittest.TestCase):
    """Drive the real update_script with stubbed core helpers."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="mollysocket-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.opt_dir = self.tmp / "opt" / "mollysocket"
        self.opt_dir.mkdir(parents=True)
        self.installed = self.opt_dir / "mollysocket"
        self.installed.write_text(
            "#!/bin/sh\necho 'mollysocket 1.0.0'\n", encoding="utf-8"
        )
        self.installed.chmod(0o755)

        self.home = self.tmp / "home"
        self.home.mkdir()
        (self.home / ".mollysocket").write_text("1.0.0\n", encoding="utf-8")

        self.stage_tmp = self.tmp / "stagetmp"
        self.stage_tmp.mkdir()
        self.log = self.tmp / "calls.log"

        source = CT_SCRIPT.read_text(encoding="utf-8")
        update_script = _extract_update_script(source).replace(
            "/opt/mollysocket", str(self.opt_dir)
        )
        harness = self.home / "harness.sh"
        harness.write_text(
            HARNESS_TEMPLATE.replace("__UPDATE_SCRIPT__", update_script),
            encoding="utf-8",
        )
        self.harness = harness

    def _run_update(
        self, mode: str, backup_fail: bool = False
    ) -> tuple[int, list[str]]:
        env = dict(os.environ)
        env.update(
            {
                "HOME": str(self.home),
                "LOG": str(self.log),
                "TMPDIR": str(self.stage_tmp),
                "STUB_FETCH_MODE": mode,
                "STUB_BACKUP_FAIL": "1" if backup_fail else "0",
            }
        )
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
            check=False,
        )
        lines = (
            self.log.read_text(encoding="utf-8").splitlines()
            if self.log.exists()
            else []
        )
        exit_lines = [line for line in lines if line.startswith("exit:")]
        rc = int(exit_lines[-1].split(":", 1)[1]) if exit_lines else proc.returncode
        return rc, lines

    def _assert_service_untouched(self, mode: str) -> None:
        rc, lines = self._run_update(mode)
        self.assertNotEqual(rc, 0, f"update mode={mode} must fail, log={lines}")
        self.assertIn("fetch_and_deploy", lines)
        self.assertNotIn("systemctl stop mollysocket", lines)
        self.assertNotIn("systemctl start mollysocket", lines)
        self.assertEqual(
            (self.home / ".mollysocket").read_text(encoding="utf-8"), "1.0.0\n"
        )
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_fetch_failure_leaves_service_running(self) -> None:
        self._assert_service_untouched("fail")

    def test_unrunnable_staged_binary_leaves_service_running(self) -> None:
        self._assert_service_untouched("bad")

    def test_missing_staged_binary_leaves_service_running(self) -> None:
        self._assert_service_untouched("missing")

    def test_backup_failure_restores_version_and_leaves_service_running(self) -> None:
        rc, lines = self._run_update("ok", backup_fail=True)
        self.assertNotEqual(rc, 0, f"log={lines}")
        self.assertIn("create_backup", lines)
        self.assertNotIn("systemctl stop mollysocket", lines)
        self.assertNotIn("systemctl start mollysocket", lines)
        self.assertEqual(
            (self.home / ".mollysocket").read_text(encoding="utf-8"), "1.0.0\n"
        )
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_successful_update_swaps_binary_between_stop_and_start(self) -> None:
        rc, lines = self._run_update("ok")
        self.assertEqual(rc, 0, f"log={lines}")
        fetch_at = lines.index("fetch_and_deploy")
        backup_at = lines.index("create_backup")
        stop_at = lines.index("systemctl stop mollysocket")
        start_at = lines.index("systemctl start mollysocket")
        self.assertLess(fetch_at, backup_at)
        self.assertLess(backup_at, stop_at)
        self.assertLess(stop_at, start_at)
        self.assertIn("9.9.9", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(
            (self.home / ".mollysocket").read_text(encoding="utf-8"), "9.9.9\n"
        )
        self.assertFalse((self.opt_dir / "mollysocket.new").exists())
        self.assertEqual(list(self.stage_tmp.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
