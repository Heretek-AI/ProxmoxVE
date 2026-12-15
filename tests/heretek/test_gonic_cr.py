#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #722 (Gonic).

1. ct/gonic.sh stopped the service before downloading, so a download
   failure left Gonic stopped until manual intervention. The updater
   must stage and validate the replacement binary before stopping, and
   roll back to the previous binary if the updated service will not start.
2. install/gonic-install.sh ran its music-directory `read` under set -e;
   with stdin at EOF (unattended/`</dev/null` runs) read returns non-zero
   and the install aborted before applying the default path. EOF must be
   treated as the default.
3. Gonic's config parser (flagconf) expands $VAR in values, so a music
   path containing a literal $ (e.g. /srv/AC$DC, verified against the
   v0.23.0 binary) reached the service as a different directory than the
   one created. Paths with $ or whitespace must be rejected up front.
4. The installer enabled Gonic on 0.0.0.0:4747 with its seeded
   admin/admin administrator. A unique bootstrap password must be set
   through a loopback-only temporary instance before the service is
   enabled, and stored mode 0600 for the operator.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "gonic.sh"
INSTALL_PATH = REPO_ROOT / "install" / "gonic-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "gonic.json"

PREVIOUS_VERSION = "0.22.0"
NEW_VERSION = "0.23.0"


def extract_update_script(ct_text: str) -> str:
    match = re.search(r"(function update_script\(\) \{.*?\n\})", ct_text, re.S)
    if not match:
        raise AssertionError("update_script() not found in ct/gonic.sh")
    return match.group(1)


def extract_music_path_block(install_text: str) -> str:
    start = install_text.index('prompt="${var_gonic_music_path:-}"')
    end = install_text.index('msg_info "Creating Directories"', start)
    return install_text[start:end]


HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
export ROOT="__ROOT__"
APP="Gonic"
HOME="__HOME__"
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO: $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
msg_warn() { echo "WARN: $*" >&2; }
uname() { echo "${FAKE_UNAME:-x86_64}"; }
check_for_gh_release() { echo "check_for_gh_release $*" >>"$CALL_LOG"; return 0; }
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  if [[ "${1:-}" == "start" && "${FAKE_FAIL_FIRST_START:-0}" == "1" ]]; then
    local count_file="$ROOT/start-count"
    local count=0
    [[ -f "$count_file" ]] && count=$(<"$count_file")
    count=$((count + 1))
    printf '%s' "$count" >"$count_file"
    [[ $count -eq 1 ]] && return 1
  fi
  return 0
}
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy_gh_release $*" >>"$CALL_LOG"
  local target=""
  local arg
  for arg in "$@"; do
    case "$arg" in
      "$ROOT"*) target="$arg" ;;
    esac
  done
  local rc="${FAKE_FETCH_RC:-0}"
  if [[ "$rc" == "0" && -n "$target" ]]; then
    printf '#!/bin/sh\necho "staged-gonic $*" >>"%s"\nexit "${FAKE_STAGE_HELP_RC:-0}"\n' "$CALL_LOG" >"$target/gonic"
    chmod +x "$target/gonic"
    printf '%s\n' "__NEW_VERSION__" >"$HOME/.gonic"
  fi
  return "$rc"
}
"""


class UpdateScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.root = base / "root"
        self.home = base / "home"
        self.home.mkdir()
        bin_dir = self.root / "usr" / "local" / "bin"
        bin_dir.mkdir(parents=True)
        self.binary = bin_dir / "gonic"
        self.binary.write_text("OLD-BINARY\n", encoding="utf-8")
        self.binary.chmod(0o755)
        self.marker = self.home / ".gonic"
        self.marker.write_text(f"{PREVIOUS_VERSION}\n", encoding="utf-8")
        self.call_log = base / "calls.log"
        self.call_log.touch()
        harness = (
            HARNESS.replace("__CALL_LOG__", str(self.call_log))
            .replace("__ROOT__", str(self.root))
            .replace("__HOME__", str(self.home))
            .replace("__NEW_VERSION__", NEW_VERSION)
        )
        body = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        body = body.replace("/usr/local/bin", f"{self.root}/usr/local/bin")
        script = base / "run-update.sh"
        script.write_text(
            "#!/usr/bin/env bash\nset -e\n"
            + harness
            + "\n"
            + body
            + "\nupdate_script\n",
            encoding="utf-8",
        )
        self.script = script

    def run_update(self, env_extra=None, stdin=None):
        env = dict(os.environ)
        for key in (
            "FAKE_FETCH_RC",
            "FAKE_STAGE_HELP_RC",
            "FAKE_UNAME",
            "FAKE_FAIL_FIRST_START",
        ):
            env.pop(key, None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            capture_output=True,
            text=True,
            env=env,
            input=stdin,
            timeout=30,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def test_download_failure_leaves_running_service_untouched(self):
        result = self.run_update({"FAKE_FETCH_RC": "250"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        calls = self.calls()
        self.assertNotIn("systemctl stop", calls)
        self.assertNotIn("systemctl start", calls)
        self.assertEqual(self.binary.read_text(encoding="utf-8"), "OLD-BINARY\n")
        self.assertIn("was not stopped or changed", result.stderr)
        self.assertEqual(
            self.marker.read_text(encoding="utf-8"), f"{PREVIOUS_VERSION}\n"
        )

    def test_invalid_staged_binary_is_rejected_before_stop(self):
        result = self.run_update({"FAKE_STAGE_HELP_RC": "1"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        self.assertNotIn("systemctl stop", self.calls())
        self.assertEqual(self.binary.read_text(encoding="utf-8"), "OLD-BINARY\n")

    def test_unsupported_arch_fails_before_touching_service(self):
        result = self.run_update({"FAKE_UNAME": "riscv64"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        calls = self.calls()
        self.assertNotIn("systemctl", calls)
        self.assertNotIn("fetch_and_deploy", calls)

    def test_successful_update_swaps_binary_and_records_version(self):
        result = self.run_update({})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        self.assertLess(calls.index("systemctl stop"), calls.index("systemctl start"))
        self.assertIn("staged-gonic", self.binary.read_text(encoding="utf-8"))
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{NEW_VERSION}\n")

    def test_failed_start_rolls_back_to_previous_binary(self):
        result = self.run_update({"FAKE_FAIL_FIRST_START": "1"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        self.assertEqual(self.binary.read_text(encoding="utf-8"), "OLD-BINARY\n")
        self.assertIn("Restarted the previously installed Gonic", result.stdout)
        self.assertEqual(
            self.marker.read_text(encoding="utf-8"), f"{PREVIOUS_VERSION}\n"
        )


class MusicPathTests(unittest.TestCase):
    def run_block(self, env_extra, stdin_data=""):
        with tempfile.TemporaryDirectory() as tmp:
            block = extract_music_path_block(INSTALL_PATH.read_text(encoding="utf-8"))
            script = Path(tmp) / "block.sh"
            script.write_text(
                "#!/usr/bin/env bash\nset -e\n"
                'TAB3=""\n'
                'msg_warn() { echo "WARN: $*" >&2; }\n'
                + block
                + "\nprintf 'PATH=%s\\n' \"$GONIC_MUSIC_PATH\"\n",
                encoding="utf-8",
            )
            env = dict(os.environ)
            env.pop("var_gonic_music_path", None)
            env.update(env_extra)
            result = subprocess.run(
                ["/bin/bash", str(script)],
                capture_output=True,
                text=True,
                env=env,
                input=stdin_data,
                timeout=30,
            )
            return result

    def test_eof_on_stdin_uses_default_instead_of_aborting(self):
        result = self.run_block({}, stdin_data="")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PATH=/srv/audio/music", result.stdout)

    def test_literal_dollar_sign_path_is_rejected(self):
        result = self.run_block({"var_gonic_music_path": "/srv/AC$DC"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PATH=/srv/audio/music", result.stdout)
        self.assertIn("WARN:", result.stderr)

    def test_valid_absolute_path_passes_through(self):
        result = self.run_block({"var_gonic_music_path": "/data/music"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PATH=/data/music", result.stdout)


class InstallScriptTests(unittest.TestCase):
    def setUp(self):
        self.text = INSTALL_PATH.read_text(encoding="utf-8")

    def test_bootstrap_password_set_on_loopback_before_enable(self):
        bootstrap_at = self.text.index('msg_info "Setting Initial Admin Password"')
        enable_at = self.text.index("systemctl enable -q --now gonic")
        self.assertLess(bootstrap_at, enable_at)
        block = self.text[bootstrap_at:enable_at]
        self.assertIn("listen-addr 127.0.0.1:4747", block)
        self.assertIn("change_password_do?user=admin", block)
        self.assertIn("openssl rand -hex 24", block)

    def test_bootstrap_password_file_created_mode_600_before_write(self):
        create_at = self.text.index(
            "install -m 600 /dev/null /root/gonic-bootstrap-password"
        )
        write_at = self.text.index(">/root/gonic-bootstrap-password", create_at)
        self.assertLess(create_at, write_at)

    def test_catalog_has_no_default_admin_password(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertIsNone(data["default_credentials"]["password"])
        notes = " ".join(note["text"] for note in data["notes"])
        self.assertNotIn("admin/admin", notes)
        self.assertIn("/root/gonic-bootstrap-password", notes)


if __name__ == "__main__":
    unittest.main()
