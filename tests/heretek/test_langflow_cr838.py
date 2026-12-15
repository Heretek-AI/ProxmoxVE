#!/usr/bin/env python3
"""Regression tests + behavioral harness for Langflow CR remediation (PR #838).

Static checks:
- install/langflow-install.sh defines the COMMUNITY_SCRIPTS_URL default
  before loading the guest FUNCTIONS_FILE_PATH payload.
- setup_uv runs with UV_PYTHON_INSTALL_DIR outside /root, so the
  venv's interpreter stays reachable by the non-root langflow user.

Behavioral checks (extracted /usr/local/bin/langflow-update with stubbed
systemctl/uv/curl/id and relocated /opt/langflow paths):
- updater invocations are serialized with flock;
- a failure after the live venv is moved aside (deployment move,
  service start, deployed-path CLI check, health check) restores the
  previous venv before tmpdir is deleted;
- the staging venv is created --relocatable and validated again at the
  deployed path;
- /opt/langflow/version is published only after the candidate is
  accepted.
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = ROOT / "install" / "langflow-install.sh"


def extract_updater(text: str) -> str:
    start = text.index("cat <<'EOF' >/usr/local/bin/langflow-update") + len(
        "cat <<'EOF' >/usr/local/bin/langflow-update"
    )
    end = text.index("\nEOF\n", start)
    return text[start:end].lstrip("\n") + "\n"


class LangflowCr838StaticTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_PATH.read_text(encoding="utf-8")
        self.updater = extract_updater(self.install)

    def test_installer_defines_community_scripts_url_default(self):
        default = self.install.index(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"'
        )
        payload = self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default, payload)
        self.assertNotIn("core/build.func", self.install)

    def test_uv_python_dir_outside_root(self):
        # The langflow service user cannot traverse /root (mode 700);
        # setup_uv must install the interpreter under a shared dir.
        self.assertIn(
            'export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-/opt/uv-python}"',
            self.install,
        )
        self.assertLess(
            self.install.index("UV_PYTHON_INSTALL_DIR"),
            self.install.index('PYTHON_VERSION="3.12" setup_uv'),
        )
        self.assertIn("UV_PYTHON_INSTALL_DIR:-/opt/uv-python", self.updater)

    def test_updater_lock_relocatable_and_deployed_validation(self):
        lock = self.updater.index("exec 9>/var/lock/langflow-update.lock")
        self.assertIn("flock -n 9", self.updater[lock : lock + 250])
        self.assertLess(lock, self.updater.index("requested="))
        staging = self.updater.index("uv venv --relocatable")
        self.assertLess(staging, self.updater.index("uv pip install"))
        deployed_check = self.updater.index('"/opt/langflow/.venv/bin/langflow" --help')
        self.assertGreater(deployed_check, self.updater.index('mv "${staging_venv}"'))

    def test_version_published_only_after_acceptance(self):
        # No version write before the candidate is accepted (deployed=true
        # is set only after the deployed-path check and health check).
        self.assertNotIn(
            "/opt/langflow/version 2>/dev/null || true\n\nif [[ -n", self.updater
        )
        # record_version() is defined before its call sites; every call
        # site must sit after a deployed=true acceptance marker.
        calls = [
            i
            for i in range(len(self.updater))
            if self.updater.startswith("  record_version\n", i)
        ]
        self.assertEqual(len(calls), 2)
        for call in calls:
            accepted = self.updater.rindex("deployed=true", 0, call)
            self.assertGreater(call, accepted)
        self.assertIn("printf '%s\\n' \"${v}\" >/opt/langflow/version", self.updater)

    def test_exit_handler_restores_backup_before_cleanup(self):
        handler = self.updater.index("cleanup_updater() {")
        handler_end = self.updater.index("\n}\n", handler)
        block = self.updater[handler:handler_end]
        restore = block.index('mv "${backup_venv}" /opt/langflow/.venv')
        delete = block.index('rm -rf "${tmpdir}"')
        self.assertLess(restore, delete)
        self.assertIn("backup_moved", block)
        self.assertIn("deployed", block)


def write_stub(name: str, body: str) -> str:
    return "#!/usr/bin/env bash\n" + body + "\n"


class LangflowCr838BehaviorTests(unittest.TestCase):
    # Marker files distinguishing old vs staged venvs. The stub `uv`
    # creates the venv python; the stub `langflow` entry point records
    # its own path so a relocated (non-relocatable) script fails.
    def setUp(self):
        self.install = INSTALL_PATH.read_text(encoding="utf-8")
        self.updater = extract_updater(self.install)

    def _sandbox(self, mode: str, fail_deploy_help: bool = False):
        root = Path(tempfile.mkdtemp(prefix="langflow-cr838-"))
        (root / "opt/langflow/.venv/bin").mkdir(parents=True)
        (root / "opt/langflow/.venv/OLD_MARKER").write_text("old\n")
        (root / "opt/langflow/.venv/bin/python").write_text("#!/bin/sh\nexit 0\n")
        (root / "var/lock").mkdir(parents=True)
        bindir = root / "bin"
        bindir.mkdir()

        def stub(name: str, body: str) -> None:
            p = bindir / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)

        stub(
            "systemctl",
            write_stub(
                "systemctl",
                f"""
