#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #798 (Floppy).

Behavioural: run the extracted ``update_script`` from ``ct/floppy.sh``
with stubbed core helpers; a failing restore copy must leave the live
database intact and the service stopped with the snapshot retained,
a concurrent second run must fail fast on the update lock, and the
app-readiness gate (supervisor nginx+gunicorn RUNNING + /health/)
must pass before the version is committed. Static: the guest
installer keeps the COMMUNITY_SCRIPTS_URL default, nginx temp paths
sit outside the root-only 0700 runtime dir, ALLOWED_HOSTS is not
'*', and the installer waits for nginx on port 8000. Each test fails
on the pre-fix tree.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "floppy.sh"
INSTALLER = REPO_ROOT / "install" / "floppy-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "floppy.json"


def extract_update_script() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start : end + 3]


class FloppyCrStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.installer = INSTALLER.read_text(encoding="utf-8")

    def test_guest_installer_keeps_repo_default(self) -> None:
        default = 'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"'
        self.assertIn(default, self.installer)
        self.assertLess(
            self.installer.index(default),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_nginx_temp_outside_root_only_run_dir(self) -> None:
        for name in ("client-body", "proxy", "fastcgi", "uwsgi", "scgi"):
            self.assertNotIn(f"/opt/floppy-data/run/nginx-{name}", self.installer)
            self.assertIn(f"/opt/floppy-data/nginx-tmp/{name}", self.installer)
        # Runtime dir stays private for the socket/configs; temp tree
        # is worker-accessible and owned by www-data.
        self.assertIn("chmod 700 /opt/floppy-data/run", self.installer)
        self.assertIn("/opt/floppy-data/nginx-tmp", self.installer)
        self.assertIn("www-data", self.installer)

    def test_allowed_hosts_not_wildcard(self) -> None:
        self.assertNotIn("ALLOWED_HOSTS='*'", self.installer)
        self.assertIn("FLOPPY_ALLOWED_HOSTS", self.installer)
        self.assertIn("127.0.0.1,localhost", self.installer)
        self.assertIn("DHCP", self.installer)

    def test_installer_waits_for_nginx_on_8000(self) -> None:
        self.assertLess(
            self.installer.index("systemctl enable -q --now floppy"),
            self.installer.index("http://127.0.0.1:8000/health/"),
        )
        self.assertLess(
            self.installer.index("http://127.0.0.1:8000/health/"),
            self.installer.index('msg_ok "Created Service"'),
        )
        self.assertIn("supervisorctl", self.installer)
        self.assertIn("exit 1", self.installer)

    def test_update_lock_and_restore_staging_present(self) -> None:
        self.assertIn("exec 9>/opt/floppy-data/.update.lock", self.ct)
        self.assertIn("flock -n 9", self.ct)
        self.assertLess(
            self.ct.index("flock -n 9"),
            self.ct.index("if [[ ! -d /opt/floppy ]]"),
        )
        self.assertIn(".db.restore-staged-", self.ct)
        self.assertIn("restore_failed", self.ct)
        self.assertIn(
            "supervisorctl -c /opt/floppy-data/run/supervisord.conf status nginx gunicorn",
            self.ct,
        )


class FloppyUpdateFunctionalTests(unittest.TestCase):
    def _run_update(self, env_extra: dict | None = None, hold_lock: bool = False):
        sandbox = Path(tempfile.mkdtemp(prefix="floppy-test-"))
        self.addCleanup(
            lambda: subprocess.run(["rm", "-rf", str(sandbox)], check=False)
        )
        bindir = sandbox / "bin"
        bindir.mkdir()
        log = sandbox / "calls.log"
        log.touch()
        home = sandbox / "home"
        home.mkdir()

        opt = sandbox / "opt"
        code = opt / "floppy"
        (code / "src").mkdir(parents=True)
        (code / ".venv" / "bin").mkdir(parents=True)
        py = code / ".venv" / "bin" / "python"
        py.write_text("#!/usr/bin/env bash\nexit 0\n")
        py.chmod(py.stat().st_mode | stat.S_IEXEC)
        data = opt / "floppy-data"
        (data / "db").mkdir(parents=True)
        (data / "db" / "db.sqlite3").write_bytes(b"live-db")
        (data / "floppy.env").write_text("SECRET_FILE='/x'\n")
        (data / "run").mkdir(exist_ok=True)

        def stub(name: str, body: str) -> None:
            p = bindir / name
            p.write_text("#!/usr/bin/env bash\n" + body)
            p.chmod(0o755)

        stub("systemctl", 'echo "systemctl $*" >> "$CALL_LOG"\nexit 0\n')
        stub(
            "uv",
            'echo "uv $*" >> "$CALL_LOG"\nexit "${STUB_UV_FAIL:-0}"\n',
        )
        stub(
            "supervisorctl",
            'echo "supervisorctl $*" >> "$CALL_LOG"\n'
            'if [[ "${STUB_SUPERVISOR_FAIL:-0}" == "1" ]]; then echo "nginx FATAL"; exit 0; fi\n'
            'printf "nginx RUNNING pid 1, uptime 0:00:01\\ngunicorn RUNNING pid 2, uptime 0:00:01\\n"\n',
        )
        stub("curl", 'echo "curl $*" >> "$CALL_LOG"\nexit "${STUB_CURL_FAIL:-0}"\n')
        stub("sleep", "exit 0\n")

        # Placeholder pass first: the sandbox paths themselves contain
        # "/opt/floppy", so naive sequential replacement double-nests.
        extracted = (
            extract_update_script()
            .replace("/opt/floppy-data", "@@FLOPPYDATA@@")
            .replace("/opt/floppy.old", "@@FLOPPYOLD@@")
            .replace("/opt/floppy", "@@FLOPPYCODE@@")
            .replace("@@FLOPPYDATA@@", str(data))
            .replace("@@FLOPPYOLD@@", str(opt / "floppy.old"))
            .replace("@@FLOPPYCODE@@", str(code))
        )
        harness = sandbox / "harness.sh"
        harness.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env bash",
                    "set -Eeuo pipefail",
                    f'export FLOPPY_CODE="{code}"',
                    f'export CALL_LOG="{log}"',
                    f'export HOME="{home}"',
                    f'export PATH="{bindir}:$PATH"',
                    'STD=""',
                    'APP="Floppy"',
                    "header_info() { :; }",
                    "check_container_storage() { :; }",
                    "check_container_resources() { :; }",
                    'msg_info() { echo "INFO $*"; }',
                    'msg_ok() { echo "OK $*"; }',
                    'msg_error() { echo "ERROR $*"; }',
                    "check_for_gh_release() { return 0; }",
                    'fetch_and_deploy_gh_release() { echo "v9.9.9" > "$HOME/.floppy"; mkdir -p "$FLOPPY_CODE/src" "$FLOPPY_CODE/.venv/bin"; printf "#!/usr/bin/env bash\\nexit 0\\n" > "$FLOPPY_CODE/.venv/bin/python"; chmod +x "$FLOPPY_CODE/.venv/bin/python"; return 0; }',
                    'setup_uv() { echo "setup_uv $*" >> "$CALL_LOG"; return 0; }',
                    extracted,
                    "update_script",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        harness.chmod(0o755)
        env = dict(os.environ)
        if env_extra:
            env.update(env_extra)
        env.pop("STUB_RESTORE_FAIL", None)
        if env_extra and "STUB_RESTORE_FAIL" in env_extra:
            env["STUB_RESTORE_FAIL"] = env_extra["STUB_RESTORE_FAIL"]
        # Restore-failure injection: wrap cp so the staging copy fails.
        if (env_extra or {}).get("STUB_RESTORE_FAIL") == "1":
            stub(
                "cp",
                'echo "cp $*" >> "$CALL_LOG"\ncase "$*" in *"restore-staged"*) exit 1;; esac\nexec /bin/cp "$@"\n',
            )
        lock_holder = None
        if hold_lock:
            lock_holder = subprocess.Popen(
                [
                    "/bin/bash",
                    "-c",
                    f"exec 9>{data}/.update.lock; flock -n 9 || exit 99; while true; do sleep 1; done",
                ]
            )
            self.addCleanup(lock_holder.kill)
            import time

            time.sleep(0.3)
        result = subprocess.run(
            ["/bin/bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )
        return result, log.read_text(encoding="utf-8"), data, home

    def test_concurrent_update_fails_fast_on_lock(self) -> None:
        result, calls, _data, _home = self._run_update(hold_lock=True)
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output + calls)
        self.assertIn("Another Floppy update is already running", output)

    def test_restore_failure_keeps_live_db_and_service_stopped(self) -> None:
        # Supervisor readiness fails, so abort_update runs the restore;
        # the staged copy then fails (STUB_RESTORE_FAIL).
        result, calls, data, _home = self._run_update(
            env_extra={"STUB_RESTORE_FAIL": "1", "STUB_SUPERVISOR_FAIL": "1"}
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output + calls)
        # Live DB preserved (staging copy failed before any swap).
        self.assertEqual((data / "db" / "db.sqlite3").read_bytes(), b"live-db")
        self.assertIn("database restoration failed", output)
        self.assertIn(".update-backup-", output)
        # Service must not be (re)started against unrestored data: the
        # pre-readiness start is the only one allowed in the log.
        self.assertEqual(calls.count("systemctl start floppy"), 1, calls)
        # Snapshot store retained for manual recovery.
        stores = list(data.glob(".update-backup-*"))
        self.assertTrue(stores, "snapshot store must be retained")

    def test_unready_app_rolls_back_before_commit(self) -> None:
        result, calls, _data, home = self._run_update(
            env_extra={"STUB_SUPERVISOR_FAIL": "1"}
        )
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output + calls)
        self.assertIn("did not become ready", output)
        # Version marker must not claim the new release.
        marker = home / ".floppy"
        self.assertFalse(marker.exists() and marker.read_text().strip() == "v9.9.9")


if __name__ == "__main__":
    unittest.main()
