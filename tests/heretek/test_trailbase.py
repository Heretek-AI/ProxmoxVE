#!/usr/bin/env python3
"""Regression tests for the TrailBase LXC scripts.

1. frontend/public/json/trailbase.json interface_port is 4000 and the ct
   resources match the installer (2 CPU / 2048 MB / 8 GB, Debian 13).
2. Every curl download to a temp file uses --remove-on-error, the HTTPS
   proto restriction is never applied to the plain-HTTP localhost health
   poll, and the updater removes its temp workdir via an EXIT trap.
3. The admin bootstrap is offline and ordered: `admin list` initializes
   a fresh depot and creates the default admin, then change-email (when
   a custom email is requested) and change-password set the credentials.
   Only a generated admin password is written to disk, 0600 under
   umask 077; a supplied VAR_ADMIN_PASSWORD is never stored.
4. No hardcoded secrets: the generated password comes from
   `openssl rand -hex 24` and no 64-char hex literal ships in the scripts.
5. The install EXIT trap chains the core catch_errors `on_exit` instead
   of replacing it, removes the workdir first, and preserves the status.
6. Updater stop/swap/start failures restore the previous binary and
   restart the service where possible; ct update_script propagates
   updater failure.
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
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "trailbase.json"
INSTALL_PATH = REPO_ROOT / "install" / "trailbase-install.sh"
CT_PATH = REPO_ROOT / "ct" / "trailbase.sh"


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
  printf 'https://github.com/trailbaseio/trailbase/releases/tag/v0.38.0'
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
printf 'ELF fake binary\\n' > "$dest/trail"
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
if [ "$1" = "is-active" ]; then
  if [ "${FAKE_SYSTEMCTL_INACTIVE:-0}" = "1" ]; then exit 3; fi
  exit 0
fi
if [ "$1" = "stop" ] && [ "${FAKE_SYSTEMCTL_FAIL_STOP:-0}" = "1" ]; then
  echo "Failed to stop ${2:-trailbase}.service: simulated failure" >&2
  exit 1
fi
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START:-0}" = "1" ]; then
  echo "Failed to start ${2:-trailbase}.service: simulated failure" >&2
  exit 1
fi
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START_ONCE:-0}" = "1" ]; then
  marker="${FAKE_SYSTEMCTL_LOG}.started-once"
  if [ ! -e "${marker}" ]; then
    touch "${marker}"
    echo "Failed to start ${2:-trailbase}.service: simulated failure" >&2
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


class TrailbaseMetadataTests(unittest.TestCase):
    def test_interface_port_and_resources(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(data["interface_port"], 4000)
        self.assertEqual(data["slug"], "trailbase")
        self.assertIn(8, data["categories"])
        method = data["install_methods"][0]
        self.assertEqual(method["script"], "ct/trailbase.sh")
        self.assertEqual(method["resources"]["cpu"], 2)
        self.assertEqual(method["resources"]["ram"], 2048)
        self.assertEqual(method["resources"]["hdd"], 8)


class TrailbaseStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.updater = extract_updater(cls.install)

    def test_ct_first_lines_are_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertEqual(lines[3], "# shellcheck disable=SC1090")
        self.assertIn("community-scripts/core", lines[4])
        for var in (
            "var_admin_email",
            "VAR_ADMIN_PASSWORD",
            "var_public_url",
            "var_trailbase_version",
        ):
            self.assertIn(f"export {var}=", self.ct)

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
        self.assertGreaterEqual(checked, 2)

    def test_https_proto_never_applied_to_http_poll(self):
        for line in self.install.splitlines():
            if "http://127.0.0.1" in line:
                self.assertNotIn(
                    "--proto '=https'",
                    line,
                    f"HTTPS-only proto restriction breaks plain-HTTP poll: {line.strip()}",
                )

    def test_updater_removes_workdir_on_exit(self):
        self.assertIn("trap cleanup EXIT", self.updater)
        cleanup = re.search(r"cleanup\(\) \{(.*?)\n\}", self.updater, re.S)
        self.assertIsNotNone(cleanup)
        self.assertIn("rm -rf", cleanup.group(1))
        self.assertIn("${workdir}", cleanup.group(1))

    def test_updater_systemctl_start_not_swallowed(self):
        for line in self.updater.splitlines():
            if "systemctl start" in line and "printf" not in line:
                self.assertNotIn("|| true", line, line.strip())

    def test_ct_update_propagates_updater_failure(self):
        self.assertRegex(self.ct, r"if !\s+/usr/local/bin/trailbase-update")
        guard = re.search(
            r"if !\s+/usr/local/bin/trailbase-update[^\n]*\n(?:.*\n)*?\s*fi", self.ct
        )
        self.assertIsNotNone(guard)
        success = self.ct.index('msg_ok "Updated ${APP} successfully!"')
        self.assertLess(guard.start(), success)

    def test_no_hardcoded_secrets(self):
        for text, label in ((self.install, "install"), (self.ct, "ct")):
            self.assertIsNone(
                re.search(r"(?<![0-9a-fA-F])[0-9a-f]{64}(?![0-9a-fA-F])", text),
                f"{label} script must not contain a hardcoded 64-hex secret",
            )
        self.assertIn("openssl rand -hex 24", self.install)

    def test_admin_bootstrap_order_and_storage(self):
        list_idx = self.install.index("admin list")
        email_idx = self.install.index("user change-email -- admin@localhost")
        pw_idx = self.install.index("user change-password --")
        self.assertLess(list_idx, email_idx)
        self.assertLess(email_idx, pw_idx)
        self.assertIn('"$TRAILBASE_DEPOT" admin list', self.install)
        # Only a generated password is persisted, under umask 077 + 0600,
        # and the in-memory copy is dropped afterwards.
        generated_idx = self.install.index('admin_password_generated" -eq 1')
        write_idx = self.install.index('>"$TRAILBASE_PASSWORD_FILE"')
        self.assertLess(generated_idx, write_idx)
        self.assertLess(self.install.index("umask 077"), write_idx)
        self.assertIn('chmod 0600 "$TRAILBASE_PASSWORD_FILE"', self.install)
        self.assertIn("unset VAR_ADMIN_PASSWORD", self.install)

    def test_sonar_findings_cleared(self):
        # shell:S7684: the exported admin-password env var reaching the
        # install script is ALL_CAPS in ct, install and the catalog.
        # shell:S1192: the ct footer is built with printf -v and CL_RESET
        # hoisted, so no empty string literal repeats per line (and the
        # plain-HTTP addresses stay scheme-less).
        self.assertIn('export VAR_ADMIN_PASSWORD="${VAR_ADMIN_PASSWORD:-}"', self.ct)
        self.assertIn("VAR_ADMIN_PASSWORD", self.install)
        for text in (self.ct, self.install):
            self.assertNotIn("var_admin_password", text)
            self.assertNotIn("`", text)
            self.assertNotIn("NOSONAR", text)
        self.assertEqual(self.ct.count("${CL}"), 1)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertNotIn("http://", self.ct)

    def test_install_exit_trap_chains_core_on_exit(self):
        body = re.sub(r"<<'UPDATEEOF'\n.*?\nUPDATEEOF", "", self.install, flags=re.S)
        traps = re.findall(r"(?m)^trap\s+\S+\s+EXIT\s*$", body)
        self.assertEqual(
            traps,
            ["trap _trailbase_install_exit EXIT"],
            "only the chained handler may own the EXIT trap; the core "
            "on_exit installed by catch_errors must keep running",
        )
        handler = re.search(
            r"_trailbase_install_exit\(\) \{(.*?)\n\}", self.install, re.S
        )
        self.assertIsNotNone(handler)
        self.assertIn("local _rc=$?", handler.group(1))
        self.assertIn("on_exit", handler.group(1))

    def test_health_poll_is_time_bounded(self):
        for line in self.install.splitlines():
            if "curl " in line and "127.0.0.1:4000/api/healthcheck" in line:
                self.assertIn("--max-time", line, line.strip())
                self.assertIn("--connect-timeout", line, line.strip())
        self.assertIn("health_deadline", self.install)
        self.assertIn("SECONDS", self.install)

    def test_updater_stages_and_backs_up_before_stopping(self):
        self.assertLess(
            self.updater.index("install -m 0755"), self.updater.index("systemctl stop")
        )
        self.assertLess(
            self.updater.index('cp -p "${BIN}" "${backup}"'),
            self.updater.index("systemctl stop"),
        )
        self.assertIn('mv "${backup}" "${BIN}"', self.updater)
        self.assertIn("does not roll back", self.updater)

    def test_updater_serializes_with_flock_before_backup(self):
        self.assertIn("flock -n 9", self.updater)
        self.assertLess(
            self.updater.index("flock -n 9"),
            self.updater.index('cp -p "${BIN}" "${backup}"'),
        )
        self.assertLess(
            self.updater.index("flock -n 9"),
            self.updater.index("systemctl stop"),
        )
        # The lock-opening exec must not redirect stderr: exec with no
        # command applies the redirection for the rest of the script,
        # hiding the lock-refusal and every recovery diagnostic.
        lock_lines = [line for line in self.updater.splitlines() if "exec 9>" in line]
        self.assertTrue(lock_lines)
        for line in lock_lines:
            self.assertNotIn("2>/dev/null", line, line.strip())

    def test_backup_deleted_only_after_readiness(self):
        gate = self.updater.index("if ! systemctl start trailbase || ! wait_ready")
        delete_at = self.updater.index('rm -f "${backup}"', gate)
        self.assertLess(gate, delete_at)
        self.assertIn("http://127.0.0.1:4000/api/healthcheck", self.updater)

    def test_credentials_terminate_option_parsing(self):
        self.assertIn("user change-email -- admin@localhost", self.install)
        self.assertIn(
            'user change-password -- "$var_admin_email" "$VAR_ADMIN_PASSWORD"',
            self.install,
        )

    def test_public_url_percent_escaped_for_systemd(self):
        self.assertIn("${TRAILBASE_PUBLIC_URL//\\%/%%}", self.install)
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = "\n".join(n["text"] for n in data["notes"])
        self.assertIn("escape a literal %", notes)
        self.assertIn("components add", notes)
        self.assertIn("systemctl restart trailbase", notes)

    def test_health_poll_remaining_guard_precedes_timeout(self):
        lines = self.install.splitlines()
        guard_at = next(
            i for i, l in enumerate(lines) if "remaining <= 0" in l and "break" not in l
        )
        # The first guard is the one right after `remaining=` computation,
        # before poll_timeout selection in the same loop iteration.
        loop_at = next(
            i for i, l in enumerate(lines) if "health_deadline" in l and "while" in l
        )
        first_guard = next(
            i
            for i in range(loop_at, len(lines))
            if "if ((remaining <= 0)); then" in lines[i]
        )
        self.assertIsNotNone(first_guard)
        self.assertIn("poll_timeout=", lines[first_guard + 3])
        self.assertIn("--max-time", "".join(lines[first_guard : first_guard + 12]))

    def test_systemd_unit_shape_and_pins(self):
        self.assertIn("User=trailbase", self.install)
        self.assertIn("--depot=${TRAILBASE_DEPOT}", self.install)
        self.assertIn("--address=0.0.0.0:4000", self.install)
        self.assertIn('TRAILBASE_PINNED_VERSION="v0.37.7"', self.install)
        self.assertIn(
            "trailbase_${image_tag}_${TRAILBASE_ARCH}_linux.zip", self.install
        )
        self.assertIn("trailbase_${tag}_${ARCH}_linux.zip", self.updater)


class TrailbaseUpdaterBehaviorTests(unittest.TestCase):
    """Run the extracted updater against fake curl/unzip/file/systemctl."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.work = root / "trailbase"
        self.work.mkdir()
        real_mv = shutil.which("mv") or "/bin/mv"
        real_cp = shutil.which("cp") or "/bin/cp"
        self._install_stubs(
            {
                "curl": FAKE_CURL,
                "unzip": FAKE_UNZIP,
                "file": FAKE_FILE,
                "systemctl": FAKE_SYSTEMCTL,
                "mv": FAKE_MV.replace("__REAL_MV__", real_mv),
                "cp": FAKE_CP.replace("__REAL_CP__", real_cp),
            }
        )
        (self.work / "trail").write_text("old binary\n", encoding="utf-8")
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        script = (
            extract_updater(install_text)
            .replace("/opt/trailbase", str(self.work))
            .replace("/var/lock/trailbase-update.lock", str(root / "update.lock"))
            .replace("/tmp/trailbase-update.lock", str(root / "update2.lock"))
        )
        self.updater_path = root / "updater.sh"
        self.updater_path.write_text(script, encoding="utf-8")

    def _install_stubs(self, stubs):
        for stub_name, stub_body in stubs.items():
            stub_path = self.bin_dir / stub_name
            stub_path.write_text(stub_body, encoding="utf-8")
            stub_path.chmod(stub_path.stat().st_mode | stat.S_IEXEC)

    def run_updater(self, *extra_env, timeout=30):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_SYSTEMCTL_LOG"] = str(Path(self.tmp.name) / "systemctl.log")
        env.update(dict(p.split("=", 1) for p in extra_env))
        return subprocess.run(
            ["sh", str(self.updater_path)],
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def systemctl_calls(self):
        log = Path(self.tmp.name) / "systemctl.log"
        if not log.exists():
            return []
        return log.read_text(encoding="utf-8").split()

    def test_failed_download_leaves_old_binary_and_no_temp(self):
        result = self.run_updater("FAKE_CURL_FAIL=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )
        self.assertEqual(list(self.work.glob("trail.tmp*")), [])

    def test_failed_stop_restores_service_and_keeps_old_binary(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_STOP=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )
        self.assertEqual(self.systemctl_calls(), ["stop", "start"])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_staged_swap_restarts_old_binary(self):
        result = self.run_updater("FAKE_MV_FAIL_STAGED=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )
        self.assertEqual(self.systemctl_calls(), ["stop", "start"])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_backup_aborts_before_stopping_service(self):
        result = self.run_updater("FAKE_CP_FAIL=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )
        self.assertEqual(self.systemctl_calls(), [])
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_failed_start_restores_previous_binary(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_START_ONCE=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )
        calls = self.systemctl_calls()
        self.assertEqual(calls[:2], ["stop", "start"])
        self.assertIn("stop", calls[2:])
        self.assertEqual(calls.count("start"), 2)
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])

    def test_unready_new_binary_restores_previous_binary(self):
        # systemctl start succeeds (Type=simple) but the service never
        # becomes ready: the backup must be kept and the old binary
        # restored instead of reporting success with a dead service.
        # Two bounded 30s readiness waits (new, then restored) => 90s cap.
        result = self.run_updater("FAKE_SYSTEMCTL_INACTIVE=1", timeout=90)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )

    def test_lock_refusal_message_reaches_stderr(self):
        # Hold the updater lock (same file the updater opens on fd 9),
        # then run a second updater: it must refuse with its diagnostic
        # on stderr and a nonzero exit, not a silent generic failure.
        import fcntl

        lock_path = Path(self.tmp.name) / "update.lock"
        holder = open(lock_path, "w")  # noqa: SIM115 - held for the run below
        self.addCleanup(holder.close)
        fcntl.flock(holder, fcntl.LOCK_EX)
        args = dict(p.split("=", 1) for p in ())
        del args  # updater takes no special env for this case
        result = self.run_updater()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Another trailbase-update is already running", result.stderr)
        self.assertEqual(
            (self.work / "trail").read_text(encoding="utf-8"), "old binary\n"
        )
        self.assertEqual(self.systemctl_calls(), [])

    def test_successful_update_replaces_binary(self):
        result = self.run_updater()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "ELF fake binary", (self.work / "trail").read_text(encoding="utf-8")
        )
        self.assertEqual(list(self.work.glob("*.tmp.*")), [])
        self.assertEqual(list(self.work.glob("*.bak.*")), [])


