#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #663 (Tuwunel).

1. Major: installers run with stdin piped from the ct script, so
   `read -p ... var_server_name` read the *script* from stdin instead of
   the operator. The prompt must read from /dev/tty when available.
2. Major: var_server_name was not exported from ct/tuwunel.sh, so a
   preset value never reached the installer inside the container
   (CONTRIBUTING.md `var_` pattern requires export).
3. Minor: the generated updater stopped tuwunel BEFORE download/verify,
   so a failed update left the service stopped. Download+verify must
   happen before any stop, and a failure after the stop must restart.
4. Major: tuwunel.toml was chmod 600 root-owned while the service runs
   as User=tuwunel, so the service could not read its config. The file
   must be owned by the tuwunel user (or group-readable).
5. Major (round 3): the updater staged the download via a bare
   `mktemp -d` (/tmp). When /tmp and /opt are different filesystems
   the final `mv` degrades to a copy that truncates the destination
   before writing, so a failed copy destroys the previous
   executable. Staging must live under /opt/tuwunel so the swap is
   a same-filesystem rename, with download+verify still before stop.
6. Major: the installer enabled tuwunel.service but never started it.
   It must `systemctl start` with failure propagation.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "tuwunel.sh"
INSTALL_PATH = REPO_ROOT / "install" / "tuwunel-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "tuwunel.json"


def extract_updater(install_text: str) -> str:
    match = re.search(r"cat <<'MAIN'\n(.*?)\nMAIN", install_text, re.S)
    if not match:
        raise AssertionError("updater MAIN heredoc not found in install script")
    return match.group(1)


def extract_function(install_text: str, name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{(.*?)^\}}", install_text, re.S | re.M)
    if not match:
        raise AssertionError(f"function {name} not found")
    return match.group(1)


class TuwunelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.updater = extract_updater(cls.install)

    def test_prompt_reads_from_tty(self):
        self.assertIn("read -r -p", self.install)
        self.assertRegex(self.install, r"read -r -p .* </dev/tty")
        self.assertIn("/dev/tty", self.install.split("read -r -p")[0][-2000:])

    def test_var_server_name_exported_from_ct(self):
        self.assertRegex(
            self.ct, r'(?m)^export var_server_name="\$\{var_server_name:-\}"$'
        )

    def test_updater_downloads_and_verifies_before_stop(self):
        download_at = self.updater.index('tuwunel_download_release "$LATEST"')
        stop_at = self.updater.index("systemctl stop tuwunel")
        self.assertLess(download_at, stop_at)

    def test_updater_stages_under_opt_same_filesystem(self):
        # Round-3 regression: staging dir is created under /opt/tuwunel
        # (template form), never a bare mktemp -d in /tmp.
        self.assertRegex(
            self.updater, r'mktemp -d /opt/tuwunel/\.update\.XXXXXX'
        )
        self.assertNotRegex(
            self.updater, r'TUWUNEL_STAGED_BINARY="\$\(mktemp -d\)/'
        )
        self.assertIn(
            'TUWUNEL_STAGED_BINARY="${TUWUNEL_STAGED_DIR}/tuwunel.new"',
            self.updater,
        )
        # Order preserved: stage -> download/verify -> stop -> rename.
        stage_at = self.updater.index("mktemp -d /opt/tuwunel/")
        download_at = self.updater.index('tuwunel_download_release "$LATEST"')
        stop_at = self.updater.index("systemctl stop tuwunel")
        mv_at = self.updater.index('mv "$TUWUNEL_STAGED_BINARY" /opt/tuwunel/tuwunel')
        self.assertLess(stage_at, download_at)
        self.assertLess(download_at, stop_at)
        self.assertLess(stop_at, mv_at)
        # Staging directory is cleaned up on every exit path.
        self.assertIn("trap 'rm -rf \"${TUWUNEL_STAGED_DIR}\"' EXIT", self.updater)

    def test_updater_restarts_on_failure_after_stop(self):
        stop_at = self.updater.index("systemctl stop tuwunel")
        tail = self.updater[stop_at:]
        self.assertRegex(tail, r"trap .*systemctl start tuwunel")

    def test_toml_owned_by_service_user(self):
        self.assertRegex(
            self.install,
            r"chown tuwunel:tuwunel /etc/tuwunel/tuwunel\.toml",
        )
        # chmod 600 is fine once the owner is the service user; what must
        # not happen is root ownership with no service-user read access.
        self.assertIn("chown tuwunel:tuwunel /etc/tuwunel/tuwunel.toml", self.install)

    def test_installer_starts_service(self):
        # After enable, a start whose failure aborts the install.
        enable_at = self.install.index("systemctl enable -q tuwunel")
        tail = self.install[enable_at:]
        self.assertRegex(tail, r"systemctl start tuwunel")

    def test_json_declares_app_var(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        names = [v.get("name") for v in data.get("app_vars", [])]
        self.assertIn("var_server_name", names)


if __name__ == "__main__":
    unittest.main()
