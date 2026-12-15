#!/usr/bin/env python3
"""Regression tests for the Scrob updater (PR #682).

update_script() in ct/scrob.sh governs an in-container /opt/scrob tree
and systemd services, so it cannot run unprivileged on the host. The
regression is pinned structurally instead: these tests drive the real
update path with a fake git/systemctl/uv/npm harness, rewriting only
the absolute /opt/scrob prefix to a temp sandbox (and stubbing the
core helpers the script expects).

Covered (CodeRabbit PRRT_kwDOT3k7I87ESXJl):
  * A failed dep install / frontend build after checkout must NOT be
    treated as "No update required" on retry (the marker, not HEAD,
    decides completion, and the remainder re-runs).
  * On failure the services are restarted and the marker is absent.
  * On success the marker is written only after build + restart.
  * No-update is a true no-op when marker == latest tag.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCROB = REPO_ROOT / "ct" / "scrob.sh"
INSTALL_SCROB = REPO_ROOT / "install" / "scrob-install.sh"

TOOLS = ("bash", "git")


def _have_tools() -> bool:
    return all(shutil.which(t) for t in TOOLS)


def extract_update_function(source: str) -> str:
    """Return the update_script() body from ct/scrob.sh."""
    start = source.find("function update_script() {")
    if start < 0:
        raise AssertionError("update_script not found in ct/scrob.sh")
    end = source.find("\n}\n", start)
    if end < 0:
        raise AssertionError("update_script closing brace not found")
    return source[start : end + 3]


FAKE_HELPERS = r"""
msg_info()  { echo "MSG_INFO: $*"; }
msg_ok()    { echo "MSG_OK: $*"; }
msg_error() { echo "MSG_ERROR: $*"; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
STD=""
APP="Scrob"
"""

FAKE_GIT = r"""#!/usr/bin/env bash
# Fake git driven by files in $FAKE_STATE: head, latest_tag, latest_commit.
echo "git $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  rev-parse) cat "$FAKE_STATE/head" ;;
  fetch) exit 0 ;;
  tag) cat "$FAKE_STATE/latest_tag" ;;
  rev-list) cat "$FAKE_STATE/latest_commit" ;;
  checkout)
    # HEAD moves to the latest commit only for a checkout of the tag.
    if [[ "$2" == "$(cat "$FAKE_STATE/latest_tag")" ]]; then
      cat "$FAKE_STATE/latest_commit" > "$FAKE_STATE/head"
    fi
    exit "${FAKE_GIT_CHECKOUT_EXIT:-0}" ;;
  *) echo "unexpected fake git args: $*" >&2; exit 1 ;;
