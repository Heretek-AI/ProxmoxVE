#!/usr/bin/env python3
"""Regression tests for the Convex self-hosted LXC scripts.

1. frontend/public/json/convex.json interface_port is 3210: the backend
   serves HTTP on 3210 (API/CLI) and verified live that GET / and
   GET /version return 200; 3211 is the HTTP Actions site proxy.
2. Every curl download to a temp file uses --remove-on-error, the HTTPS
   proto restriction is never applied to the plain-HTTP localhost health
   poll, and the updater removes its temp workdir via an EXIT trap.
3. A failed `systemctl start` in the updater must not be swallowed and
   ct/convex.sh update_script must propagate the failure.
4. No hardcoded instance secret: the install script generates it with
   openssl rand -hex 32, stores it 0600, and validates the 64-hex shape.
5. Node runtime: setup_nodejs installs a backend-supported Node (v22/24/26)
   and the install proves the convex service user can execute it.
6. The install EXIT trap chains the core catch_errors `on_exit` instead of
   replacing it, removes the workdir first, and preserves the exit status.
7. Credential files are written under umask 077 (restored afterwards), so
   they are never briefly world-readable before their chmod 0600.
8. Backend origins (--convex-origin/--convex-site) default to the container
   IP, are operator-overridable, validated, and persisted in convex.env.
9. The health poll is time-bounded (--max-time/--connect-timeout inside an
   overall ~30s budget), and updater stop/swap/start failures restore the
   previous binary and restart the service where possible.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "convex.json"
INSTALL_PATH = REPO_ROOT / "install" / "convex-install.sh"
CT_PATH = REPO_ROOT / "ct" / "convex.sh"


def extract_updater(install_text: str) -> str:
    match = re.search(r"<<'UPDATEEOF'\n(.*?)\nUPDATEEOF", install_text, re.S)
    if not match:
        raise AssertionError("updater heredoc (UPDATEEOF) not found in install script")
    return match.group(1)


FAKE_CURL = """#!/bin/sh
out=""
remove_on_error=0
url_effective=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --remove-on-error) remove_on_error=1; shift ;;
    *url_effective*) url_effective=1; shift ;;
    *) shift ;;
  esac
done
if [ "$url_effective" = "1" ]; then
  printf 'https://github.com/get-convex/convex-backend/releases/tag/precompiled-2026-12-01-abc1234'
  exit 0
fi
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
  printf 'partial-download' > "$out"
  if [ "$remove_on_error" = "1" ]; then rm -f "$out"; fi
  echo "curl: (22) simulated download failure" >&2
  exit 22
fi
printf 'fake zip contents' > "$out"
exit 0
"""

FAKE_UNZIP = """#!/bin/sh
dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) dest="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'ELF fake binary\\n' > "$dest/convex-local-backend"
exit 0
"""

FAKE_FILE = """#!/bin/sh
echo "$1: ELF 64-bit LSB pie executable"
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
if [ -n "${FAKE_SYSTEMCTL_LOG:-}" ]; then
  echo "$1" >> "${FAKE_SYSTEMCTL_LOG}"
fi
if [ "$1" = "stop" ] && [ "${FAKE_SYSTEMCTL_FAIL_STOP:-0}" = "1" ]; then
  echo "Failed to stop ${2:-convex}.service: simulated failure" >&2
  exit 1
fi
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START:-0}" = "1" ]; then
  echo "Failed to start ${2:-convex}.service: simulated failure" >&2
  exit 1
fi
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START_ONCE:-0}" = "1" ]; then
  marker="${FAKE_SYSTEMCTL_LOG}.started-once"
  if [ ! -e "${marker}" ]; then
    touch "${marker}"
    echo "Failed to start ${2:-convex}.service: simulated failure" >&2
    exit 1
  fi
fi
exit 0
"""

FAKE_MV = """#!/bin/sh
case "$1" in
  *'.tmp.'*)
    if [ "${FAKE_MV_FAIL_STAGED:-0}" = "1" ]; then
      echo "mv: simulated rename failure" >&2
      exit 1
    fi
    ;;
