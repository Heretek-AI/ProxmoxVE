#!/usr/bin/env python3
"""Regression tests for the BetterShift installer (issue #398).

BetterShift runs upstream's official Docker image inside the LXC, so the
interesting logic is the embedded ``bettershift-update`` helper that
``/usr/bin/update`` calls: it rewrites the pinned image tag in the compose
file, pulls before touching the running service, snapshots the SQLite
database (stopped) before the swap, health-polls the app's own
``/api/health`` endpoint, and rolls the tag back when the new release
never becomes healthy.

These tests extract that helper verbatim from
``install/bettershift-install.sh`` and drive it with stubbed
``docker``/``curl``/``systemctl`` binaries. Covered behaviours:

* happy path: tag rewritten, VERSION recorded, no rollback;
* unhealthy new release: tag rolled back, service restarted;
* failed pull: compose file untouched, running service never restarted;
* database snapshot taken (stopped) before the swap and retained;
* already-installed tag: no pull/restart, exit 0;
* concurrent run refused via the flock guard;
* invalid tag rejected before the compose file is touched.

Requires: bash.
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "bettershift.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "bettershift-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "bettershift.json"

COMPOSE_TEMPLATE = """\
services:
  bettershift:
    image: ghcr.io/pantelx/bettershift:{tag}
    container_name: bettershift
    restart: unless-stopped
    ports:
      - "3000:3000"
    volumes:
      - ./data:/app/data
      - ./uploads:/app/public/uploads
    env_file:
      - .env
"""


def extract_updater() -> str:
    """Return the embedded bettershift-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(
        r"<<'BSUPDATE' >.*/bettershift-update\n(.*?)\nBSUPDATE\n", text, re.S
    )
    if not match:
        raise AssertionError("embedded bettershift-update heredoc not found")
    return match.group(1)


class BetterShiftStaticTests(unittest.TestCase):
    def test_ct_first_three_lines_fixed(self) -> None:
        lines = CT_SCRIPT.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith("_cs_boot="))
        self.assertIn("community-scripts/core/main}/core/build.func", lines[3])

    def test_no_ascii_banner(self) -> None:
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            self.assertNotIn("figlet", path.read_text(encoding="utf-8"))

    def test_setup_docker_used(self) -> None:
        self.assertIn("setup_docker", INSTALL_SCRIPT.read_text(encoding="utf-8"))

    def test_json_catalogue(self) -> None:
        import json

        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "bettershift")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["interface_port"], 3000)
        self.assertEqual(data["install_methods"][0]["script"], "ct/bettershift.sh")


class BetterShiftUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.app_dir = self.root / "opt" / "bettershift"
        self.app_dir.mkdir(parents=True)
        (self.app_dir / "data").mkdir()
        (self.app_dir / "data" / "sqlite.db").write_bytes(b"fake-sqlite")
        self.compose = self.app_dir / "docker-compose.yml"
        self.compose.write_text(COMPOSE_TEMPLATE.format(tag="v3.2.0"), encoding="utf-8")
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text("BETTER_AUTH_SECRET=x\n", encoding="utf-8")

        self.bindir = self.root / "bin"
        self.bindir.mkdir()
        self.log = self.root / "calls.log"
        self.log.write_text("", encoding="utf-8")

        self._stub(
            "docker",
            """\
#!/usr/bin/env bash
echo "docker $*" >> "$CALL_LOG"
if [[ "${STUB_PULL_FAIL:-0}" == "1" && "$1" == "pull" ]]; then
  echo "pull access denied" >&2
  exit 1
fi
exit 0
""",
        )
        self._stub(
            "systemctl",
            """\
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALL_LOG"
if [[ "${STUB_STOP_FAIL:-0}" == "1" && "$1" == "stop" ]]; then
  echo "stop failed" >&2
  exit 1
fi
exit 0
""",
        )
        self._stub(
            "curl",
            """\
#!/usr/bin/env bash
echo "curl $*" >> "$CALL_LOG"
if [[ "${STUB_UNHEALTHY:-0}" == "1" ]]; then
  exit 7
fi
exit 0
""",
        )
        self._stub(
            "cp",
            """\
#!/usr/bin/env bash
echo "cp $*" >> "$CALL_LOG"
case " $* " in
*"sqlite.db "*)
  if [[ "${STUB_CP_FAIL:-0}" == "1" ]]; then
    for last; do :; done
    printf 'partial' > "$last"
    echo "cp: write failed" >&2
    exit 1
  fi
  ;;
esac
exec /bin/cp "$@"
""",
        )
        self._stub(
            "jq",
            """\
#!/usr/bin/env bash
# stdin is the (stubbed-empty) API response; emit the fake latest tag.
cat >/dev/null || true
printf '%s\\n' "${STUB_LATEST_TAG:-v3.3.0}"
""",
        )
        self._stub(
            "flock",
            """\
#!/usr/bin/env bash
if [[ "${STUB_LOCK_HELD:-0}" == "1" ]]; then
  exit 1
fi
exit 0
""",
        )

        self.updater = self.root / "bettershift-update"
        self.updater.write_text(extract_updater(), encoding="utf-8")
        self.updater.chmod(0o755)

    def _stub(self, name: str, body: str) -> None:
        path = self.bindir / name
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)

    def run_updater(
        self, *args: str, env_extra: dict | None = None
    ) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env.get('PATH', '')}"
        env["CALL_LOG"] = str(self.log)
        env["BETTERSHIFT_DIR"] = str(self.app_dir)
        # The updater defaults its lock to /var/lock (root-owned on test
        # hosts); point it into the temp dir instead.
        env["BETTERSHIFT_LOCK_FILE"] = str(self.root / "bettershift-update.lock")
        # Poll budget: production default is 60 tries x 2s; tests use 2.
        env.setdefault("BETTERSHIFT_HEALTH_TRIES", "2")
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.updater), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def calls(self) -> str:
        return self.log.read_text(encoding="utf-8")

    def test_happy_path_pins_new_tag_and_records_version(self) -> None:
        result = self.run_updater("v3.3.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("ghcr.io/pantelx/bettershift:v3.3.0", self.compose.read_text())
        self.assertEqual((self.app_dir / "VERSION").read_text().strip(), "v3.3.0")
        self.assertIn("docker pull ghcr.io/pantelx/bettershift:v3.3.0", self.calls())
        self.assertIn("systemctl restart bettershift", self.calls())
        # Database snapshot taken before the swap, service stopped first.
        backups = list((self.app_dir / "data").glob("sqlite.db.pre-update-v3.2.0-*"))
        self.assertEqual(len(backups), 1, self.calls())
        self.assertEqual(backups[0].read_bytes(), b"fake-sqlite")
        # Pull happens before the service is stopped (a slow/failed pull
        # leaves the running release untouched); the snapshot still
        # stops the service before copying and precedes the swap.
        self.assertLess(
            self.calls().index("docker pull"),
            self.calls().index("systemctl stop bettershift"),
        )
        self.assertLess(
            self.calls().index("systemctl stop bettershift"),
            self.calls().index("systemctl restart bettershift"),
        )

    def test_stop_failure_aborts_before_copy(self) -> None:
        # A failed stop must abort before the SQLite copy: no backup
        # file, compose untouched, trap restarts the old release.
        before = self.compose.read_text()
        result = self.run_updater("v3.3.0", env_extra={"STUB_STOP_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.compose.read_text(), before)
        self.assertEqual(
            list((self.app_dir / "data").glob("sqlite.db.pre-update-*")), []
        )
        self.assertIn("systemctl restart bettershift", self.calls())
        # No copy was attempted, so no snapshot may be reported retained.
        self.assertNotIn("backup retained at", result.stderr + result.stdout)

    def test_copy_failure_reports_incomplete_not_retained(self) -> None:
        # A failed snapshot copy leaves at most a partial candidate: it
        # must be reported incomplete, never as a retained backup. The
        # stop was attempted, so the trap still restarts the old release.
        before = self.compose.read_text()
        result = self.run_updater("v3.3.0", env_extra={"STUB_CP_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0)
        output = result.stderr + result.stdout
        self.assertIn("Incomplete pre-update database copy", output)
        self.assertNotIn("backup retained at", output)
        self.assertEqual(self.compose.read_text(), before)
        self.assertIn("systemctl restart bettershift", self.calls())
        partials = list((self.app_dir / "data").glob("sqlite.db.pre-update-*"))
        self.assertEqual(len(partials), 1, self.calls())

    def test_latest_resolves_via_api(self) -> None:
        result = self.run_updater("latest", env_extra={"STUB_LATEST_TAG": "v9.9.9"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("ghcr.io/pantelx/bettershift:v9.9.9", self.compose.read_text())

    def test_pull_failure_leaves_running_release_untouched(self) -> None:
        before = self.compose.read_text()
        result = self.run_updater("v3.3.0", env_extra={"STUB_PULL_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.compose.read_text(), before)
        # The pull now precedes any stop, so the running release is
        # never interrupted; with no stop attempted and no tag change,
        # the rollback trap must NOT restart it either.
        self.assertNotIn("systemctl stop bettershift", self.calls())
        self.assertNotIn("systemctl restart bettershift", self.calls())
        # No snapshot was taken and no backup file left behind.
        self.assertEqual(
            list((self.app_dir / "data").glob("sqlite.db.pre-update-*")), []
        )

    def test_unhealthy_new_release_rolls_tag_back(self) -> None:
        result = self.run_updater("v3.3.0", env_extra={"STUB_UNHEALTHY": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ghcr.io/pantelx/bettershift:v3.2.0", self.compose.read_text())
        self.assertIn("rolling back", result.stderr + result.stdout)

    def test_already_installed_is_noop(self) -> None:
        result = self.run_updater("v3.2.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("docker pull", self.calls())
        self.assertNotIn("systemctl restart", self.calls())

    def test_lock_held_refuses_run(self) -> None:
        before = self.compose.read_text()
        result = self.run_updater("v3.3.0", env_extra={"STUB_LOCK_HELD": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already running", result.stderr + result.stdout)
        self.assertEqual(self.compose.read_text(), before)

    def test_invalid_tag_rejected_before_touching_compose(self) -> None:
        before = self.compose.read_text()
        result = self.run_updater("v3.3.0;rm-rf")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.compose.read_text(), before)


if __name__ == "__main__":
    unittest.main()
