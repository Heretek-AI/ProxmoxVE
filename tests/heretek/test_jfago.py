#!/usr/bin/env python3
"""Regression tests for the jfa-go ct installer.

Covers the update-ordering contract (mollysocket PR #690 review lessons,
applied to jfa-go's checksum-verified manual download):

* The release is downloaded, SHA256-verified against the upstream
  ``checksums.txt``, extracted, and run-checked (``jfa-go -help`` exits 0;
  jfa-go has no ``--version`` flag) BEFORE the service is stopped. The
  service is then stopped so ``create_backup`` copies a quiet Badger
  database (a live copy can capture a MANIFEST referencing a table the
  copy missed). Any failure before the stop — network, checksum
  mismatch, missing or unrunnable staged binary — leaves the service
  running with the old binary and version untouched; a backup failure
  restarts the service before aborting. ``JFA_GO_VERSION`` is validated
  and passed as the release-check pin before the check, so a pinned
  version applies even when the installed one equals upstream latest.
* The recorded version (``~/.jfa-go``) is written only after the new binary
  is verified running, so a failed update is retried on the next run; the
  backup store is discarded only after that success, so the next update
  captures a fresh generation instead of the first update's stale copy.
* The staging directory is removed on every abort path, including the
  ``create_backup`` self-exit path (EXIT trap chained to core ``on_exit``
  with the exit status preserved).

Also pins the fork contract: fixed first lines, ``"os": "Debian"`` in the
frontend JSON, port 8056, and the TLS-proxy / credentials notes.

The functional tests extract ``update_script`` from ``ct/jfa-go.sh``,
redirect ``/opt/jfa-go`` into a temp dir, stub the core helpers plus
``curl``/``unzip`` (the checksum stub emits the real SHA256 of the fake zip
payload, so the genuine ``sha256sum -c`` verification runs), and drive the
real function. Requires: bash, sha256sum.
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
CT_SCRIPT = REPO_ROOT / "ct" / "jfa-go.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "jfa-go-install.sh"
JSON_FILE = REPO_ROOT / "frontend" / "public" / "json" / "jfa-go.json"

FAKE_ZIP = "jfa-go-fake-zip-payload-9.9.9"


def _extract_update_script(source: str) -> str:
    lines = source.splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    # The function ends at the first closing brace in column 0.
    end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}")
    return "".join(lines[start : end + 1])


def _extract_staging_handler(source: str) -> str:
    lines = source.splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith("_jfa_go_staging_exit() {")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}")
    return "".join(lines[start : end + 1])


def _executable_lines(source: str) -> list[str]:
    return [
        line.strip()
        for line in source.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


HARNESS_TEMPLATE = """\
#!/usr/bin/env bash
APP="jfa-go"
FAKE_ZIP="__FAKE_ZIP__"
CURL_HTTPS_PROTO="=https"
# The update runs in a subshell below that enables the production
# error mode (core catch_errors: set -Ee + ERR trap), so a bare
# status-1 helper call aborts there exactly as in production; the
# ERR trap records any firing so tests can assert none occurred on
# the graceful paths.
msg_info() { :; }
msg_ok() { :; }
msg_error() { echo "ERROR: $*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
on_exit() {
  local rc=$?
  echo "on_exit:$rc" >> "$LOG"
  exit "$rc"
}
create_backup() {
  echo "create_backup" >> "$LOG"
  if [[ -n "${BACKUP_DIR:-}" ]]; then
    mkdir -p "$BACKUP_DIR" && touch "$BACKUP_DIR/.manifest"
  fi
  # Mirror the real helper: on failure it exits the script itself.
  if [[ "${STUB_BACKUP_FAIL:-0}" == "1" ]]; then exit 1; fi
}
check_for_gh_release() {
  echo "check_for_gh_release pin=${3:-}" >> "$LOG"
  if [[ -n "${STUB_CHECK_RC:-}" ]]; then return "$STUB_CHECK_RC"; fi
  local target="${3:-v9.9.9}"
  target="${target#v}"
  local current=""
  if [[ -f "$HOME/.jfa-go" ]]; then current="$(cat "$HOME/.jfa-go")"; fi
  [[ "$current" != "$target" ]]
}
dpkg() { echo amd64; }
chown() { :; }
systemctl() { echo "systemctl $*" >> "$LOG"; return 0; }
curl() {
  local out="" url="" prev="" arg
  for arg in "$@"; do
    case "$prev" in -o) out="$arg" ;; esac
    case "$arg" in http://* | https://*) url="$arg" ;; esac
    prev="$arg"
  done
  echo "curl ${url##*/}" >> "$LOG"
  if [[ "${STUB_DL_MODE:-ok}" == "fail" ]]; then return 22; fi
  case "$url" in
    *checksums.txt)
      local sum=""
      if [[ "${STUB_DL_MODE:-ok}" == "badsum" ]]; then
        sum="0000000000000000000000000000000000000000000000000000000000000000"
      else
        sum="$(printf '%s' "$FAKE_ZIP" | sha256sum | cut -d' ' -f1)"
      fi
      printf '%s  jfa-go_%s_Linux_x86_64.zip\\n' "$sum" "${JFA_GO_VERSION:-9.9.9}" > "$out"
      ;;
    *.zip)
      printf '%s' "$FAKE_ZIP" > "$out"
      ;;
    *)
      if [[ -n "$out" ]]; then
        printf '{"tag_name":"v9.9.9"}\\n' > "$out"
      else
        printf '{"tag_name":"v9.9.9"}\\n'
      fi
      ;;
  esac
}
unzip() {
  echo "unzip" >> "$LOG"
  local dest="" prev="" arg
  for arg in "$@"; do
    case "$prev" in -d) dest="$arg" ;; esac
    prev="$arg"
  done
  [[ -n "$dest" ]] || return 9
  mkdir -p "$dest"
  case "${STUB_FETCH_MODE:-ok}" in
    bad) printf '#!/bin/sh\\nexit 1\\n' > "$dest/jfa-go"; chmod +x "$dest/jfa-go" ;;
    missing) : ;;
    *) printf '#!/bin/sh\\necho "jfa-go 9.9.9"\\nexit 0\\n' > "$dest/jfa-go"; chmod +x "$dest/jfa-go" ;;
  esac
  return 0
}
__STAGING_HANDLER__
__UPDATE_SCRIPT__
# update_script runs in a subshell under the production error mode
# (set -Ee + ERR trap, as core catch_errors installs it), so errexit
# semantics match the real top-level invocation. The parent disables
# errexit only around the subshell so it can record the status after
# a failure; a || guard would instead suppress errexit inside the
# subshell too and mask exactly the failures being tested.
set +e
(
  set -Ee -o pipefail
  trap 'echo "ERR_TRAP" >>"$LOG"' ERR
  update_script
)
rc=$?
set -e
echo "exit:$rc" >> "$LOG"
"""


class JfaGoStaticTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct_source = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install_source = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.json_data = json.loads(JSON_FILE.read_text(encoding="utf-8"))
        cls.notes = "\n".join(note["text"] for note in cls.json_data["notes"])

    def test_ct_first_lines_are_fixed(self) -> None:
        lines = self.ct_source.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertEqual(
            lines[2],
            '_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"',
        )
        self.assertEqual(lines[3], 'readonly CURL_HTTPS_PROTO="=https"')
        self.assertEqual(lines[4], "# shellcheck disable=SC1090")
        self.assertTrue(lines[5].startswith('source "$_cs_boot"'))

    def test_sonar_findings_cleared(self) -> None:
        # shell:S1192: the https-only proto is hoisted into
        # CURL_HTTPS_PROTO (value pinned here) in both scripts instead of
        # repeating the '=https' literal at every curl call site.
        # shell:S5332: the plain-HTTP footer address is scheme-less.
        # shell:S1192 (empty literal): the footer is built with printf -v
        # and CL_RESET hoisted. shell:S7689: no backtick substitution
        # (including in comments) remains. shell:S7679: abort_update
        # assigns $1 to a local before use.
        for text in (self.ct_source, self.install_source):
            self.assertIn('CURL_HTTPS_PROTO="=https"', text)
            self.assertNotIn("--proto '=https'", text)
            self.assertNotIn("--proto-redir '=https'", text)
            self.assertIn('--proto "${CURL_HTTPS_PROTO}"', text)
            self.assertNotIn("`", text)
            self.assertNotIn("NOSONAR", text)
        self.assertNotIn("http://${IP}:8056", self.ct_source)
        self.assertIn("'%s%s%s%s:8056%s'", self.ct_source)
        self.assertEqual(self.ct_source.count("${CL}"), 1)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct_source)
        self.assertIn('local abort_reason="$1"', self.ct_source)

    def test_json_contract(self) -> None:
        data = self.json_data
        self.assertEqual(data["slug"], "jfa-go")
        self.assertEqual(data["categories"], [13])
        self.assertEqual(data["type"], "ct")
        self.assertTrue(data["updateable"])
        self.assertFalse(data["privileged"])
        self.assertEqual(data["interface_port"], 8056)
        self.assertEqual(data["config_path"], "/opt/jfa-go/config.ini")
        method = data["install_methods"][0]
        self.assertEqual(method["script"], "ct/jfa-go.sh")
        self.assertEqual(method["resources"]["os"], "Debian")
        self.assertEqual(method["resources"]["version"], "13")

    def test_json_notes_cover_tls_credentials_and_checksums(self) -> None:
        self.assertIn("plain HTTP on port 8056", self.notes)
        self.assertIn("TLS reverse proxy", self.notes)
        self.assertIn(
            "/opt/jfa-go/config.ini stores the Jellyfin credentials", self.notes
        )
        self.assertIn("0640", self.notes)
        self.assertIn("checksums.txt", self.notes)
        self.assertIn("self-updater stays off", self.notes)
        # The update deletes its backup store after a verified success,
        # so the catalog must not present it as a standing restore point.
        self.assertIn("a successful update deletes it", self.notes)
        self.assertIn("only after a failed update", self.notes)

    def test_update_verifies_before_stopping(self) -> None:
        update = _extract_update_script(self.ct_source)
        executable = _executable_lines(update)
        stop_line = next(
            i for i, line in enumerate(executable) if "systemctl stop jfa-go" in line
        )
        download_at = next(
            i
            for i, line in enumerate(executable)
            if "Linux_${asset_suffix}.zip" in line
        )
        checksum_at = next(
            i for i, line in enumerate(executable) if "sha256sum -c" in line
        )
        verify_at = next(i for i, line in enumerate(executable) if " -help " in line)
        backup_at = next(
            i
            for i, line in enumerate(executable)
            if "create_backup /opt/jfa-go/jfa-go" in line
        )
        self.assertLess(download_at, stop_line)
        self.assertLess(checksum_at, stop_line)
        self.assertLess(verify_at, stop_line)
        # The service stops before create_backup so the Badger database
        # is quiet during the copy; on failure the updater restarts it.
        self.assertLess(stop_line, backup_at)
        # create_backup exits the script itself on failure, so the staging
        # dir must be removed from EXIT cleanup until the update deploys.
        # The handler chains to core's on_exit (never `trap - EXIT`) and
        # preserves the exit status across the rm.
        trap_line = next(
            line for line in executable if line.startswith("trap _jfa_go_staging_exit")
        )
        self.assertIn("EXIT", trap_line)
        self.assertIn("_jfa_go_staging_exit() {", self.ct_source)
        self.assertIn("local _rc=$?", self.ct_source)
        self.assertIn('(exit "$_rc")', self.ct_source)
        self.assertIn("on_exit", self.ct_source)
        self.assertNotIn("trap - EXIT", update)
        self.assertGreaterEqual(update.count("trap on_exit EXIT"), 2)
        # JFA_GO_VERSION is validated and pinned before the release check.
        pin_at = update.index("jfa_go_pin=")
        check_at = update.index(
            'check_for_gh_release "jfa-go" "hrfee/jfa-go" "$jfa_go_pin"'
        )
        self.assertLess(pin_at, check_at)
        # The helper status is preserved: 0 deploys, 1 skips, anything
        # else (250 unavailable pin, 22 API, 6/7/73 network/temp) fails.
        # The call is captured inside an if/else: under core's
        # set -Ee a bare status-1 return trips errexit/ERR trap and
        # fails an already-current update instead of skipping it.
        self.assertIn('if check_for_gh_release "jfa-go" "hrfee/jfa-go"', update)
        self.assertIn("jfa_go_check_rc=0", update)
        self.assertIn("jfa_go_check_rc=$?", update)
        self.assertIn('"$jfa_go_check_rc" -ne 1', update)
        self.assertLess(check_at, update.index("jfa_go_check_rc=$?"))
        self.assertLess(
            update.index("jfa_go_check_rc=$?"),
            update.index('if [[ "$jfa_go_check_rc" -eq 0 ]]'),
        )
        # The recorded version is written only after the new service is
        # verified active, so a failed update is retried next run; the
        # backup store is discarded only after that success.
        active_at = update.index("systemctl is-active --quiet jfa-go")
        record_at = update.index('>"$HOME/.jfa-go"')
        self.assertLess(active_at, record_at)
        self.assertLess(record_at, update.index('rm -rf "${jfa_go_backup_store}"'))

    def test_install_verifies_checksum_before_installing_binary(self) -> None:
        lines = _executable_lines(self.install_source)
        checksum_at = next(i for i, line in enumerate(lines) if "sha256sum -c" in line)
        binary_at = next(
            i for i, line in enumerate(lines) if line.startswith("install -m 0755")
        )
        self.assertLess(checksum_at, binary_at)
        self.assertIn("enabled = false", self.install_source)
        # Without first_run=true the binary blocks on Jellyfin-auth retries
        # before serving the setup wizard (verified against v0.6.0).
        self.assertIn("first_run = true", self.install_source)
        self.assertIn("User=jfa-go", self.install_source)
        self.assertIn("-port 8056", self.install_source)
        self.assertIn("ProtectSystem=strict", self.install_source)
        # Install scripts run via FUNCTIONS_FILE_PATH injection; the ct
        # bootstrap does not apply (documented exception, prestashop PR).
        self.assertIn("FUNCTIONS_FILE_PATH", self.install_source)
        self.assertIn("does not apply here", self.install_source)

    def test_scripts_pass_bash_syntax_check(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            proc = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")


class JfaGoUpdateFlowTest(unittest.TestCase):
    """Drive the real update_script with stubbed core helpers and downloads."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        if shutil.which("sha256sum") is None:
            self.skipTest("sha256sum not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="jfago-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.opt_dir = self.tmp / "opt" / "jfa-go"
        self.opt_dir.mkdir(parents=True)
        self.installed = self.opt_dir / "jfa-go"
        self.installed.write_text(
            "#!/bin/sh\necho 'jfa-go 1.0.0'\nexit 0\n", encoding="utf-8"
        )
        self.installed.chmod(0o755)
        (self.opt_dir / "config.ini").write_text("[updates]\nenabled = false\n")
        (self.opt_dir / "db").mkdir()

        self.home = self.tmp / "home"
        self.home.mkdir()
        (self.home / ".jfa-go").write_text("1.0.0\n", encoding="utf-8")

        self.stage_tmp = self.tmp / "stagetmp"
        self.stage_tmp.mkdir()
        self.log = self.tmp / "calls.log"

        source = CT_SCRIPT.read_text(encoding="utf-8")
        update_script = _extract_update_script(source).replace(
            "/opt/jfa-go", str(self.opt_dir)
        )
        harness = self.home / "harness.sh"
        harness.write_text(
            HARNESS_TEMPLATE.replace("__FAKE_ZIP__", FAKE_ZIP)
            .replace("__STAGING_HANDLER__", _extract_staging_handler(source))
            .replace("__UPDATE_SCRIPT__", update_script),
            encoding="utf-8",
        )
        self.harness = harness

    def _run_update(
        self,
        dl_mode: str = "ok",
        fetch_mode: str = "ok",
        backup_fail: bool = False,
        installed_version: str | None = None,
        jfa_go_version: str = "9.9.9",
        check_rc: str = "",
    ) -> tuple[int, list[str]]:
        if installed_version is not None:
            (self.home / ".jfa-go").write_text(
                f"{installed_version}\n", encoding="utf-8"
            )
        self.backup_store = self.tmp / "backup-store"
        env = dict(os.environ)
        env.update(
            {
                "HOME": str(self.home),
                "LOG": str(self.log),
                "TMPDIR": str(self.stage_tmp),
                "BACKUP_DIR": str(self.backup_store),
                "JFA_GO_VERSION": jfa_go_version,
                "STUB_DL_MODE": dl_mode,
                "STUB_FETCH_MODE": fetch_mode,
                "STUB_BACKUP_FAIL": "1" if backup_fail else "0",
                "STUB_CHECK_RC": check_rc,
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
        recorded = (
            self.log.read_text(encoding="utf-8").splitlines()
            if self.log.exists()
            else []
        )
        # The harness records its final exit status as the last exit: line;
        # fall back to the process status when the harness died before
        # recording one (e.g. a stubbed helper aborted the source).
        for entry in reversed(recorded):
            if entry.startswith("exit:"):
                return int(entry.split(":", 1)[1]), recorded
        return proc.returncode, recorded

    def _assert_service_untouched(self, **kwargs: str | bool) -> None:
        rc, lines = self._run_update(**kwargs)  # type: ignore[arg-type]
        self.assertNotEqual(rc, 0, f"update {kwargs} must fail, log={lines}")
        self.assertNotIn("systemctl stop jfa-go", lines)
        self.assertNotIn("systemctl start jfa-go", lines)
        self.assertEqual((self.home / ".jfa-go").read_text(encoding="utf-8"), "1.0.0\n")
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_download_failure_leaves_service_running(self) -> None:
        self._assert_service_untouched(dl_mode="fail")

    def test_checksum_mismatch_leaves_service_running(self) -> None:
        self._assert_service_untouched(dl_mode="badsum")

    def test_unrunnable_staged_binary_leaves_service_running(self) -> None:
        self._assert_service_untouched(fetch_mode="bad")

    def test_missing_staged_binary_leaves_service_running(self) -> None:
        self._assert_service_untouched(fetch_mode="missing")

    def test_backup_failure_restarts_service_and_retains_backup(self) -> None:
        rc, lines = self._run_update(backup_fail=True)
        self.assertNotEqual(rc, 0, f"log={lines}")
        self.assertIn("create_backup", lines)
        # Quiet-db contract: stop before the copy, restart after the
        # failed backup so the service is not stranded stopped.
        stop_at = lines.index("systemctl stop jfa-go")
        backup_at = lines.index("create_backup")
        start_at = max(
            i for i, line in enumerate(lines) if line == "systemctl start jfa-go"
        )
        self.assertLess(stop_at, backup_at)
        self.assertLess(backup_at, start_at)
        self.assertEqual((self.home / ".jfa-go").read_text(encoding="utf-8"), "1.0.0\n")
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(list(self.stage_tmp.iterdir()), [])
        # Failed update retains the backup generation for the retry.
        self.assertTrue((self.backup_store / ".manifest").exists())
        self.assertIn("on_exit:1", lines)

    def test_successful_update_swaps_binary_between_stop_and_start(self) -> None:
        rc, lines = self._run_update()
        self.assertEqual(rc, 0, f"log={lines}")
        zip_at = lines.index("curl jfa-go_9.9.9_Linux_x86_64.zip")
        sum_at = lines.index("curl checksums.txt")
        unzip_at = lines.index("unzip")
        backup_at = lines.index("create_backup")
        stop_at = lines.index("systemctl stop jfa-go")
        start_at = lines.index("systemctl start jfa-go")
        active_at = lines.index("systemctl is-active --quiet jfa-go")
        self.assertLess(zip_at, sum_at)
        self.assertLess(sum_at, unzip_at)
        self.assertLess(unzip_at, stop_at)
        self.assertLess(stop_at, backup_at)
        self.assertLess(backup_at, start_at)
        self.assertLess(start_at, active_at)
        self.assertIn("9.9.9", self.installed.read_text(encoding="utf-8"))
        self.assertEqual((self.home / ".jfa-go").read_text(encoding="utf-8"), "9.9.9\n")
        self.assertFalse((self.opt_dir / "jfa-go.new").exists())
        self.assertEqual(list(self.stage_tmp.iterdir()), [])
        # Successful update discards the backup generation so the next
        # update captures a fresh one; core on_exit still ran.
        self.assertFalse(self.backup_store.exists())
        self.assertIn("on_exit:0", lines)
        self.assertIn("check_for_gh_release pin=v9.9.9", lines)

    def test_pinned_version_equal_to_installed_skips_update(self) -> None:
        rc, lines = self._run_update(installed_version="9.9.9", jfa_go_version="9.9.9")
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertFalse(any(line.startswith("curl jfa-go_") for line in lines), lines)
        self.assertNotIn("systemctl stop jfa-go", lines)
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))
        self.assertEqual((self.home / ".jfa-go").read_text(encoding="utf-8"), "9.9.9\n")

    def test_pinned_version_applies_when_installed_is_latest(self) -> None:
        rc, lines = self._run_update(installed_version="9.9.9", jfa_go_version="8.8.8")
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertIn("curl jfa-go_8.8.8_Linux_x86_64.zip", lines)
        self.assertEqual((self.home / ".jfa-go").read_text(encoding="utf-8"), "8.8.8\n")

    def test_release_check_error_for_unavailable_pin_fails(self) -> None:
        # check_for_gh_release returns 250 when a valid-format pin names
        # no release (and other nonzero codes for API/network errors).
        # That must fail the update, not fall through to the bare exit 0.
        for rc in ("250", "22", "6"):
            with self.subTest(check_rc=rc):
                run_rc, lines = self._run_update(check_rc=rc, jfa_go_version="8.8.8")
                self.assertNotEqual(run_rc, 0, f"check_rc={rc} log={lines}")
                self.assertFalse(any(line.startswith("curl ") for line in lines), lines)
                self.assertNotIn("systemctl stop jfa-go", lines)
                self.assertEqual(
                    (self.home / ".jfa-go").read_text(encoding="utf-8"), "1.0.0\n"
                )
                self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))

    def test_release_check_no_update_status_skips_successfully(self) -> None:
        # Status 1 means already at the target (incl. pinned == installed):
        # skip the deployment and exit 0 without downloading anything.
        # The harness runs under core's set -Ee + ERR trap (production
        # error mode), so a bare helper call would abort here; the
        # if/else capture must also never fire the ERR trap.
        rc, lines = self._run_update(check_rc="1", jfa_go_version="9.9.9")
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertNotIn("ERR_TRAP", lines)
        self.assertFalse(any(line.startswith("curl ") for line in lines), lines)
        self.assertNotIn("systemctl stop jfa-go", lines)
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))

    def test_invalid_pinned_version_rejected_before_download(self) -> None:
        rc, lines = self._run_update(jfa_go_version="banana")
        self.assertNotEqual(rc, 0, f"log={lines}")
        self.assertFalse(any(line.startswith("curl ") for line in lines), lines)
        self.assertNotIn("systemctl stop jfa-go", lines)
        self.assertEqual((self.home / ".jfa-go").read_text(encoding="utf-8"), "1.0.0\n")
        self.assertIn("1.0.0", self.installed.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
