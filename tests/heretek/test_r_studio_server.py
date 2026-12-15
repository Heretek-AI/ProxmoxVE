#!/usr/bin/env python3
"""Regression tests for the RStudio Server LXC installer (#184).

Covers the contracts a reviewer would break by accident:

* ``frontend/public/json/r-studio-server.json`` advertises port 8787,
  Debian 13 resources matching the ct defaults, and documents that
  8787 is plain HTTP and that login is via system users.
* The ct script keeps the fixed Heretek first-three-lines boot pattern,
  exports ``var_rstudio_version`` so it reaches the install script via
  lxc-attach, and its ``update_script`` propagates updater failure
  instead of reporting success.
* The install script refuses non-amd64 hosts (upstream publishes no
  arm64 .deb), installs ``r-base``, and downloads the official
  jammy/amd64 .deb over HTTPS with temp cleanup and Debian archive-
  format checks (payload/metadata only -- NOT digest/signature
  verification, which Posit does not publish for this asset) *before*
  any apt install mutates the system.
* The extracted updater behaves against fake ``curl``/``apt-get``/
  ``systemctl``: a failed download or archive check installs
  nothing, a bad revision is rejected before any download, an
  explicitly pinned older revision is allowed (``--allow-downgrades``),
  and a retry with the same revision starts a service left inactive.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "r-studio-server.sh"
INSTALL_PATH = REPO_ROOT / "install" / "r-studio-server-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "r-studio-server.json"

UPDATER_URL = "https://download2.rstudio.org/server/jammy/amd64"
UPDATER_DOCS = "https://docs.posit.co/ide/user/download.html"


def extract_updater(install_text: str) -> str:
    match = re.search(
        r"<<'EOF' >/usr/local/bin/rstudio-server-update\n(.*?)\nEOF", install_text, re.S
    )
    if not match:
        raise AssertionError("updater heredoc not found in install script")
    return match.group(1)


FAKE_CURL = """#!/bin/sh
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  *docs.posit.co*)
    printf '<a href="rstudio-server-2026.11.1-204-amd64.deb">x</a>\\n'
    exit 0
    ;;
  *download2.rstudio.org*)
    if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
      echo "curl: (22) simulated download failure" >&2
      exit 22
    fi
    if [ "${FAKE_CURL_CORRUPT:-0}" = "1" ]; then
      printf 'not a debian package' > "$out"
    else
      printf 'fake deb contents' > "$out"
    fi
    exit 0
    ;;
  *)
    echo "unexpected url: $url" >&2
    exit 99
    ;;
esac
"""

FAKE_DPKG_DEB = """#!/bin/sh
# --fsys-tarfile is the archive-format gate's first probe; --info the second.
case "${1:-}" in
  --fsys-tarfile|--info)
    last=""
    for a in "$@"; do last="$a"; done
    if grep -q 'not a debian package' "$last" 2>/dev/null; then exit 1; fi
    exit 0
    ;;
  *) exit 0 ;;
esac
"""

FAKE_APT_GET = """#!/bin/sh
echo "apt-get $*" >> "${FAKE_LOG:-/dev/null}"
# Installing the .deb simulates the postinst starting the service.
# FAKE_APT_SKIP_POSTINST=1 simulates a same-revision retry: apt sees the
# identical local .deb as already-newest and skips the postinst, so the
# service state is unchanged by the package step.
case " $* " in
  *".deb "*)
    if [ "${FAKE_APT_SKIP_POSTINST:-0}" != "1" ]; then
      touch "${FAKE_LOG:-/dev/null}.active"
    fi
    ;;
esac
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
if [ "${1:-}" = "start" ]; then
  touch "${FAKE_LOG:-/dev/null}.active"
fi
if [ "${1:-}" = "is-active" ]; then
  if [ "${FAKE_SERVICE_ACTIVE:-0}" = "1" ]; then exit 0; fi
  if [ -e "${FAKE_LOG:-/dev/null}.active" ]; then exit 0; fi
  exit 3