esac
"""

FAKE_TOOL = r"""#!/usr/bin/env bash
# Generic fake for systemctl/uv/npm/chown: log the call, fail on demand.
name="$(basename "$0")"
echo "$name $*" >> "$FAKE_STATE/calls.log"
var="FAKE_${name^^}_EXIT"
exit "${!var:-0}"
"""


class ScrobUpdateRegressionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not _have_tools():
            raise unittest.SkipTest(f"requires tools: {TOOLS}")

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="scrob-update-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "state"
        self.state.mkdir()
        self.sandbox = self.tmp / "opt" / "scrob"
        (self.sandbox / "backend").mkdir(parents=True)
        (self.sandbox / "frontend").mkdir(parents=True)
        (self.sandbox / ".git").mkdir(parents=True)
        (self.sandbox / ".env").write_text("DATABASE_URL=orig\nSECRET_KEY=orig\n")
        (self.state / "calls.log").write_text("")
        (self.state / "latest_tag").write_bytes(b"v2.44.0\n")
        (self.state / "latest_commit").write_bytes(
            b"newcommit000000000000000000000000000000\n"
        )
        (self.state / "head").write_bytes(b"oldcommit000000000000000000000000000000\n")
        self.bindir = self.tmp / "bin"
        self.bindir.mkdir()
        for name, body in (
            ("git", FAKE_GIT),
            ("systemctl", FAKE_TOOL),
            ("uv", FAKE_TOOL),
            ("npm", FAKE_TOOL),
            ("chown", FAKE_TOOL),
        ):
            p = self.bindir / name
            p.write_text(body)
            p.chmod(0o755)

    def run_update(self, env_extra=None):
        source = CT_SCROB.read_text(encoding="utf-8")
        body = extract_update_function(source)
        # Rewrite only the absolute install prefix into the sandbox.
        body = body.replace("/opt/scrob_env_backup", str(self.tmp / "scrob_env_backup"))
        body = body.replace("/opt/scrob", str(self.sandbox))
        body = body.replace("/opt/uv-python", str(self.tmp / "uv-python"))
        script = self.tmp / "run-update.sh"
        script.write_text(
            "#!/usr/bin/env bash\n" + FAKE_HELPERS + body + "\nupdate_script\n"
        )
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env.get('PATH', '')}"
        env["FAKE_STATE"] = str(self.state)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(script)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self) -> str:
        return (self.state / "calls.log").read_text()

    @property
    def marker(self) -> Path:
        return self.sandbox / ".installed-version"

    def test_failed_build_does_not_write_marker_and_restarts_services(self):
        r = self.run_update({"FAKE_NPM_EXIT": "9"})
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertFalse(self.marker.exists(), "marker written on failed build")
        self.assertIn("systemctl stop scrob-frontend scrob-backend", self.calls())
        self.assertIn("systemctl start scrob-backend scrob-frontend", self.calls())
        self.assertEqual(
            (self.sandbox / ".env").read_text(),
            "DATABASE_URL=orig\nSECRET_KEY=orig\n",
        )
        # HEAD did move to the new tag (checkout succeeded) ...
        self.assertEqual(
            (self.state / "head").read_text().strip(),
            "newcommit000000000000000000000000000000",
        )

    def test_retry_after_failed_build_reruns_remainder(self):
        r1 = self.run_update({"FAKE_NPM_EXIT": "9"})
        self.assertNotEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        (self.state / "calls.log").write_text("")
        r2 = self.run_update()
        out2 = r2.stdout + r2.stderr
        self.assertEqual(r2.returncode, 0, out2)
        self.assertNotIn("No update required", out2)
        self.assertIn("Resuming", out2)
        self.assertIn("uv sync", self.calls())
        self.assertIn("npm ci", self.calls())
        self.assertIn("npm run build", self.calls())
        self.assertTrue(self.marker.exists())
        self.assertEqual(self.marker.read_text().strip(), "v2.44.0")

    def test_successful_update_writes_marker_after_restart(self):
        r = self.run_update()
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertTrue(self.marker.exists())
        self.assertEqual(self.marker.read_text().strip(), "v2.44.0")
        self.assertIn("systemctl start scrob-backend scrob-frontend", self.calls())

    def test_no_update_required_only_when_marker_matches_latest(self):
        (self.state / "head").write_bytes(b"newcommit000000000000000000000000000000\n")
        self.marker.write_text("v2.44.0\n")
        r = self.run_update()
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertIn("No update required", out)
        self.assertNotIn("systemctl stop", self.calls())

    def test_install_writes_marker_after_services_started(self):
        source = INSTALL_SCROB.read_text(encoding="utf-8")
        services = source.find("systemctl enable -q --now scrob-frontend")
        marker = source.find(".installed-version")
        self.assertGreaterEqual(services, 0)
        self.assertGreater(marker, services)

    # --- backup-validity / restore-failure regressions (CodeRabbit
    # PRRT_kwDOT3k7I87ES-_B / PRRT_kwDOT3k7I87ES-_M) ---

    def _install_cp_stub(self) -> Path:
        """cp stub: fails the backup copy (env_source -> backup) when
        FAKE_CP_BACKUP_EXIT is set, the restore copy (backup -> .env) when
        FAKE_CP_RESTORE_EXIT is set; otherwise delegates to the real cp."""
        real_cp = shutil.which("cp")
        stub = self.bindir / "cp"
        stub.write_text(
            "#!/usr/bin/env bash\n"
            f'REAL_CP="{real_cp}"\n'
            'src="${1:-}"\n'
            'dest="${2:-}"\n'
            'case "$dest" in\n'
            "  */scrob_env_backup)\n"
            '    if [[ -n "${FAKE_CP_BACKUP_EXIT:-}" ]]; then\n'
            '      printf "partial" > "$dest"; exit "${FAKE_CP_BACKUP_EXIT}"; fi ;;\n'
            "  */.env)\n"
            '    if [[ -n "${FAKE_CP_RESTORE_EXIT:-}" ]]; then\n'
            '      exit "${FAKE_CP_RESTORE_EXIT}"; fi ;;\n'
            "esac\n"
            'exec "$REAL_CP" "$@"\n'
        )
        stub.chmod(0o755)
        return self.tmp / "scrob_env_backup"

    def test_failed_backup_is_not_restored_over_intact_env(self):
        """A partial/failed backup must never overwrite the intact .env:
        the failure handler restarts services with the original config."""
        backup = self._install_cp_stub()
        r = self.run_update({"FAKE_CP_BACKUP_EXIT": "1", "FAKE_NPM_EXIT": "9"})
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(
            (self.sandbox / ".env").read_text(),
            "DATABASE_URL=orig\nSECRET_KEY=orig\n",
        )
        self.assertIn("systemctl start scrob-backend scrob-frontend", self.calls())
        self.assertFalse(self.marker.exists())

    def test_failed_backup_aborts_before_checkout(self):
        """Backup failure is detected before checkout/deps: no tag move,
        no marker, services restarted with the untouched .env."""
        self._install_cp_stub()
        r = self.run_update({"FAKE_CP_BACKUP_EXIT": "1"})
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(
            (self.sandbox / ".env").read_text(),
            "DATABASE_URL=orig\nSECRET_KEY=orig\n",
        )
        self.assertEqual(
            (self.state / "head").read_text().strip(),
            "oldcommit000000000000000000000000000000",
        )
        self.assertNotIn("git checkout", self.calls())
        self.assertFalse(self.marker.exists())

    def test_failed_restore_retains_backup_and_skips_marker(self):
        """If the success-path restore copy fails, the backup is retained
        and the completion marker is NOT written (retry must re-run)."""
        backup = self._install_cp_stub()
        intact_env = (self.sandbox / ".env").read_text()
        r = self.run_update({"FAKE_CP_RESTORE_EXIT": "1"})
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertFalse(self.marker.exists(), "marker written despite failed restore")
        self.assertTrue(backup.is_file(), "backup deleted despite failed restore")
        self.assertEqual(backup.read_text(), intact_env)
        self.assertIn("systemctl start scrob-backend scrob-frontend", self.calls())

    def test_update_marker_written_only_after_service_start(self):
        source = CT_SCROB.read_text(encoding="utf-8")
        start = source.find("systemctl start scrob-backend scrob-frontend || exit 1")
        marker = source.find('>"${version_marker}"')
        self.assertGreaterEqual(start, 0)
        self.assertGreater(marker, start)
        gate = source.find('INSTALLED_VERSION}" == "${LATEST_TAG}"')
        self.assertGreaterEqual(gate, 0)


if __name__ == "__main__":
    unittest.main()
