#!/usr/bin/env python3
"""Regression tests for the Trailarr LXC installer (PR #736).

CodeRabbit threads covered:

- Recovery branches after the service stop must not run bare
  ``cp -a "${prevbin}" "${binary}"`` / ``rm -rf`` under ``set -E``:
  a failed rollback copy would abort before ``systemctl start`` and
  leave Trailarr stopped.
- The previous binary must be kept until a bounded readiness check
  (HTTP port 8080) passes after starting the updated service; on
  failure the previous binary and version marker are restored and
  the previous service restarted.
- Media setup guidance must include the systemd write allow-list
  (``ReadWritePaths`` drop-in + daemon-reload/restart) because the
  unit uses ``ProtectSystem=strict``; applied in the ct banner and
  the catalog note.
- Frontend OS name is ``Debian`` (``var_os`` stays lowercase).
- Installer header carries the Heretek ``COMMUNITY_SCRIPTS_URL``
  default while retaining the guest ``FUNCTIONS_FILE_PATH`` contract.
- All three installer release requests are time-bounded so a stalled
  connection cannot hang the launcher forever.
- ``install -T`` writes the exact ExecStart file (a directory at the
  destination fails instead of receiving the binary as a child).
- The installer polls port 8080 after enabling the unit and fails
  with status/journal output when Trailarr never becomes ready,
  instead of reporting success first.
- The new version marker ($HOME/.trailarr) is written only after the
  readiness check passes: a failed readiness check followed by a
  failed restore copy must leave the previous version in the marker
  so the next run offers the release again, instead of reporting
  the failed binary as current (PRRT_kwDOT3k7I87EVItt).
- The archive-curl selector uses its comprehension variable in both
  conditions, not the stale ``line`` from the preceding loop, so it
  finds exactly one archive curl regardless of request order
  (PRRT_kwDOT3k7I87EVIt1).
"""

from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from urllib.parse import urlparse

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "trailarr.json"
INSTALL_PATH = REPO_ROOT / "install" / "trailarr-install.sh"
CT_PATH = REPO_ROOT / "ct" / "trailarr.sh"


def extract_update_script(ct_text: str) -> str:
    start = ct_text.index("function update_script() {")
    end = ct_text.index("\n}\n", start) + 3
    return ct_text[start:end]


def is_release_line(line: str) -> bool:
    if "BASE_URL" in line:
        return True
    for url in re.findall(r"https://[^\s\"']+", line):
        # Exact hostname match: api.github.com is the release
        # API host; substring lookalikes never qualify.
        if urlparse(url).hostname in ("github.com", "api.github.com"):
            return True
    return False


def select_archive_curls(release_lines: list[str]) -> list[str]:
    return [l for l in release_lines if "BASE_URL" in l or "${ASSET}" in l]


class TrailarrStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_os_name_debian_var_os_lowercase(self):
        method = self.data["install_methods"][0]["resources"]
        self.assertEqual(method["os"], "Debian")
        self.assertIn('var_os="${var_os:-debian}"', self.ct)

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("core/build.func", self.install)
        # The guest-only FUNCTIONS_FILE_PATH load is the documented
        # installer exception to the host-side ct bootstrap rule, not an
        # oversight: build functions must not be sourced in the guest.
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_all_installer_curls_bounded(self):
        # Identify release/download curls by parsed hostname, never by
        # substring: "github.com" anywhere in the line (path, query, or
        # an attacker host such as github.com.evil.example) would match
        # the old substring check (CodeQL incomplete URL sanitization).
        curl_lines = [l for l in self.install.splitlines() if "curl " in l]
        base_url_match = re.search(r'BASE_URL="(https://[^"]+)"', self.install)
        self.assertIsNotNone(base_url_match, "BASE_URL definition")
        base_host = urlparse(base_url_match.group(1)).hostname

        release_lines = [l for l in curl_lines if is_release_line(l)]
        self.assertGreaterEqual(len(release_lines), 3, curl_lines)
        self.assertEqual(base_host, "github.com")
        for line in release_lines:
            self.assertIn("--max-time", line, line)
        archive = select_archive_curls(release_lines)
        self.assertEqual(len(archive), 1, release_lines)
        self.assertIn("--speed-limit", archive[0])
        self.assertIn("--speed-time", archive[0])

    def test_archive_selector_independent_of_request_order(self):
        # PRRT_kwDOT3k7I87EVIt1: the old selector tested the stale
        # loop variable `line` in "BASE_URL" in line, so when the
        # archive curl was the last release request every candidate
        # matched and the test reported three archive curls. The
        # selector must use its comprehension variable `l` and find
        # exactly one archive curl in either order.
        latest = 'curl -fsSL "https://api.github.com/repos/trailarr/trailarr/releases/latest"'
        tags = 'curl -fsSL "https://api.github.com/repos/trailarr/trailarr/releases/tags/${RELEASE}"'
        archive_line = 'curl -fsSL -o "${WORKDIR}/${ASSET}" "${BASE_URL}/${ASSET}"'
        for order in ([latest, archive_line, tags], [latest, tags, archive_line]):
            selected = select_archive_curls(order)
            self.assertEqual(selected, [archive_line], order)

    def test_installer_uses_install_T(self):
        self.assertIn(
            'install -T -m 0755 "${STAGED_BIN}" "${INSTALL_DIR}/trailarr"', self.install
        )

    def test_installer_readiness_poll_before_success(self):
        poll_at = self.install.index("http://127.0.0.1:8080/")
        success_at = self.install.index('msg_ok "Created Service"')
        self.assertLess(poll_at, success_at)
        fail_at = self.install.index("Trailarr did not become ready")
        self.assertLess(poll_at, fail_at)
        self.assertLess(fail_at, success_at)
        self.assertIn("journalctl -u trailarr", self.install)

    def test_no_bare_rollback_copies_or_rm_after_stop(self):
        # Every prevbin restore is guarded (`if ! cp ...`), so a failed
        # copy cannot abort via set -E before the service restart.
        for line in self.ct.splitlines():
            stripped = line.strip()
            if stripped.startswith('cp -a "${prevbin}"'):
                self.fail(f"bare rollback copy: {line}")
        guarded = [l for l in self.ct.splitlines() if 'cp -a "${prevbin}"' in l]
        self.assertGreaterEqual(len(guarded), 4)
        for line in guarded:
            self.assertTrue(
                'if ! cp -a "${prevbin}"' in line or "if cp -a" in line, line
            )
        # A failed restore must keep the backup (prevbin) and report it,
        # in every recovery branch -- never delete tmpdir or reset the
        # marker while the on-disk binary is not the previous one.
        self.assertGreaterEqual(self.ct.count("backup kept at ${prevbin}"), 4, self.ct)
        # Post-stop tmpdir cleanups (in recovery branches) are non-fatal.
        stop_at = self.ct.index('msg_info "Stopping Service"')
        tail = self.ct[stop_at:]
        for line in tail.splitlines():
            if 'rm -rf "${tmpdir}"' in line and "prev_version" not in line:
                self.assertIn("|| true", line, line)

    def test_marker_read_before_service_stop(self):
        read_at = self.ct.index('prev_version="$(cat "$HOME/.trailarr")"')
        stop_at = self.ct.index("systemctl stop trailarr")
        self.assertLess(read_at, stop_at)

    def test_backup_kept_until_readiness(self):
        marker_at = self.ct.index("printf '%s\\n' \"${release#v}\"")
        poll_at = self.ct.index("http://127.0.0.1:8080/")
        # The new marker is written only after readiness passes, so a
        # failed readiness+restore cannot leave it naming the failed
        # release as current (PRRT_kwDOT3k7I87EVItt).
        self.assertGreater(marker_at, poll_at)
        # The success-path tmpdir removal happens after the poll.
        success_rm = self.ct.index(
            'rm -rf "${tmpdir}" || true\n  msg_ok "Started Service"'
        )
        self.assertLess(poll_at, success_rm)
        self.assertLess(marker_at, success_rm)
        # Rollback restores binary + marker and restarts.
        rollback = self.ct[poll_at : self.ct.index('msg_ok "Started Service"')]
        self.assertIn('cp -a "${prevbin}" "${binary}"', rollback)
        self.assertIn('"$HOME/.trailarr"', rollback)
        self.assertIn("systemctl start trailarr", rollback)

    def test_media_guidance_names_readwritepaths(self):
        self.assertIn("ReadWritePaths", self.ct)
        self.assertIn("systemctl edit trailarr", self.ct)
        self.assertIn("daemon-reload", self.ct)
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("ReadWritePaths", notes)
        self.assertIn("systemctl edit trailarr", notes)
        self.assertIn("ProtectSystem=strict", notes)