class TrailbaseExitTrapBehaviorTests(unittest.TestCase):
    """Run the extracted install EXIT handler against a stub core on_exit."""

    def run_handler(self, exit_code):
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        handler = re.search(
            r"_trailbase_install_exit\(\) \{.*?\n\}", install_text, re.S
        )
        self.assertIsNotNone(handler, "_trailbase_install_exit handler not found")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workdir = root / "work"
            workdir.mkdir()
            (workdir / "download.bin").write_text("payload", encoding="utf-8")
            log = root / "on_exit.log"
            script = root / "handler.sh"
            script_text = (
                "#!/usr/bin/env bash\n"
                "set -Ee\n"
                f'workdir="{workdir}"\n'
                "on_exit() {\n"
                "  local rc=$?\n"
                f'  echo "$rc" > "{log}"\n'
                '  exit "$rc"\n'
                "}\n"
                "trap on_exit EXIT\n"
                f"{handler.group(0)}\n"
                "trap _trailbase_install_exit EXIT\n"
                f"exit {exit_code}\n"
            )
            script.write_text(script_text, encoding="utf-8")
            result = subprocess.run(
                ["bash", str(script)], capture_output=True, text=True, timeout=30
            )
            self.assertFalse(workdir.exists(), "workdir must be removed")
            return result.returncode, log.read_text(encoding="utf-8").strip()

    def test_exit_status_reaches_on_exit_unchanged(self):
        # 0 proves on_exit still runs after a clean exit; 7 proves the
        # chained handler preserves a failure status across its cleanup.
        for exit_code in (0, 7):
            with self.subTest(exit_code=exit_code):
                rc, on_exit_rc = self.run_handler(exit_code)
                self.assertEqual(rc, exit_code)
                self.assertEqual(on_exit_rc, str(exit_code))


if __name__ == "__main__":
    unittest.main()