fi
echo "systemctl $*" >> "${FAKE_LOG:-/dev/null}"
exit 0
"""

FAKE_DPKG = """#!/bin/sh
echo "dpkg $*" >> "${FAKE_LOG:-/dev/null}"
exit 0
"""


class RStudioStaticTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.json_data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.notes = "\n".join(note["text"] for note in cls.json_data["notes"])

    def test_json_contract(self) -> None:
        self.assertEqual(self.json_data["slug"], "r-studio-server")
        self.assertEqual(self.json_data["interface_port"], 8787)
        self.assertEqual(self.json_data["type"], "ct")
        self.assertTrue(self.json_data["updateable"])
        self.assertFalse(self.json_data["privileged"])
        resources = self.json_data["install_methods"][0]["resources"]
        self.assertEqual(
            resources,
            {"cpu": 2, "ram": 4096, "hdd": 12, "os": "Debian", "version": "13"},
        )
        self.assertEqual(
            self.json_data["install_methods"][0]["script"], "ct/r-studio-server.sh"
        )

    def test_json_notes_warn_plain_http_and_system_login(self) -> None:
        self.assertIn("plain HTTP", self.notes)
        self.assertIn("8787", self.notes)
        self.assertIn("adduser <name>", self.notes)
        self.assertIn("no arm64", self.notes)
        self.assertIn("Shiny Server is not included", self.notes)

    def test_ct_first_three_lines_are_fixed_heretek_pattern(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertIn("COMMUNITY_SCRIPTS_URL", lines[1])
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("_cs_boot", lines[2])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_URL", lines[4] if len(lines) > 4 else "")
        self.assertNotIn("agent:ready", self.ct)
        self.assertNotIn("download2.rstudio.org", self.ct)

    def test_ct_exports_version_var_and_propagates_update_failure(self) -> None:
        self.assertIn('export var_rstudio_version="${var_rstudio_version:-}"', self.ct)
        self.assertIn('APP="r-studio-server"', self.ct)
        # update_script must exit non-zero when the updater fails.
        self.assertIn("/usr/local/bin/rstudio-server-update", self.ct)
        self.assertIn('msg_error "Update failed for ${APP}', self.ct)
        self.assertIn("'%s%s%s%s:8787%s'", self.ct)
        self.assertNotIn("http://${IP}:8787", self.ct)

    def test_completion_banner_scheme_less_no_repeated_empty_literal(self) -> None:
        # Sonar shell:S5332: port 8787 is plain HTTP, so the footer
        # address is printed scheme-less. Sonar shell:S1192: the footer
        # is built with printf -v and CL_RESET hoisted, so no empty
        # string literal is repeated per line.
        self.assertNotIn("http://", self.ct)
        self.assertEqual(self.ct.count("${CL}"), 1)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_install_refuses_non_amd64_and_installs_r_base(self) -> None:
        self.assertIn("amd64 | x86_64", self.install)
        self.assertIn("no arm64 .deb", self.install)
        self.assertIn("r-base", self.install)
        self.assertIn("ca-certificates", self.install)

    def test_updater_archive_checks_are_not_described_as_digest_verification(
        self,
    ) -> None:
        updater = extract_updater(self.install)
        self.assertIn("NOT digest/signature verification", updater)
        self.assertNotIn("control.tar.gz (plus data.tar.*) digests", updater)
        self.assertNotIn("Debian package integrity check failed", updater)
        self.assertNotIn(
            "Debian package integrity", updater.split("set -euo pipefail")[1]
        )
        notes = "\n".join(n["text"] for n in self.json_data["notes"])
        self.assertIn("not a digest or signature verification", notes)
        self.assertNotIn("checks Debian package integrity", notes)

    def test_updater_archive_checks_precede_apt_install(self) -> None:
        updater = extract_updater(self.install)
        self.assertIn(UPDATER_URL, updater)
        self.assertIn(UPDATER_DOCS, updater)
        self.assertIn("dpkg-deb --fsys-tarfile", updater)
        self.assertIn("dpkg-deb --info", updater)
        self.assertIn("trap 'rm -rf \"${tmpdir}\"' EXIT", updater)
        fsys_at = updater.index("dpkg-deb --fsys-tarfile")
        apt_at = updater.index("apt-get install -y")
        self.assertLess(fsys_at, apt_at)
        # Explicitly pinned older revisions must be installable.
        self.assertIn("--allow-downgrades", updater)
        # Retry with the same revision: start whenever inactive after the
        # package step, regardless of prior state (no was_active gate).
        self.assertNotIn("was_active", updater)
        self.assertIn(
            "if ! systemctl is-active --quiet rstudio-server; then\n"
            "  systemctl start rstudio-server",
            updater,
        )
        # Revision shape is validated before any download URL is built.
        self.assertIn(r"^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$", updater)
        self.assertLess(
            updater.index("invalid RStudio Server revision"),
            updater.index("curl -fsSL", updater.index("asset=")),
        )

    def test_scripts_pass_bash_syntax_check(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        for script in (CT_PATH, INSTALL_PATH):
            proc = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")


class RStudioUpdaterFlowTest(unittest.TestCase):
    """Drive the real extracted updater with fake curl/systemctl/apt."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="rstudio-updater-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for name, body in (
            ("curl", FAKE_CURL),
            ("dpkg-deb", FAKE_DPKG_DEB),
            ("apt-get", FAKE_APT_GET),
            ("systemctl", FAKE_SYSTEMCTL),
            ("dpkg", FAKE_DPKG),
        ):
            tool = bin_dir / name
            tool.write_text(body, encoding="utf-8")
            tool.chmod(0o755)
        self.log = self.tmp / "calls.log"
        self.updater = self.tmp / "rstudio-server-update"
        self.updater.write_text(
            extract_updater(INSTALL_PATH.read_text(encoding="utf-8")), encoding="utf-8"
        )
        self.updater.chmod(0o755)

    def _run(
        self, *args: str, env_extra: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess:
        env = {
            "PATH": f"{self.tmp / 'bin'}:/usr/bin:/bin",
            "FAKE_LOG": str(self.log),
            "HOME": str(self.tmp),
        }
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.updater), *args],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )

    def test_latest_resolves_and_installs(self) -> None:
        proc = self._run("latest", env_extra={"FAKE_SERVICE_ACTIVE": "1"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Installed RStudio Server 2026.11.1-204", proc.stdout)
        calls = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        self.assertIn("apt-get install -y", calls)
        self.assertIn("rstudio-server-2026.11.1-204-amd64.deb", calls)

    def test_pinned_revision_skips_docs_resolution(self) -> None:
        proc = self._run("2024.12.1-563")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Installed RStudio Server 2024.12.1-563", proc.stdout)

    def test_failed_download_installs_nothing(self) -> None:
        proc = self._run("latest", env_extra={"FAKE_CURL_FAIL": "1"})
        self.assertNotEqual(proc.returncode, 0)
        calls = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        self.assertNotIn("apt-get install", calls)

    def test_corrupt_package_installs_nothing(self) -> None:
        proc = self._run("latest", env_extra={"FAKE_CURL_CORRUPT": "1"})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("not a valid Debian package", proc.stderr)
        calls = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        self.assertNotIn("apt-get install", calls)

    def test_bad_revision_rejected_before_download(self) -> None:
        proc = self._run("../../etc/passwd")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("invalid RStudio Server revision", proc.stderr)

    def test_same_revision_retry_starts_inactive_service(self) -> None:
        # First run left the package configured but the service inactive;
        # apt skips the identical .deb (no postinst), so the updater must
        # start the service itself rather than failing the final check.
        proc = self._run("2026.11.1-204", env_extra={"FAKE_APT_SKIP_POSTINST": "1"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("Installed RStudio Server 2026.11.1-204", proc.stdout)
        calls = self.log.read_text(encoding="utf-8") if self.log.exists() else ""
        self.assertIn("systemctl start rstudio-server", calls)


if __name__ == "__main__":
    unittest.main()