class InstallTBehaviorTests(unittest.TestCase):
    """GNU install -T must refuse a directory destination."""

    def test_install_T_file_ok_directory_fails(self):
        if shutil.which("install") is None:
            self.skipTest("GNU install not available")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            staged = root / "trailarr"
            staged.write_text("#!/bin/sh\n", encoding="utf-8")
            dest_file = root / "dest-file"
            r1 = subprocess.run(
                ["install", "-T", "-m", "0755", str(staged), str(dest_file)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertTrue(dest_file.is_file())
            dest_dir = root / "dest-dir"
            dest_dir.mkdir()
            r2 = subprocess.run(
                ["install", "-T", "-m", "0755", str(staged), str(dest_dir)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(r2.returncode, 0)
            # Binary must not have been copied into the directory.
            self.assertEqual(list(dest_dir.iterdir()), [])


FAKE_CURL = r"""#!/usr/bin/env bash
out='' url='' writeout=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) writeout="$2"; shift 2 ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == *"127.0.0.1:8080"* ]]; then
  if [[ "$FAKE_READY" == "yes" ]]; then printf '200'; else printf '000'; exit 7; fi
  exit 0
fi
if [[ "$url" == *"api.github.com"* ]]; then
  printf '{"assets":[{"name":"%s","digest":"sha256:%s"}]}' "$FAKE_ASSET" "$FAKE_DIGEST"
  exit 0
fi
cat "$FAKE_PAYLOAD" >"$out"
"""

FAKE_SYSTEMCTL = r"""#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FAKE_LOG"
exit 0
"""

FAKE_TAR = r"""#!/usr/bin/env bash
dest=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -C) dest="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '#!/bin/sh\necho new-binary\n' >"$dest/trailarr"
chmod +x "$dest/trailarr"
"""

FAKE_INSTALL_FAIL = "#!/usr/bin/env bash\nexit 1\n"
FAKE_CHOWN = "#!/usr/bin/env bash\nexit 0\n"
FAKE_SLEEP = "#!/usr/bin/env bash\nexit 0\n"
REAL_CP = shutil.which("cp") or "/bin/cp"
FAKE_CP_GUARDED = (
    "#!/usr/bin/env bash\n"
    'count_file="${FAKE_LOG}.cp-count"\n'
    'if [[ "$1" == "-a" && ( "$2" == *"trailarr.prev"* || "$3" == *"trailarr.prev"* ) ]]; then\n'
    '  n=0; [[ -f "$count_file" ]] && n=$(cat "$count_file")\n'
    '  n=$((n + 1)); printf \'%s\' "$n" >"$count_file"\n'
    '  if [[ "$n" -ge 2 ]]; then\n'
    "    printf 'cp restore failed (injected)\\n' >>\"$FAKE_LOG\"\n"
    "    exit 1\n"
    "  fi\n"
    "fi\n"
    f'exec {REAL_CP} "$@"\n'
)


class UpdateScriptBehaviorTests(unittest.TestCase):
    """Run update_script with fakes under set -E (catch_errors parity)."""

    @classmethod
    def setUpClass(cls):
        if shutil.which("jq") is None:
            raise unittest.SkipTest("jq not available")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.func = extract_update_script(cls.ct)

    def _run(
        self, *, ready: str, fail_install: bool = False, fail_restore: bool = False
    ):
        machine = platform.machine()
        suffix = "linux-x64" if machine in ("x86_64", "amd64") else "linux-arm64"
        asset = f"trailarr-v9.9.9-{suffix}.tar.gz"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / "bin"
            bindir.mkdir()
            home = root / "home"
            home.mkdir()
            install_dir = root / "opt" / "trailarr"
            install_dir.mkdir(parents=True)
            binary = install_dir / "trailarr"
            binary.write_text("old-binary\n", encoding="utf-8")
            binary.chmod(0o755)
            marker = home / ".trailarr"
            marker.write_text("0.0.1\n", encoding="utf-8")
            payload = root / "payload.tar.gz"
            payload.write_bytes(b"fake-archive")
            log = root / "fake.log"
            log.write_text("", encoding="utf-8")

            def put(name, body):
                p = bindir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)

            put("curl", FAKE_CURL)
            put("systemctl", FAKE_SYSTEMCTL)
            put("tar", FAKE_TAR)
            put("sleep", FAKE_SLEEP)
            put("chown", FAKE_CHOWN)
            if fail_install:
                put("install", FAKE_INSTALL_FAIL)
            if fail_restore:
                put("cp", FAKE_CP_GUARDED)

            # update_script hardcodes /opt/trailarr; point it at the temp
            # install dir for this run only.
            func = self.func.replace(
                'local install_dir="/opt/trailarr"',
                f'local install_dir="{install_dir}"',
            )
            preamble = (
                "#!/usr/bin/env bash\n"
                "set -Eeuo pipefail\n"
                'APP="Trailarr"\n'
                "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; return 0; }\n"
                "msg_info() { printf 'INFO %s\\n' \"$*\" >&2; return 0; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$*\" >&2; return 0; }\n"
                "header_info() { :; }\n"
                "check_container_storage() { :; }\n"
                "check_container_resources() { :; }\n"
                'check_for_gh_release() { CHECK_UPDATE_RELEASE="v9.9.9"; return 0; }\n'
                'STD=""\n'
            )
            script = root / "run.sh"
            script.write_text(preamble + func + "\nupdate_script\n", encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["HOME"] = str(home)
            env["FAKE_LOG"] = str(log)
            env["FAKE_PAYLOAD"] = str(payload)
            env["FAKE_ASSET"] = asset
            env["FAKE_DIGEST"] = hashlib.sha256(payload.read_bytes()).hexdigest()
            env["FAKE_READY"] = ready
            result = subprocess.run(
                ["bash", str(script)],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
            )
            return (
                result,
                log.read_text(encoding="utf-8"),
                binary.read_text(encoding="utf-8"),
                marker.read_text(encoding="utf-8"),
            )

    def _kept_backup(self, result) -> Path:
        # The kept backup lives in the script's mktemp tmpdir (system
        # /tmp, outside the harness root); locate it via the reported
        # path and clean it up after asserting.
        m = re.search(r"backup kept at (\S+)", result.stdout + result.stderr)
        self.assertIsNotNone(m, result.stdout + result.stderr)
        backup = Path(m.group(1))
        self.addCleanup(shutil.rmtree, backup.parent, True)
        return backup

    def test_ready_update_keeps_new_binary(self):
        result, log, binary, marker = self._run(ready="yes")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("new-binary", binary)
        self.assertEqual(marker.strip(), "9.9.9")
        self.assertNotIn("backup kept at", result.stdout + result.stderr)

    def test_not_ready_rolls_back_and_restarts(self):
        result, log, binary, marker = self._run(ready="no")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(binary.strip(), "old-binary")
        self.assertEqual(marker.strip(), "0.0.1")
        # Service restarted after the rollback (start appears twice:
        # start attempt + rollback restart).
        self.assertGreaterEqual(log.count("systemctl start trailarr"), 2, log)
        self.assertNotIn("backup kept at", result.stdout + result.stderr)

    def test_failed_restore_still_restarts(self):
        # install fails -> recovery branch; the backup copy succeeds
        # but the restore copy also fails (injected on the 2nd prevbin
        # copy). Under set -E the pre-fix bare cp would abort
        # before systemctl start; the guarded copy must not.
        result, log, binary, marker = self._run(
            ready="yes", fail_install=True, fail_restore=True
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("cp restore failed", log)
        starts = [l for l in log.splitlines() if l == "systemctl start trailarr"]
        self.assertGreaterEqual(len(starts), 1, log)
        # The backup must survive a failed restore: the only
        # trailarr.prev copy is kept and the marker is untouched.
        backup = self._kept_backup(result)
        self.assertTrue(backup.exists())
        self.assertIn("old-binary", backup.read_text(encoding="utf-8"))
        self.assertEqual(marker.strip(), "0.0.1")

    def test_failed_restore_on_readiness_path_keeps_backup(self):
        # Readiness fails, then the rollback restore copy fails too:
        # the backup must remain and the marker must still hold the
        # previous version (PRRT_kwDOT3k7I87EVItt). The new marker is
        # written only after readiness passes, so the marker does not
        # name the unrestored failed binary as current and the next
        # run offers this release again instead of reporting "no
        # update available".
        result, log, binary, marker = self._run(ready="no", fail_restore=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("cp restore failed", log)
        starts = [l for l in log.splitlines() if l == "systemctl start trailarr"]
        self.assertGreaterEqual(len(starts), 2, log)
        backup = self._kept_backup(result)
        self.assertTrue(backup.exists())
        self.assertIn("old-binary", backup.read_text(encoding="utf-8"))
        self.assertEqual(marker.strip(), "0.0.1")


if __name__ == "__main__":
    unittest.main()