echo "$*" >> "$ROOT/systemctl.log"
if [ "$1" = is-active ]; then exit 0; fi
if [ "$1 $2" = "start langflow" ] && [ "$MODE" = start-fail ]; then
  # the first start (candidate) fails; the EXIT-handler restore start succeeds
  if [ ! -f "$ROOT/.start_failed" ]; then touch "$ROOT/.start_failed"; exit 1; fi
fi
exit 0
""",
            ),
        )
        stub(
            "curl",
            write_stub(
                "curl",
                """
if [ "$MODE" = health-fail ]; then exit 1; fi
exit 0
""",
            ),
        )
        stub("id", write_stub("id", "exit 1\n"))
        # Fast-forward the health-check retry loop (bounded by seq 1 30).
        stub("sleep", write_stub("sleep", "exit 0\n"))
        stub(
            "uv",
            write_stub(
                "uv",
                """
if [ "$1" = venv ]; then
  last="${!#}"
  mkdir -p "$last/bin"
  printf '#!/bin/sh\\nexit 0\\n' > "$last/bin/python"
  chmod +x "$last/bin/python"
  exit 0
fi
# uv pip install: --python <venv>/bin/python; emit the entry point there.
if [ "$1 $2" = "pip install" ]; then
  py=""
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--python" ]; then py="$a"; fi
    prev="$a"
  done
  vdir="$(dirname "$(dirname "$py")")"
  mkdir -p "$vdir/bin"
  printf '#!/bin/sh\\nif [ "$1" = --version ]; then echo langflow-1.99.0; fi\\nexit 0\\n' > "$vdir/bin/langflow"
  chmod +x "$vdir/bin/langflow"
  exit 0
