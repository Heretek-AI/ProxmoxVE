#!/usr/bin/env python3
"""Regression tests for the SafeLine installer (issue #144).

SafeLine runs upstream's official seven-container Docker Compose stack
inside a privileged LXC (tengine uses host networking), so the
interesting logic is the embedded ``safeline-update`` helper that
``/usr/bin/update`` calls: it rewrites only IMAGE_TAG in .env, pulls
before restarting anything, polls the management API health endpoint,
and rolls the tag back when the new release never becomes healthy.

These tests extract that helper verbatim from
``install/safeline-install.sh`` and drive it with stubbed
``docker``/``curl``/``systemctl`` binaries. Covered behaviours:

* happy path: IMAGE_TAG rewritten, password untouched, VERSION
  recorded, pull before restart;
* failed pull: IMAGE_TAG restored, running stack never restarted;
* unhealthy new release: tag rolled back, service restarted;
* already-installed tag: no pull/restart, exit 0;
* concurrent run refused via the flock guard;
* invalid tag rejected before .env is touched.

The privileged LXC default and the host-network tengine are asserted
statically: upstream assumes a root-owned Docker host, and this script
must say so instead of faking unprivileged support.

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
CT_SCRIPT = REPO_ROOT / "ct" / "safeline.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "safeline-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "safeline.json"

ENV_TEMPLATE = """\
SAFELINE_DIR=/opt/safeline
IMAGE_PREFIX=chaitin
REGION=-g
ARCH_SUFFIX=
RELEASE=
IMAGE_TAG={tag}
MGT_PORT=9443
POSTGRES_PASSWORD=deadbeefcafe
SUBNET_PREFIX=172.22.222
"""


def extract_updater() -> str:
    """Return the embedded safeline-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(
        r"<<'SLUPDATE' >.*/safeline-update\n(.*?)\nSLUPDATE\n", text, re.S
    )
    if not match:
        raise AssertionError("embedded safeline-update heredoc not found")
    return match.group(1)


class SafeLineStaticTests(unittest.TestCase):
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

    def test_no_remote_installer_pipe(self) -> None:
        # Deployment must use the embedded upstream compose file and
        # pinned registry images — never upstream's curl|bash manager.
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            text = path.read_text(encoding="utf-8")
            self.assertNotIn("| bash", text)
            self.assertNotIn("manager.sh", text)
            self.assertNotIn("get.docker.com", text)

    def test_privileged_default_is_explicit(self) -> None:
        self.assertIn(
            'var_unprivileged="${var_unprivileged:-0}"',
            CT_SCRIPT.read_text(encoding="utf-8"),
        )

    def test_setup_docker_used(self) -> None:
        self.assertIn("setup_docker", INSTALL_SCRIPT.read_text(encoding="utf-8"))

    def test_embedded_compose_uses_host_network_tengine(self) -> None:
        self.assertIn("network_mode: host", INSTALL_SCRIPT.read_text(encoding="utf-8"))

    def test_json_catalogue(self) -> None:
        import json

        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "safeline")
        self.assertEqual(data["type"], "ct")
        self.assertTrue(data["privileged"])
        self.assertEqual(data["interface_port"], 9443)
        self.assertEqual(data["install_methods"][0]["script"], "ct/safeline.sh")
        self.assertEqual(data["install_methods"][0]["resources"]["ram"], 4096)


class SafeLineUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.app_dir = self.root / "opt" / "safeline"
        self.app_dir.mkdir(parents=True)
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text(ENV_TEMPLATE.format(tag="9.4.6"), encoding="utf-8")
        self.compose = self.app_dir / "compose.yaml"
        self.compose.write_text("services: {}\n", encoding="utf-8")

        self.bindir = self.root / "bin"
        self.bindir.mkdir()
        self.log = self.root / "calls.log"
        self.log.write_text("", encoding="utf-8")

        self._stub(
            "docker",
            """\
#!/usr/bin/env bash
echo "docker $*" >> "$CALL_LOG"
case " $* " in
*" pull"*)
  if [[ "${STUB_PULL_FAIL:-0}" == "1" ]]; then
    echo "pull access denied" >&2
    exit 1
  fi
  ;;
esac
exit 0
""",
        )
        self._stub(
            "systemctl",
            """\
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALL_LOG"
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
            "flock",
            """\
#!/usr/bin/env bash
if [[ "${STUB_LOCK_HELD:-0}" == "1" ]]; then
  exit 1
fi
exit 0
""",
        )

        self.updater = self.root / "safeline-update"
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
        env["SAFELINE_DIR"] = str(self.app_dir)
        # The updater defaults its lock to /var/lock (root-owned on test
        # hosts); point it into the temp dir instead.
        env["SAFELINE_LOCK_FILE"] = str(self.root / "safeline-update.lock")
        # Poll budget: production default is 90 tries x 2s; tests use 2.
        env.setdefault("SAFELINE_HEALTH_TRIES", "2")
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
        result = self.run_updater("9.4.7")
        self.assertEqual(result.returncode, 0, result.stderr)
        env_text = self.env_file.read_text()
        self.assertIn("IMAGE_TAG=9.4.7", env_text)
        # Only IMAGE_TAG is rewritten: the database password and the
        # rest of the operator config survive the update untouched.
        self.assertIn("POSTGRES_PASSWORD=deadbeefcafe", env_text)
        self.assertIn("MGT_PORT=9443", env_text)
        self.assertEqual((self.app_dir / "VERSION").read_text().strip(), "9.4.7")
        # Pull happens before the service is restarted (a slow/failed
        # pull leaves the running release untouched).
        self.assertLess(
            self.calls().index(" pull"),
            self.calls().index("systemctl restart safeline"),
        )
        # Health is polled on the operator's MGT_PORT.
        self.assertIn("https://127.0.0.1:9443/api/open/health", self.calls())

    def test_latest_tag_is_accepted(self) -> None:
        result = self.run_updater("latest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("IMAGE_TAG=latest", self.env_file.read_text())

    def test_pull_failure_restores_tag_without_restart(self) -> None:
        result = self.run_updater("9.4.7", env_extra={"STUB_PULL_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("IMAGE_TAG=9.4.6", self.env_file.read_text())
        self.assertIn("rolling back", result.stderr + result.stdout)
        # The pull failed before any restart attempt, so the running
        # stack is never interrupted.
        self.assertNotIn("systemctl restart", self.calls())

    def test_unhealthy_new_release_rolls_tag_back(self) -> None:
        result = self.run_updater("9.4.7", env_extra={"STUB_UNHEALTHY": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("IMAGE_TAG=9.4.6", self.env_file.read_text())
        self.assertIn("rolling back", result.stderr + result.stdout)
        self.assertIn("systemctl restart safeline", self.calls())

    def test_already_installed_is_noop(self) -> None:
        result = self.run_updater("9.4.6")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("docker", self.calls())
        self.assertNotIn("systemctl restart", self.calls())

    def test_lock_held_refuses_run(self) -> None:
        result = self.run_updater("9.4.7", env_extra={"STUB_LOCK_HELD": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already running", result.stderr + result.stdout)
        self.assertIn("IMAGE_TAG=9.4.6", self.env_file.read_text())

    def test_invalid_tag_rejected_before_touching_env(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("9.4.7;rm-rf")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker", self.calls())


if __name__ == "__main__":
    unittest.main()