esac
exec __REAL_MV__ "$@"
"""

FAKE_CP = """#!/bin/sh
if [ "${FAKE_CP_FAIL:-0}" = "1" ]; then
  echo "cp: simulated failure" >&2
  exit 1
fi
exec __REAL_CP__ "$@"
"""


class ConvexMetadataTests(unittest.TestCase):
    def test_interface_port_is_backend_api(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(
            data["interface_port"],
            3210,
            "3210 is the Convex backend HTTP API (CONVEX_SELF_HOSTED_URL); "
            "the dashboard is a separate upstream service and not installed",
        )
        self.assertEqual(data["slug"], "convex")
        self.assertEqual(data["install_methods"][0]["script"], "ct/convex.sh")

    def test_beacon_note_describes_recurring_hourly_beacon(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(note["text"] for note in data["notes"])
        self.assertNotIn("once per run", notes)
        self.assertIn("one-hour", notes)
        self.assertIn("systemctl restart convex", notes)
        self.assertIn("CONVEX_ORIGIN", notes)


class ConvexStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.updater = extract_updater(cls.install)

    def test_every_curl_to_temp_uses_remove_on_error(self):
        checked = 0
        for line in self.install.splitlines():
            if "curl " in line and "-o " in line and "-o /dev/null" not in line:
                self.assertIn(
                    "--remove-on-error",
                    line,
                    f"curl download without --remove-on-error leaks temp file: {line.strip()}",
                )
                checked += 1
        self.assertGreaterEqual(checked, 1)

    def test_https_proto_never_applied_to_http_poll(self):
        for line in self.install.splitlines():
            if "http://" in line:
                self.assertNotIn(
                    "--proto '=https'",
                    line,
                    f"HTTPS-only proto restriction breaks plain-HTTP poll: {line.strip()}",
                )

    def test_updater_removes_workdir_on_exit(self):
        match = re.search(r"trap\s+(\S+)\s+EXIT", self.updater)
        self.assertIsNotNone(match, "updater must clean up on EXIT")
        cleanup = re.search(
            r"cleanup\(\) \{(.*?)\n\}", self.updater, re.S
        )
        self.assertIsNotNone(cleanup, "updater cleanup function is required")
        self.assertIn("rm -rf", cleanup.group(1))
        self.assertIn("${workdir}", cleanup.group(1))

    def test_updater_systemctl_start_not_swallowed(self):
        for line in self.updater.splitlines():
            if "systemctl start" in line and "printf" not in line:
                self.assertNotIn("|| true", line, line.strip())

    def test_ct_update_propagates_updater_failure(self):
        self.assertRegex(
            self.ct,
            r"if !\s+/opt/convex/convex-update-src",
            "ct update_script must guard the updater so failure exits non-zero",
        )
        guard = re.search(
            r"if !\s+/opt/convex/convex-update-src[^\n]*\n(?:.*\n)*?\s*fi", self.ct
        )
        self.assertIsNotNone(guard)
        success = self.ct.index('msg_ok "Updated ${APP} successfully!"')
        self.assertLess(guard.start(), success)

    def test_no_hardcoded_instance_secret(self):
        for text, label in ((self.install, "install"), (self.ct, "ct")):
            self.assertIsNone(
                re.search(r"(?<![0-9a-fA-F])[0-9a-f]{64}(?![0-9a-fA-F])", text),
                f"{label} script must not contain a hardcoded 64-hex secret",
            )
        self.assertIn("openssl rand -hex 32", self.install)
        self.assertIn("chmod 0600", self.install)

    def test_node_runtime_installed_and_usable_by_service_user(self):
        self.assertRegex(
            self.install,
            r'NODE_VERSION="22"\s+setup_nodejs',
            "a backend-supported Node (v22/v24/v26) must be installed",
        )
        self.assertIn("runuser -u convex -- node --version", self.install)
        for ver in ("v22.*", "v24.*", "v26.*"):
            self.assertIn(ver, self.install)

    def test_install_exit_trap_chains_core_on_exit(self):
        body = re.sub(
            r"<<'UPDATEEOF'\n.*?\nUPDATEEOF", "", self.install, flags=re.S
        )
        traps = re.findall(r"(?m)^trap\s+\S+\s+EXIT\s*$", body)
        self.assertEqual(
            traps,
            ["trap _convex_install_exit EXIT"],
            "only the chained handler may own the EXIT trap; the core "
            "on_exit installed by catch_errors must keep running",
        )
        self.assertNotIn("trap 'rm -rf \"${workdir}\"' EXIT", body)
        handler = re.search(
            r"_convex_install_exit\(\) \{(.*?)\n\}", self.install, re.S
        )
        self.assertIsNotNone(handler)
        self.assertIn("local _rc=$?", handler.group(1))
        self.assertIn("on_exit", handler.group(1))

    def test_credentials_written_under_restrictive_umask(self):
        umask_idx = self.install.index("umask 077")
        for write in (
            '>"$CONVEX_SECRET_FILE"',
            '>"$CONVEX_ENV_FILE"',
            '>"$CONVEX_ADMIN_KEY_FILE"',
        ):
            self.assertLess(
                umask_idx,
                self.install.index(write),
                f"umask 077 must precede the credential write {write}",
            )
        chown_idx = self.install.index('chown convex:convex "$CONVEX_ADMIN_KEY_FILE"')
        self.assertGreater(
            self.install.index('umask "$_old_umask"'), chown_idx
        )

    def test_backend_origins_configured_and_persisted(self):
        execstart = next(
            line for line in self.install.splitlines() if line.startswith("ExecStart=")
        )
        self.assertIn("--convex-origin", execstart)
        self.assertIn("--convex-site", execstart)
        self.assertIn("${CONVEX_ORIGIN}", execstart)
        self.assertIn("${CONVEX_SITE}", execstart)
        self.assertIn("CONVEX_ORIGIN=${CONVEX_ORIGIN}", self.install)
        self.assertIn("CONVEX_SITE=${CONVEX_SITE}", self.install)
        self.assertIn("hostname -I", self.install)
        self.assertIn("var_convex_origin", self.install)
        self.assertIn("var_convex_site", self.install)

    def test_health_poll_is_time_bounded(self):
        for line in self.install.splitlines():
            if "curl " in line and "127.0.0.1:3210/version" in line:
                self.assertIn("--max-time", line, line.strip())
                self.assertIn("--connect-timeout", line, line.strip())
        self.assertIn("health_deadline", self.install)
        self.assertIn("SECONDS", self.install)

    def test_updater_stages_and_backs_up_before_stopping(self):
        stage_idx = self.updater.index('"${staged}"')
        # The staging install line must precede the service stop.
        self.assertLess(
            self.updater.index("install -m 0755"), self.updater.index("systemctl stop")
        )
        self.assertLess(stage_idx, self.updater.index("systemctl stop"))
        self.assertLess(
            self.updater.index('cp -p "${BIN}" "${backup}"'),
            self.updater.index("systemctl stop"),
        )
        self.assertIn('mv "${backup}" "${BIN}"', self.updater)
        self.assertIn("does not roll back", self.updater)

    def test_systemd_unit_shape(self):
        self.assertIn("EnvironmentFile=", self.install)
        self.assertIn("User=convex", self.install)
        self.assertIn("--port 3210", self.install)
        self.assertIn("--site-proxy-port 3211", self.install)


class ConvexUpdaterBehaviorTests(unittest.TestCase):
    """Run the extracted updater against fake curl/unzip/file/systemctl."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.work = root / "convex"
        self.work.mkdir()
        real_mv = shutil.which("mv") or "/bin/mv"
        real_cp = shutil.which("cp") or "/bin/cp"
        for name, body in (
            ("curl", FAKE_CURL),
            ("unzip", FAKE_UNZIP),
            ("file", FAKE_FILE),
            ("systemctl", FAKE_SYSTEMCTL),
            ("mv", FAKE_MV.replace("__REAL_MV__", real_mv)),
            ("cp", FAKE_CP.replace("__REAL_CP__", real_cp)),
        ):
            path = self.bin_dir / name
            path.write_text(body, encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IEXEC)
        (self.work / "convex-local-backend").write_text(
            "old backend\n", encoding="utf-8"
        )
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        script = extract_updater(install_text).replace("/opt/convex", str(self.work))
        self.updater_path = root / "updater.sh"
        self.updater_path.write_text(script, encoding="utf-8")

    def run_updater(self, *extra_env):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_SYSTEMCTL_LOG"] = str(Path(self.tmp.name) / "systemctl.log")
        env.update(dict(p.split("=", 1) for p in extra_env))
        return subprocess.run(
            ["sh", str(self.updater_path)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_failed_download_leaves_old_binary_and_no_temp(self):
        result = self.run_updater("FAKE_CURL_FAIL=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
            "existing binary must be untouched on download failure",
        )
        leftovers = list(self.work.glob("convex-local-backend.tmp*"))
        self.assertEqual(leftovers, [], f"temp binary leaked: {leftovers}")

    def test_failed_systemctl_start_exits_nonzero_with_diagnostics(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_START=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Failed to start", result.stderr)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
            "the old binary must be restored when the new one will not start",
        )

    def systemctl_calls(self):
        log = Path(self.tmp.name) / "systemctl.log"
        if not log.exists():
            return []
        return log.read_text(encoding="utf-8").split()

    def test_failed_stop_restores_service_and_keeps_old_binary(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_STOP=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
        )
        self.assertEqual(self.systemctl_calls(), ["stop", "start"])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_staged_swap_restarts_old_binary(self):
        result = self.run_updater("FAKE_MV_FAIL_STAGED=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
        )
        self.assertEqual(self.systemctl_calls(), ["stop", "start"])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_backup_aborts_before_stopping_service(self):
        result = self.run_updater("FAKE_CP_FAIL=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
        )
        self.assertEqual(self.systemctl_calls(), [])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_start_restores_previous_binary(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_START_ONCE=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
            "previous binary must be restored when the new one will not start",
        )
        self.assertEqual(self.systemctl_calls(), ["stop", "start", "start"])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_start_without_backup_is_reported(self):
        (self.work / "convex-local-backend").unlink()
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_START=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No previous binary", result.stderr)
        self.assertEqual(self.systemctl_calls(), ["stop", "start"])

    def test_successful_update_replaces_binary(self):
        result = self.run_updater()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "ELF fake binary",
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
        )
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])


