#!/usr/bin/env python3
"""Regression tests for the iperf3 LXC installer (issue #268).

Covers the contracts a reviewer would otherwise only catch by reading
both scripts end-to-end:

1. The ct script's first three lines are the fixed Heretek bootstrap
   (byte-identical to ct/ztnet.sh) and APP derives the right installer
   name (install/iperf3-install.sh).
2. var_iperf3_version is exported, so the pinned version reaches the
   install script through lxc-attach; JSON resources match the ct
   defaults and the metadata os is "Debian" (case-sensitive lookup).
3. The embedded iperf3-build-install helper rejects malformed versions
   before building any path, refuses to proceed without a well-formed
   SHA-256 digest, and verifies the tarball before extracting/building.
4. The systemd unit runs the server on port 5201 as the restricted
   iperf3 user; the frontend JSON documents server mode with
   interface_port null and no web interface.

Behavioral probes (subprocess) run the extracted helper with a stubbed
curl for the two failure modes that must fail closed: a tampered pinned
tarball and a release with no published digest.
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
CT_PATH = REPO_ROOT / "ct" / "iperf3.sh"
INSTALL_PATH = REPO_ROOT / "install" / "iperf3-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "iperf3.json"
ZTNET_PATH = REPO_ROOT / "ct" / "ztnet.sh"

PINNED_VERSION = "3.22.1"
PINNED_SHA256 = "de018b5252e2a7068c89fac8b35a295d83334f2b7814aa9532a2a8107b04a4a9"


def extract_heredoc(text: str, marker: str, terminator: str) -> str:
    start = text.index(marker) + len(marker)
    end = text.index(terminator, start)
    return text[start:end] + "\n"


def line_no(text: str, pattern: str) -> int:
    for i, line in enumerate(text.splitlines(), start=1):
        if re.search(pattern, line):
            return i
    raise AssertionError(f"pattern not found: {pattern!r}")


class Iperf3InstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.helper = extract_heredoc(
            cls.install,
            ">/usr/local/bin/iperf3-build-install\n",
            "\nEOF\nchmod +x /usr/local/bin/iperf3-build-install",
        )
        cls.unit = extract_heredoc(
            cls.install,
            ">/etc/systemd/system/iperf3.service\n",
            "\nEOF\n$STD systemctl daemon-reload",
        )

    def test_first_three_lines_match_ztnet_bootstrap(self):
        ct_lines = self.ct.splitlines()[:3]
        ztnet_lines = ZTNET_PATH.read_text(encoding="utf-8").splitlines()[:3]
        self.assertEqual(ct_lines, ztnet_lines)
        self.assertTrue(
            ct_lines[1].startswith('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-')
        )

    def test_app_derives_existing_installer(self):
        self.assertIn('APP="iperf3"', self.ct)
        self.assertTrue(INSTALL_PATH.exists())
        # No ASCII banner: core only serves banners for its catalogue.
        self.assertNotIn("figlet", self.ct)
        self.assertNotRegex(self.ct, r"^\s*#\s*[-=/\\|]{6,}")

    def test_no_agent_ready_in_new_files(self):
        for name, text in (
            ("ct", self.ct),
            ("install", self.install),
            ("json", JSON_PATH.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("agent:ready", text, name)

    def test_version_exported_to_install_script(self):
        self.assertIn(
            'export var_iperf3_version="${var_iperf3_version:-3.22.1}"', self.ct
        )
        self.assertIn(
            'IPERF3_VERSION="${var_iperf3_version:-${IPERF3_PINNED_VERSION}}"',
            self.install,
        )

    def test_pinned_version_and_digest_consistent(self):
        self.assertIn(f'IPERF3_PINNED_VERSION="{PINNED_VERSION}"', self.install)
        self.assertIn(f'IPERF3_PINNED_SHA256="{PINNED_SHA256}"', self.install)
        self.assertIn(f'pinned_version="{PINNED_VERSION}"', self.helper)
        self.assertIn(f'pinned_sha256="{PINNED_SHA256}"', self.helper)
        self.assertIn(
            PINNED_VERSION,
            self.meta["description"] + " ".join(n["text"] for n in self.meta["notes"]),
        )

    def test_helper_rejects_malformed_versions_before_any_path_use(self):
        # Upstream publishes both X.Y and X.Y.Z releases (e.g. 3.22 and
        # 3.22.1, tarball + .sha256 asset); accept either, reject the rest.
        self.assertIn(r"^[0-9]+\.[0-9]+(\.[0-9]+)?$", self.helper)
        gate = line_no(
            self.helper,
            r'\[\[ "\$\{version\}" =~ \^\[0-9\]\+\\\.\[0-9\]\+',
        )
        asset_line = line_no(self.helper, r'^asset="iperf-\$\{version\}\.tar\.gz"$')
        self.assertLess(gate, asset_line)
        self.assertIn("refusing to build unverified", self.helper)

    def test_helper_verifies_checksum_before_extracting(self):
        verify_at = line_no(self.helper, r"sha256sum -c --quiet -")
        extract_at = line_no(self.helper, r"tar -xzf")
        self.assertLess(verify_at, extract_at)

    def test_service_unit_runs_server_on_5201_as_restricted_user(self):
        self.assertIn(
            "ExecStart=/usr/local/bin/iperf3 -s -p 5201 --interval 0", self.unit
        )
        self.assertIn("User=iperf3", self.unit)
        self.assertIn("NoNewPrivileges=true", self.unit)
        self.assertIn("ProtectSystem=strict", self.unit)

    def test_json_contract(self):
        self.assertEqual(self.meta["slug"], "iperf3")
        self.assertEqual(self.meta["type"], "ct")
        self.assertIsNone(self.meta["interface_port"])
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(
            resources,
            {"cpu": 2, "ram": 2048, "hdd": 8, "os": "Debian", "version": "13"},
        )
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/iperf3.sh")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("5201", notes)
        self.assertIn("no web interface", notes.lower())

    def test_ct_resources_match_json(self):
        for key, json_key in (
            ("var_cpu", "cpu"),
            ("var_ram", "ram"),
            ("var_disk", "hdd"),
        ):
            m = re.search(rf'^{key}="\$\{{{key}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(m, key)
            self.assertEqual(
                int(m.group(1)),
                self.meta["install_methods"][0]["resources"][json_key],
                key,
            )

    # --- behavioral probes against the extracted helper ---

    def _run_helper(self, args, env_extra=None):
        bash = shutil.which("bash")
        if bash is None:
            raise unittest.SkipTest("requires bash")
        with tempfile.TemporaryDirectory() as td:
            helper = Path(td) / "iperf3-build-install"
            helper.write_text(self.helper, encoding="utf-8")
            helper.chmod(0o755)
            env = dict(os.environ)
            if env_extra:
                env.update(env_extra)
            return subprocess.run(
                [str(helper), *args],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
            )

    def test_helper_rejects_malformed_versions(self):
        for bad in (
            "../../etc/passwd",
            "3.22.1; rm -rf /",
            "v3.22.1;id",
            "3",
            "3.",
            "3.22.",
            "3.22.1.4",
            "3.x",
        ):
            r = self._run_helper([bad])
            self.assertEqual(r.returncode, 1, bad)
            self.assertIn("invalid iperf3 version", r.stderr, bad)

    def test_helper_accepts_two_component_version(self):
        # Upstream publishes X.Y releases (e.g. 3.22) with tarball +
        # .sha256 assets; the gate must let them through to the digest
        # stage (here stubbed to fail closed) instead of rejecting.
        bash = shutil.which("bash")
        if bash is None:
            raise unittest.SkipTest("requires bash")
        with tempfile.TemporaryDirectory() as shim:
            stub = Path(shim) / "curl"
            stub.write_text(
                "#!/usr/bin/env bash\n"
                'out=""\n'
                'while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done\n'
                "printf 'garbage' > \"$out\"\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            env = {"PATH": f"{shim}:{os.environ['PATH']}"}
            r = self._run_helper(["3.22"], env_extra=env)
            self.assertEqual(r.returncode, 1)
            self.assertNotIn("invalid iperf3 version", r.stderr)
            self.assertIn("no SHA-256 digest available", r.stderr)

    def test_helper_stages_validates_then_activates_with_rollback(self):
        # The live install is never touched until the staged build is
        # validated; activation preserves the previous artifacts and
        # rolls back on failure (including ldconfig), and the version
        # records are written only after activation succeeds.
        self.assertIn('make install DESTDIR="${tmpdir}/stage"', self.helper)
        self.assertNotIn("make install)", self.helper)
        stage_check = self.helper.index("binary missing from staged install")
        activate = self.helper.index('live_bin="/usr/local/bin/iperf3"')
        self.assertLess(stage_check, activate)
        self.assertIn("restore_previous", self.helper)
        self.assertIn("activate_fail", self.helper)
        # Rollback writes to the LIVE lib dir, and the staged real file
        # is preferred over its soname symlink (installing the symlink
        # alone would not install the library body).
        self.assertIn('cp -a "${f}" "${live_lib_dir}/"', self.helper)
        self.assertIn("libiperf.so.*", self.helper)
        self.assertIn('live_lib_dir="${stage_lib_dir#"${tmpdir}/stage"}"', self.helper)
        records = self.helper.index("/opt/iperf3/VERSION")
        ldconfig_activation = self.helper.index("ldconfig || activate_fail")
        self.assertLess(ldconfig_activation, records)

    def test_unit_does_not_classify_exit_1_as_success(self):
        self.assertNotIn("SuccessExitStatus", self.unit)
        self.assertIn("Restart=on-failure", self.unit)

    def test_helper_rejects_tampered_tarball(self):
        # Stub curl to serve garbage for every URL; the pinned digest
        # check must fail closed before any extraction happens.
        bash = shutil.which("bash")
        if bash is None:
            raise unittest.SkipTest("requires bash")
        with tempfile.TemporaryDirectory() as shim:
            stub = Path(shim) / "curl"
            stub.write_text(
                "#!/usr/bin/env bash\n"
                'out=""\n'
                'while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done\n'
                "printf 'tampered-not-the-tarball' > \"$out\"\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            env = {"PATH": f"{shim}:{os.environ['PATH']}"}
            r = self._run_helper([PINNED_VERSION], env_extra=env)
            self.assertEqual(r.returncode, 1)
            self.assertIn("SHA-256 verification failed", r.stderr)

    def test_helper_refuses_release_without_published_digest(self):
        bash = shutil.which("bash")
        if bash is None:
            raise unittest.SkipTest("requires bash")
        with tempfile.TemporaryDirectory() as shim:
            stub = Path(shim) / "curl"
            stub.write_text(
                "#!/usr/bin/env bash\n"
                'out=""\n'
                'while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done\n'
                "printf 'tampered-not-the-tarball' > \"$out\"\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            env = {"PATH": f"{shim}:{os.environ['PATH']}"}
            r = self._run_helper(["9.9.9"], env_extra=env)
            self.assertEqual(r.returncode, 1)
            self.assertIn("no SHA-256 digest available", r.stderr)


if __name__ == "__main__":
    unittest.main()