fi
exit 0
""",
            ),
        )
        # Rewritten updater: relocate paths into the sandbox.
        upd = self.updater.replace("/opt/langflow", str(root / "opt/langflow"))
        upd = upd.replace("/var/lock", str(root / "var/lock"))
        script = root / "langflow-update"
        script.write_text(upd)
        script.chmod(script.stat().st_mode | stat.S_IEXEC)
        env = dict(os.environ)
        env.update(
            {"ROOT": str(root), "MODE": mode, "PATH": f"{bindir}:{os.environ['PATH']}"}
        )
        return root, script, env

    def _run(
        self,
        mode: str,
        fail_deploy_help: bool = False,
        fail_deployed_help: bool = False,
    ):
        root, script, env = self._sandbox(mode, fail_deploy_help)
        # Pre-create the old venv marker AFTER sandbox setup (stub uv
        # only creates a staging venv; /opt/langflow/.venv is pre-seeded).
        old_marker = root / "opt/langflow/.venv/OLD_MARKER"
        old_marker.parent.mkdir(parents=True, exist_ok=True)
        old_marker.write_text("old\n")
        py = root / "opt/langflow/.venv/bin/python"
        py.parent.mkdir(parents=True, exist_ok=True)
        py.write_text("#!/bin/sh\nexit 0\n")
        py.chmod(py.stat().st_mode | stat.S_IEXEC)
        if fail_deploy_help:
            # Simulate the non-relocatable breakage the deployed-path
            # check exists to catch: patch the uv stub so the staged
            # entry point exits 127 (its interpreter path points at the
            # deleted staging dir). The staging --help check then fails
            # too, so this exercises the restore path, just earlier.
            uv_stub = root / "bin" / "uv"
            uv_stub.write_text(
                uv_stub.read_text().replace(
                    'chmod +x "$vdir/bin/langflow"',
                    "printf '#!/bin/sh\\nexit 127\\n' > \"$vdir/bin/langflow\"\n"
                    '  chmod +x "$vdir/bin/langflow"',
                )
            )
        if fail_deployed_help:
            # The entry point passes --help at the staging path but
            # fails it at the deployed path: distinguish by $0, the
            # invocation path (staging tmpdir vs
            # /opt/langflow/.venv/bin/langflow after relocation).
            # Only the deployed-path check can catch this case.
            uv_stub = root / "bin" / "uv"
            uv_stub.write_text(
                uv_stub.read_text().replace(
                    'chmod +x "$vdir/bin/langflow"',
                    "printf '#!/bin/sh\\n"
                    'case "$0" in */opt/langflow/.venv/bin/langflow) exit 1;; esac\\n'
                    'if [ "$1" = --version ]; then echo langflow-1.99.0; fi\\nexit 0\\n\' '
                    '> "$vdir/bin/langflow"\n'
                    '  chmod +x "$vdir/bin/langflow"',
                )
            )
        proc = subprocess.run(
            ["bash", str(script), "1.99.0"],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(root)]))
        return root, proc

    def test_health_failure_restores_old_venv_and_keeps_version_file(self):
        root, proc = self._run("health-fail")
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue(
            (root / "opt/langflow/.venv/OLD_MARKER").exists(),
            "old venv must be restored on health failure",
        )
        version = root / "opt/langflow/version"
        if version.exists():
            self.assertNotIn("1.99.0", version.read_text())

    def test_start_failure_restores_old_venv(self):
        root, proc = self._run("start-fail")
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue(
            (root / "opt/langflow/.venv/OLD_MARKER").exists(),
            "old venv must be restored when the candidate start fails",
        )

    def test_broken_staged_entry_point_refuses_without_touching_live_venv(self):
        root, proc = self._run("ok", fail_deploy_help=True)
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue((root / "opt/langflow/.venv/OLD_MARKER").exists())

    def test_failure_only_at_deployed_path_restores_old_venv_and_restarts(self):
        # Staged entry point passes --help; the same script fails it
        # only when invoked from the deployed path. The deployed-path
        # check (after the venv move) must reject the candidate,
        # restore the previous venv, and restart the service.
        root, proc = self._run("ok", fail_deployed_help=True)
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue(
            (root / "opt/langflow/.venv/OLD_MARKER").exists(),
            "old venv must be restored when deployed-path --help fails",
        )
        log = root / "systemctl.log"
        self.assertTrue(log.exists(), "systemctl stub must record invocations")
        self.assertIn("start langflow", log.read_text())
        version = root / "opt/langflow/version"
        if version.exists():
            self.assertNotIn("1.99.0", version.read_text())

    def test_successful_update_deploys_and_records_version(self):
        root, proc = self._run("ok")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertFalse((root / "opt/langflow/.venv/OLD_MARKER").exists())
        version = root / "opt/langflow/version"
        self.assertTrue(version.exists(), proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main()