class ConvexExitTrapBehaviorTests(unittest.TestCase):
    """Run the extracted install EXIT handler against a stub core on_exit."""

    def run_handler(self, exit_code):
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        handler = re.search(
            r"_convex_install_exit\(\) \{.*?\n\}", install_text, re.S
        )
        self.assertIsNotNone(handler, "_convex_install_exit handler not found")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workdir = root / "work"
            workdir.mkdir()
            (workdir / "download.bin").write_text("payload", encoding="utf-8")
            log = root / "on_exit.log"
            script = root / "handler.sh"
            script.write_text(
                "\n".join(
                    [
                        "#!/usr/bin/env bash",
                        "set -Ee",
                        f'workdir="{workdir}"',
                        "on_exit() {",
                        "  local rc=$?",
                        f'  echo "$rc" > "{log}"',
                        "  exit \"$rc\"",
                        "}",
                        "trap on_exit EXIT",
                        handler.group(0),
                        "trap _convex_install_exit EXIT",
                        f"exit {exit_code}",
                        "",
                    ]
                ),
                encoding="utf-8",
            )
            result = subprocess.run(
                ["bash", str(script)], capture_output=True, text=True, timeout=30
            )
            self.assertFalse(workdir.exists(), "workdir must be removed")
            return result.returncode, log.read_text(encoding="utf-8").strip()

    def test_success_exit_preserves_zero_and_runs_on_exit_after_cleanup(self):
        rc, on_exit_rc = self.run_handler(0)
        self.assertEqual(rc, 0)
        self.assertEqual(on_exit_rc, "0")

    def test_failure_exit_status_reaches_on_exit_unchanged(self):
        rc, on_exit_rc = self.run_handler(7)
        self.assertEqual(rc, 7)
        self.assertEqual(on_exit_rc, "7")


if __name__ == "__main__":
    unittest.main()
