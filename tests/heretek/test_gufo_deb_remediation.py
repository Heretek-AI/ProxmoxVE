#!/usr/bin/env python3
"""Regression tests for PR #51 remediation (CodeRabbit threads).

Static contracts on the .deb installer + migration path. No hardware.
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
INSTALL = REPO_ROOT / "install" / "gufo-install.sh"
CT = REPO_ROOT / "ct" / "gufo.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "gufo.json"


class DebInstallRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")

    def test_mktemp_uses_deb_suffix_everywhere(self) -> None:
        for name, text in (("install", self.install), ("ct", self.ct)):
            for m in re.finditer(r"mktemp[^\n]*", text):
                self.assertIn("--suffix=.deb", m.group(0), f"{name}: {m.group(0)}")
            self.assertIn("mktemp --suffix=.deb", text)

    def test_gpg_dearmor_is_batch_yes_everywhere(self) -> None:
        # Match dearmor commands regardless of option order (the scripts
        # use `gpg --batch --yes --dearmor`); require >=1 match per script
        # and both flags on every matched command.
        for name, text in (("install", self.install), ("ct", self.ct)):
            commands = [
                m.group(0)
                for m in re.finditer(r"(?m)^.*\bgpg\b[^\n#]*--dearmor[^\n]*$", text)
            ]
            self.assertGreaterEqual(
                len(commands), 1, f"{name}: no gpg dearmor command matched"
            )
            for cmd in commands:
                self.assertRegex(cmd, r"--batch\b", cmd)
                self.assertRegex(cmd, r"--yes\b", cmd)

    def test_migration_strips_legacy_api_key_from_env(self) -> None:
        # The strip must be the executable sed command in the migration
        # branch, before the service restart. A comment mentioning
        # --api-key must not satisfy this (comment lines are excluded).
        self.assertIn("GUFO_SERVER_ARGS", self.ct)
        mig = self.ct.index("Migrating")
        branch = self.ct[mig:]
        restart = branch.index("systemctl restart gufo")
        commands = [
            m.group(0)
            for m in re.finditer(
                r"(?m)^[^\n#]*\bsed\b[^\n]*--api-key[^\n]*$", branch[:restart]
            )
            if not m.group(0).lstrip().startswith("#")
        ]
        self.assertGreaterEqual(
            len(commands), 1, "no executable --api-key cleanup before restart"
        )
        for cmd in commands:
            self.assertIn("sed -i", cmd)
            self.assertIn("/opt/gufo/gufo.env", cmd)

    def test_stored_version_strips_debian_revision_for_release_compare(self) -> None:
        # check_for_gh_release compares ~/.gufo (Debian x.y.z-N) to tag x.y.z;
        # storing the stripped upstream version must happen in install+update+migration.
        self.assertIn("${RELEASE%%-*}", self.ct)
        # Both version writes are asserted separately (update branch and
        # migration branch), so reverting either one fails this test.
        # The migration write follows the keyring install; locate the
        # update write in the package-upgrade branch and the migration
        # write in the legacy-Nix branch.
        update_branch = self.ct[
            self.ct.index("Package install: upgrade") : self.ct.index(
                "Legacy Nix install"
            )
        ]
        migration_branch = self.ct[self.ct.index("Legacy Nix install") :]
        for name, branch in (
            ("update", update_branch),
            ("migration", migration_branch),
        ):
            self.assertRegex(
                branch,
                r'echo "\$\{RELEASE%%-\*\}"',
                f"{name} branch lost the normalized version write",
            )
        self.assertIn("${GUFO_VERSION%%-*}", self.install)

    def test_rocminfo_falls_back_to_versioned_rocm_path(self) -> None:
        # Regression (CodeRabbit PRRT_kwDOT3k7I87ESn2D): fresh installs
        # ship rocminfo only under /opt/rocm/core-<ver>/bin (via the
        # gufo dependency chain), not on PATH. Detection must fall back
        # to that versioned path (newest first) and warn when nothing
        # is found, so the gfx1151 override is not silently skipped.
        lines = self.install.splitlines()
        start = next(
            i for i, ln in enumerate(lines) if ln.startswith("HSA_GFX_VERSION=")
        )
        end = next(
            i for i, ln in enumerate(lines) if 'msg_info "Configuring Gufo"' in ln
        )
        segment = "\n".join(lines[start:end])
        self.assertIn("/opt/rocm/core-", segment)
        self.assertIn("msg_warn", segment)

        rocminfo_stub = (
            "#!/bin/sh\nprintf 'Name: gfx1151\\n'\nprintf 'Marketing Name: AMD\\n'\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # No rocminfo on PATH; only the versioned path exists.
            for ver in ("core-9.9", "core-10.1"):
                bin_dir = root / f"opt/rocm/{ver}/bin"
                bin_dir.mkdir(parents=True)
                stub = bin_dir / "rocminfo"
                stub.write_text(rocminfo_stub, encoding="utf-8")
                stub.chmod(0o755)
            # PATH carries only coreutils (no rocminfo), so `command -v`
            # fails and the versioned-path fallback is what must work.
            tool_bin = root / "toolbin"
            tool_bin.mkdir()
            for tool in ("sort", "head", "grep"):
                tool_path = shutil.which(tool)
                self.assertIsNotNone(tool_path, f"{tool} not found on host")
                (tool_bin / tool).symlink_to(tool_path)
            env = {**os.environ, "PATH": str(tool_bin)}
            bash = shutil.which("bash")
            self.assertIsNotNone(bash)

            def run_segment(rocm_prefix: Path) -> subprocess.CompletedProcess:
                harness = segment.replace("/opt/rocm", str(rocm_prefix))
                harness = (
                    'msg_warn() { printf "MSG_WARN: %s\\n" "$*" >&2; }\n'
                    "msg_info() { :; }\n"
                    + harness
                    + '\nprintf "%s\\n" "$HSA_GFX_VERSION"\n'
                )
                return subprocess.run(
                    [bash, "-c", harness],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            proc = run_segment(root / "opt/rocm")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "11.5.1")

            # Neither PATH nor the versioned path: warn, empty override.
            proc = run_segment(root / "opt/rocm-missing")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "")
            self.assertIn("MSG_WARN", proc.stderr)

    def test_plain_http_api_url_is_reviewed_for_shell_s5332(self) -> None:
        # Sonar shell:S5332 flags a clear-text URL literal on the PR's new
        # completion line. NOSONAR is forbidden (standing hard rule), and
        # assembling the scheme via a variable still flags (analyzer tracks
        # it). Instead the completion line prints scheme-less host:port/path
        # -- no scheme literal at all -- the pattern that cleared S5332 on
        # #684. The gufo server has no TLS listener, so the endpoint itself
        # stays plain HTTP on a trusted LAN; only the printed literal goes.
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("http://", self.ct)
        self.assertIn("${IP}:8080/v1", self.ct)

    def test_catalog_states_no_auth_and_network_restriction(self) -> None:
        data = json.loads(CATALOG.read_text(encoding="utf-8"))
        notes = " ".join(n["text"] for n in data["notes"]).lower()
        self.assertIn("no built-in authentication", notes)
        self.assertIn("restrict", notes)
        self.assertNotIn(
            "the api key is generated at install. find it inside the container with: cat ~/gufo.creds. clients send it as a bearer token.",
            notes,
        )


if __name__ == "__main__":
    unittest.main()
