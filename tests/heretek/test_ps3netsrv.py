#!/usr/bin/env python3
"""Regression tests for the PS3 NET Server installer (PR #691 review).

Covers CodeRabbit threads on ``ct/ps3netsrv.sh`` and
``install/ps3netsrv-install.sh``:

* The update must download, verify and extract the replacement *before*
  stopping the working service, and restart it if the swap itself fails.
* ``frontend/public/json/ps3netsrv.json`` must use
  ``"interface_port": null`` (38008 is the PS3 streaming protocol port,
  not a web UI).
* Content directories that canonicalize to ``/`` (e.g. ``/.``) must be
  rejected before any ``mkdir``/``chown``.
* Whitelist patterns with a wildcard before a fixed octet (e.g.
  ``192.*.1.*``) must be rejected: upstream widens them into a numeric
  range, admitting addresses outside the intended pattern.
* Content directories under ``/tmp`` or ``/var/tmp`` must be rejected:
  ``PrivateTmp=true`` would hide them from the service.
* With a relative ``TMPDIR``, ``WORK_DIR=$(mktemp -d)`` is a relative
  path; after ``cd "$WORK_DIR"`` the derived binary/log paths resolve
  against the work dir again and the validation log redirect fails.
  ``WORK_DIR`` must be canonicalized to an absolute path in both the
  updater and the installer probe.

The functional tests extract the real shell code, redirect install paths
into a temp dir, stub the network/system helpers, and drive it. The
validation tests run the installer's validation block verbatim.
Requires: bash, coreutils (realpath).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "ps3netsrv.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "ps3netsrv-install.sh"
JSON_FILE = REPO_ROOT / "frontend" / "public" / "json" / "ps3netsrv.json"


def _extract_update_script(source: str) -> str:
    lines = source.splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}")
    return "".join(lines[start : end + 1])


def _executable_lines(source: str) -> list[str]:
    return [
        line.strip()
        for line in source.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def _first_index(lines: list[str], needle: str, startswith: bool = False) -> int:
    for i, line in enumerate(lines):
        if line.startswith(needle) if startswith else needle in line:
            return i
    raise AssertionError(f"not found: {needle!r} in {lines!r}")


HARNESS_TEMPLATE = """\
#!/usr/bin/env bash
APP="PS3 NET Server"
STD=""
msg_info() { :; }
msg_ok() { :; }
msg_error() { echo "ERROR: $*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
systemctl() { echo "systemctl $*" >> "$LOG"; return 0; }
jq() {
  case "$*" in
    *browser_download_url*) echo "https://example.invalid/ps3netsrv_999_linux.zip" ;;
    *digest*) echo "sha256:abc123" ;;
    *tag_name*) echo "999" ;;
    *) echo "" ;;
  esac
}
curl() {
  echo "curl $*" >> "$LOG"
  local out="" prev=""
  for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then out="$a"; fi
    prev="$a"
  done
  if [[ -n "$out" ]]; then
    if [[ "${STUB_DOWNLOAD_FAIL:-0}" == "1" ]]; then return 22; fi
    printf 'fake-zip' > "$out"
  else
    printf '{"tag_name":"999"}\\n'
  fi
  return 0
}
sha256sum() {
  echo "sha256sum $*" >> "$LOG"
  [[ "${STUB_DIGEST_FAIL:-0}" != "1" ]]
}
unzip() {
  echo "unzip $*" >> "$LOG"
  if [[ "${STUB_UNZIP_FAIL:-0}" == "1" ]]; then return 9; fi
  local dest="" prev=""
  for a in "$@"; do
    if [[ "$prev" == "-d" ]]; then dest="$a"; fi
    prev="$a"
  done
  mkdir -p "$dest/ps3netsrv_999"
  : > "$dest/ps3netsrv_999/ps3netsrv_debian-latest_amd64.deb"
  return 0
}
dpkg-deb() {
  echo "dpkg-deb $*" >> "$LOG"
  local dest=""
  for dest; do :; done
  mkdir -p "$dest/usr/local/bin"
  printf '#!/bin/sh\\nif [ -e ./GAMES ] || [ -e ./PS3ISO ]; then echo "server started"; exit 0; fi\\necho "Usage: ps3netsrv build 999"\\nexit 1\\n' > "$dest/usr/local/bin/ps3netsrv"
  chmod +x "$dest/usr/local/bin/ps3netsrv"
  return 0
}
install() { echo "install $*" >> "$LOG"; command install "$@"; }
__UPDATE_SCRIPT__
( update_script )
echo "exit:$?" >> "$LOG"
"""


class Ps3NetSrvStaticTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct_source = CT_SCRIPT.read_text(encoding="utf-8")
        cls.json_data = json.loads(JSON_FILE.read_text(encoding="utf-8"))

    def test_interface_port_is_null_for_non_http_service(self) -> None:
        self.assertIsNone(self.json_data["interface_port"])
        # The streaming port stays documented in prose.
        self.assertIn("38008", self.json_data["description"])
        notes = "\n".join(note["text"] for note in self.json_data["notes"])
        self.assertIn("38008", notes)

    def test_update_prepares_replacement_before_stopping(self) -> None:
        update = _extract_update_script(self.ct_source)
        executable = _executable_lines(update)
        stop_at = _first_index(executable, "systemctl stop ps3netsrv")
        for needle in (
            '-o "$WORK_DIR/$ASSET_NAME"',
            "sha256sum -c",
            "unzip -q -o",
            "dpkg-deb -x",
        ):
            self.assertLess(
                _first_index(executable, needle),
                stop_at,
                f"{needle} must happen before systemctl stop",
            )

    def test_work_dir_canonicalized_in_both_scripts(self) -> None:
        # Both probes cd into WORK_DIR and address paths through it; a
        # relative TMPDIR would make those paths resolve twice. The
        # canonicalization must immediately follow each mktemp.
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            source = script.read_text(encoding="utf-8")
            mktemp_at = source.index("WORK_DIR=$(mktemp -d)")
            canon_at = source.index('WORK_DIR="$(realpath "$WORK_DIR")"', mktemp_at)
            cd_at = source.index('cd "$WORK_DIR"', mktemp_at)
            self.assertLess(
                canon_at, cd_at, f"{script}: WORK_DIR must be canonicalized before cd"
            )

    def test_scripts_pass_bash_syntax_check(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            proc = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")


class Ps3NetSrvUpdateFlowTest(unittest.TestCase):
    """Drive the real update_script with stubbed network/system helpers."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="ps3netsrv-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.bin_dir = self.tmp / "usr" / "local" / "bin"
        self.bin_dir.mkdir(parents=True)
        self.installed = self.bin_dir / "ps3netsrv"
        self.installed.write_text(
            "#!/bin/sh\necho 'ps3netsrv build 111'\nexit 1\n", encoding="utf-8"
        )
        self.installed.chmod(0o755)

        self.stage_tmp = self.tmp / "stagetmp"
        self.stage_tmp.mkdir()
        self.log = self.tmp / "calls.log"

        source = CT_SCRIPT.read_text(encoding="utf-8")
        update_script = _extract_update_script(source)
        # Redirect only the install destinations, not the staged path
        # under "$WORK_DIR/deb/usr/local/bin/ps3netsrv".
        update_script = update_script.replace(
            "/usr/local/bin/ps3netsrv.new", f"{self.installed}.new"
        )
        update_script = re.sub(
            r'(?<=[\s"])/usr/local/bin/ps3netsrv(?=[\s";]|$)',
            str(self.installed),
            update_script,
            flags=re.MULTILINE,
        )
        harness = HARNESS_TEMPLATE.replace("__UPDATE_SCRIPT__", update_script)
        self.harness = self.tmp / "harness.sh"
        self.harness.write_text(harness, encoding="utf-8")

    def _run_update(
        self, cwd: Path | None = None, tmpdir: str | None = None, **stub_env: str
    ) -> tuple[int, list[str]]:
        env = dict(os.environ)
        env.update({"LOG": str(self.log), "TMPDIR": tmpdir or str(self.stage_tmp)})
        env.update(stub_env)
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            cwd=str(cwd) if cwd is not None else None,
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

    def _assert_service_untouched(self, **stub_env: str) -> None:
        rc, lines = self._run_update(**stub_env)
        self.assertNotEqual(rc, 0, f"update must fail, env={stub_env} log={lines}")
        self.assertNotIn("systemctl stop ps3netsrv", lines)
        self.assertNotIn("systemctl start ps3netsrv", lines)
        self.assertIn("build 111", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(list(self.stage_tmp.iterdir()), [])

    def test_download_failure_leaves_service_running(self) -> None:
        self._assert_service_untouched(STUB_DOWNLOAD_FAIL="1")

    def test_digest_failure_leaves_service_running(self) -> None:
        self._assert_service_untouched(STUB_DIGEST_FAIL="1")

    def test_extract_failure_leaves_service_running(self) -> None:
        self._assert_service_untouched(STUB_UNZIP_FAIL="1")

    def test_update_from_content_dir_still_validates_staged_binary(self) -> None:
        # Upstream takes the server path (no "Usage:") when the cwd holds
        # a content folder such as GAMES; the probe must run in WORK_DIR.
        cwd = self.tmp / "operator-cwd"
        (cwd / "GAMES").mkdir(parents=True)
        rc, lines = self._run_update(cwd=cwd)
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertIn("build 999", self.installed.read_text(encoding="utf-8"))

    def test_update_with_relative_tmpdir_still_validates(self) -> None:
        # TMPDIR=temps makes mktemp -d return a relative path. Without
        # canonicalizing WORK_DIR, the probe's cd makes the staged-binary
        # and validate.log paths resolve inside the work dir a second
        # time, the log redirect fails, and the update aborts.
        rel_tmp = self.tmp / "temps"
        rel_tmp.mkdir()
        rc, lines = self._run_update(cwd=self.tmp, tmpdir="temps")
        self.assertEqual(rc, 0, f"log={lines}")
        self.assertIn("build 999", self.installed.read_text(encoding="utf-8"))
        self.assertEqual(list(rel_tmp.iterdir()), [])

    def test_successful_update_stages_then_swaps(self) -> None:
        rc, lines = self._run_update()
        self.assertEqual(rc, 0, f"log={lines}")
        download_at = next(
            i
            for i, line in enumerate(lines)
            if line.startswith("curl ") and " -o " in line
        )
        stop_at = lines.index("systemctl stop ps3netsrv")
        start_at = lines.index("systemctl start ps3netsrv")
        self.assertLess(download_at, stop_at)
        self.assertLess(stop_at, start_at)
        self.assertIn("build 999", self.installed.read_text(encoding="utf-8"))
        self.assertFalse((self.bin_dir / "ps3netsrv.new").exists())
        self.assertEqual(list(self.stage_tmp.iterdir()), [])


class Ps3NetSrvInstallValidationTest(unittest.TestCase):
    """Run the installer's validation block verbatim against chosen inputs."""

    def setUp(self) -> None:
        if shutil.which("bash") is None or shutil.which("realpath") is None:
            self.skipTest("bash/realpath not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="ps3netsrv-validate-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        lines = INSTALL_SCRIPT.read_text(encoding="utf-8").splitlines(keepends=True)
        start = next(
            i for i, line in enumerate(lines) if line.startswith("PS3NETSRV_RELEASE=")
        )
        end = next(
            i
            for i, line in enumerate(lines)
            if line.startswith('msg_info "Installing Dependencies"')
        )
        header = (
            "#!/usr/bin/env bash\n"
            'msg_error() { echo "ERROR: $*" >&2; }\n'
            "msg_info() { :; }\n"
            "uname() { echo x86_64; }\n"
        )
        footer = (
            'echo "VALIDATION_OK CONTENT_DIR=$CONTENT_DIR '
            'PORT=$PORT WHITELIST=$WHITELIST"\n'
        )
        self.harness = self.tmp / "validate.sh"
        self.harness.write_text(
            header + "".join(lines[start:end]) + footer, encoding="utf-8"
        )

    def _run_validation(self, **env_overrides: str) -> tuple[int, str]:
        env = dict(os.environ)
        for key in (
            "var_ps3netsrv_content_dir",
            "var_ps3netsrv_port",
            "var_ps3netsrv_whitelist",
            "PS3NETSRV_CONTENT_DIR",
            "PS3NETSRV_PORT",
            "PS3NETSRV_WHITELIST",
        ):
            env.pop(key, None)
        env.update(env_overrides)
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
            check=False,
        )
        return proc.returncode, proc.stdout + proc.stderr

    def test_root_resolving_content_dirs_rejected(self) -> None:
        for content_dir in ("/", "/.", "/./", "/a/..", "/a/../"):
            with self.subTest(content_dir=content_dir):
                rc, out = self._run_validation(var_ps3netsrv_content_dir=content_dir)
                self.assertNotEqual(rc, 0, f"{content_dir} must be rejected: {out}")
                self.assertNotIn("VALIDATION_OK", out)

    def test_tmp_content_dirs_rejected(self) -> None:
        for content_dir in ("/tmp", "/tmp/ps3netsrv", "/var/tmp", "/var/tmp/ps3netsrv"):
            with self.subTest(content_dir=content_dir):
                rc, out = self._run_validation(var_ps3netsrv_content_dir=content_dir)
                self.assertNotEqual(rc, 0, f"{content_dir} must be rejected: {out}")
                self.assertNotIn("VALIDATION_OK", out)

    def test_non_trailing_wildcard_whitelist_rejected(self) -> None:
        for whitelist in ("192.*.1.*", "192.168.*.1", "*.168.1.1"):
            with self.subTest(whitelist=whitelist):
                rc, out = self._run_validation(var_ps3netsrv_whitelist=whitelist)
                self.assertNotEqual(rc, 0, f"{whitelist} must be rejected: {out}")
                self.assertNotIn("VALIDATION_OK", out)

    def test_zero_lower_bound_whitelist_rejected(self) -> None:
        # Upstream derives whitelist_start=0 for these and its
        # if(whitelist_start) guard then disables filtering entirely.
        for whitelist in ("0.0.0.*", "0.*.*.*", "0.0.0.0", "00.168.1.*"):
            with self.subTest(whitelist=whitelist):
                rc, out = self._run_validation(var_ps3netsrv_whitelist=whitelist)
                self.assertNotEqual(rc, 0, f"{whitelist} must be rejected: {out}")
                self.assertNotIn("VALIDATION_OK", out)

    def test_valid_inputs_accepted_and_canonicalized(self) -> None:
        cases = [
            ({"var_ps3netsrv_content_dir": "/srv/ps3netsrv"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_content_dir": "/srv/ps3netsrv/"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_content_dir": "/srv/./ps3netsrv"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_whitelist": "192.168.1.*"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_whitelist": "192.168.*.*"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_whitelist": "*.*.*.*"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_whitelist": "192.168.0.*"}, "/srv/ps3netsrv"),
            ({"var_ps3netsrv_whitelist": "192.168.1.5"}, "/srv/ps3netsrv"),
        ]
        for env_overrides, expected_dir in cases:
            with self.subTest(env=env_overrides):
                rc, out = self._run_validation(**env_overrides)
                self.assertEqual(rc, 0, f"must be accepted: {out}")
                self.assertIn(f"CONTENT_DIR={expected_dir} ", out)


if __name__ == "__main__":
    unittest.main()
