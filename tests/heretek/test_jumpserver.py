"""Regression tests for the JumpServer updater restart-on-failure trap.

Behavioural: extract the updater functions written by
``install/jumpserver-install.sh`` into ``/usr/local/bin/jumpserver-update``
and run them with a stubbed ``systemctl``. The pre-fix wiring chained the
temp-dir cleanup into the EXIT trap as a string
(``trap 'rm -rf "$JMS_UPDATE_TMP"; jms_update_on_exit' EXIT``): after the
service had been stopped, a staging failure exited 1, the trap's ``rm``
succeeded (status 0), ``jms_update_on_exit`` therefore saw ``ec=0``, skipped
the service restart and exited 0 — masking the failed update. The fix
captures the exit code in a named cleanup function before removing the
temp dir. Static: the string trap must not return, the stopped flag must be
initialised before the trap is armed, and the service stop must be guarded.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = ROOT / "install" / "jumpserver-install.sh"
CT_SCRIPT = ROOT / "ct" / "jumpserver.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "jumpserver.json"


def install_text() -> str:
    return INSTALL_SCRIPT.read_text(encoding="utf-8")


def updater_text() -> str:
    text = install_text()
    start = text.index("cat >/usr/local/bin/jumpserver-update <<'EOF'")
    end = text.index("\nEOF\n", start)
    return text[start:end]


def extract_function(name: str) -> str:
    match = re.search(
        rf"^{re.escape(name)}\(\) \{{.*?^\}}",
        updater_text(),
        flags=re.MULTILINE | re.DOTALL,
    )
    if match is None:
        raise AssertionError(f"function {name} not found in updater heredoc")
    return match.group(0)


def run_trap_scenario(stopped: str, exit_code: int) -> tuple[int, str]:
    functions = "\n\n".join(
        [
            extract_function("jms_update_on_exit"),
            extract_function("jms_update_cleanup_tmp"),
        ]
    )
    with tempfile.TemporaryDirectory() as tmp:
        log = Path(tmp) / "systemctl.log"
        script = Path(tmp) / "runner.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            f'JMS_STUB_LOG="{log}"\n'
            'systemctl() { echo "systemctl $*" >>"$JMS_STUB_LOG"; }\n'
            + functions
            + '\nJMS_UPDATE_TMP="$(mktemp -d)"\n'
            + f"_jms_updater_stopped={stopped}\n"
            + "trap jms_update_cleanup_tmp EXIT\n"
            + f"exit {exit_code}\n",
            encoding="utf-8",
        )
        proc = subprocess.run(
            ["bash", str(script)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        calls = log.read_text(encoding="utf-8") if log.exists() else ""
        return proc.returncode, calls


class UpdaterTrapStaticTests(unittest.TestCase):
    def test_no_masking_string_trap(self) -> None:
        self.assertNotIn(
            """trap 'rm -rf "$JMS_UPDATE_TMP"; jms_update_on_exit' EXIT""",
            updater_text(),
        )

    def test_cleanup_captures_exit_code_before_rm(self) -> None:
        body = extract_function("jms_update_cleanup_tmp")
        self.assertLess(
            body.index("local ec=$?"), body.index('rm -rf "$JMS_UPDATE_TMP"')
        )

    def test_stopped_flag_initialised_before_trap(self) -> None:
        text = updater_text()
        self.assertLess(
            text.index("_jms_updater_stopped=0"),
            text.index("trap jms_update_on_exit EXIT"),
        )

    def test_service_stop_is_guarded(self) -> None:
        self.assertIn("if ! systemctl stop jumpserver; then", updater_text())

    def test_https_only_downloads_and_no_http_literals(self) -> None:
        for path in (INSTALL_SCRIPT, CT_SCRIPT, CATALOG):
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("http://", text, path.name)
            self.assertNotIn("NOSONAR", text, path.name)
        self.assertIn("--proto '=https'", install_text())
        self.assertIn("--proto-redir '=https'", install_text())


class UpdaterTrapBehaviourTests(unittest.TestCase):
    def test_post_stop_failure_restarts_and_preserves_exit_code(self) -> None:
        rc, calls = run_trap_scenario(stopped="1", exit_code=1)
        self.assertEqual(rc, 1)
        self.assertIn("systemctl start jumpserver", calls)

    def test_pre_stop_failure_does_not_restart(self) -> None:
        rc, calls = run_trap_scenario(stopped="0", exit_code=1)
        self.assertEqual(rc, 1)
        self.assertNotIn("systemctl start", calls)

    def test_success_does_not_restart(self) -> None:
        rc, calls = run_trap_scenario(stopped="1", exit_code=0)
        self.assertEqual(rc, 0)
        self.assertNotIn("systemctl start", calls)


if __name__ == "__main__":
    unittest.main()
