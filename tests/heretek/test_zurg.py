#!/usr/bin/env python3
"""Regression tests for the Zurg LXC installer (PR #737 CodeRabbit).

Pins the five unresolved threads on #737:
- ct/zurg.sh stages zurg.new BEFORE stopping the service, so a failed
  staging copy (e.g. disk full) cannot leave Zurg stopped.
- Both scripts record the deployed release in $HOME/.zurg only after a
  successful install/update (check_for_gh_release compares against it).
- Neither script replaces core's EXIT handler from catch_errors.
- The default config binds loopback with generated credentials, so a
  real token is never reachable through an unauthenticated listener;
  the catalogue text says username/password gate dashboard+WebDAV+API.
- The ct header keeps the fixed Heretek bootstrap lines.

- The installer header keeps the Heretek COMMUNITY_SCRIPTS_URL default
  and the guest FUNCTIONS_FILE_PATH contract (installer exception to
  the ct bootstrap rule, documented in AGENTS.md): host-side
  core/build.func loads must not be sourced in the guest, matching
  every sibling Heretek installer (ztnet, archisteamfarm, atuin).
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
CT_SCRIPT = REPO_ROOT / "ct" / "zurg.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "zurg-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "zurg.json"


def _code_lines(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


class ZurgTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = cls.ct[cls.ct.index("function update_script()") :]

    # --- PRRT...UMaq: stage before stop ---
    def test_update_stages_binary_before_stopping_service(self) -> None:
        stage = self.update.index("/opt/zurg/zurg.new")
        stop = self.update.index("systemctl stop zurg")
        rename = self.update.index("mv /opt/zurg/zurg.new /opt/zurg/zurg")
        self.assertLess(stage, stop)
        self.assertLess(stop, rename)

    # --- PRRT...UMaw: record installed release ---
    def test_installer_records_installed_release(self) -> None:
        self.assertIn('>"$HOME/.zurg"', self.install)
        self.assertLess(
            self.install.index("install -m 0755"),
            self.install.index('>"$HOME/.zurg"'),
        )

    def test_update_records_release_only_after_successful_start(self) -> None:
        start = self.update.index("systemctl start zurg")
        marker = self.update.index('>"$HOME/.zurg"')
        done = self.update.index("Updated successfully!")
        self.assertLess(start, marker)
        self.assertLess(marker, done)

    # --- PRRT...UMa-: preserve core EXIT handler ---
    def test_installer_installs_no_exit_trap(self) -> None:
        code = _code_lines(self.install)
        self.assertIsNone(re.search(r"(?m)^\s*trap\b[^\n]*\bEXIT\b", code))

    def _cleanup_zurg_tmp_body(self) -> str:
        # Executable code only (comments stripped): the old assertion
        # indexed the raw text, which matches the comment mentioning
        # on_exit — deleting the real call still passed.
        code = _code_lines(self.ct)
        start = code.index("cleanup_zurg_tmp() {")
        end = code.index("\n    }", start)
        return code[start:end]

    def test_update_exit_trap_delegates_to_on_exit_with_status(self) -> None:
        body = self._cleanup_zurg_tmp_body()
        self.assertIn("local rc=$?", body)
        self.assertIn("trap cleanup_zurg_tmp EXIT", self.update)
        # An executable on_exit call inside the function body itself.
        self.assertRegex(body, r"(?m)^\s*\(exit \"\$rc\"\)\s*\|\|\s*on_exit\b")
        self.assertRegex(body, r"(?m)^\s*on_exit\b")
        # The bare restoration must be gone: under set -Ee it aborts
        # cleanup before on_exit for nonzero statuses.
        self.assertNotRegex(body, r"(?m)^\s*\(exit \"\$rc\"\)\s*$")

    def test_cleanup_hands_off_to_on_exit_for_zero_and_nonzero(self) -> None:
        # Behavioral probe (PRRT...EVRiF/EVRiP): run the extracted
        # cleanup function under core-like set -Ee with a recording
        # on_exit; both rc=0 and rc=7 must reach on_exit with the
        # original status intact and the temp dir removed. The pre-fix
        # bare `(exit "$rc")` skipped on_exit for rc=7.
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        body = self._cleanup_zurg_tmp_body()
        func_lines = body.splitlines()
        func = "\n".join(func_lines[1:])  # drop the definition line
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mark = root / "mark"
            script = root / "probe.sh"
            script.write_text(
                "#!/usr/bin/env bash\n"
                "set -Ee -o pipefail\n"
                "trap 'echo ERR >>\"$MARK\"' ERR\n"
                'on_exit() { local ec=$?; echo "on_exit:$ec" >>"$MARK"; exit "$ec"; }\n'
                'ZURG_TMP="$(mktemp -d)"\n'
                "cleanup_zurg_tmp() {\n" + func + "\n}\n"
                'trap cleanup_zurg_tmp EXIT\nprintf \'%s\' "$ZURG_TMP" >"${MARK}.tmpdir"\n'
                'exit "$1"\n',
                encoding="utf-8",
            )
            for rc in (0, 7):
                mark.write_text("", encoding="utf-8")
                env = dict(os.environ, MARK=str(mark))
                r = subprocess.run(
                    ["bash", str(script), str(rc)],
                    capture_output=True,
                    text=True,
                    env=env,
                )
                self.assertEqual(r.returncode, rc, r.stderr)
                self.assertEqual(
                    mark.read_text(encoding="utf-8").strip(), f"on_exit:{rc}"
                )
                tmpdir = Path((root / "mark.tmpdir").read_text(encoding="utf-8"))
                self.assertFalse(tmpdir.exists())

    def test_update_passes_pinned_version_to_release_check(self) -> None:
        # PRRT...EVRh_: without the pin, an up-to-date $HOME/.zurg marker
        # makes check_for_gh_release return false before ZURG_VERSION is
        # read, so a different pinned release could never be selected.
        self.assertIn(
            'check_for_gh_release "zurg" "debridmediamanager/zurg-public" "${ZURG_VERSION:-}"',
            _code_lines(self.ct),
        )

    def test_rclone_example_uses_obscured_password(self) -> None:
        # PRRT...EVRiI: rclone treats `pass` as obscured (obscure.Reveal);
        # the plaintext config.yml password pasted verbatim decodes to a
        # different password and WebDAV auth fails.
        self.assertIn("rclone obscure", self.install)
        self.assertNotIn("pass = <password from config.yml>", self.install)
        self.assertNotIn("add pass = <password from config.yml>", self.install)

    # --- PRRT...UMbG: default config must not expose token unauthenticated ---
    def test_default_config_binds_loopback_with_credentials(self) -> None:
        self.assertIn('host: "127.0.0.1"', self.install)
        self.assertNotIn('host: "[::]"', self.install)
        self.assertIn('username: "${ZURG_USERNAME}"', self.install)
        self.assertIn('password: "${ZURG_PASSWORD}"', self.install)
        self.assertIn("od -An -N8 -tx1 /dev/urandom", self.install)
        # The now-unquoted heredoc must not expand the template's own
        # literal "$@" example hook argument.
        self.assertIn(r'plex_update.sh "\$@"', self.install)

    def test_catalog_says_credentials_gate_dashboard_webdav_api(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        notes = "\n".join(n["text"] for n in catalog["notes"])
        self.assertIn("dashboard", notes)
        self.assertIn("WebDAV", notes)
        self.assertIn("API", notes)
        self.assertNotIn("to protect /dav", notes)

    # --- header / syntax ---
    def test_installer_header_keeps_guest_contract(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("core/build.func", self.install)
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_ct_header_keeps_fixed_heretek_bootstrap(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("community-scripts/core/main", lines[3])

    def test_scripts_syntax_and_catalog_valid_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
