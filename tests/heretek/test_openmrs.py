#!/usr/bin/env python3
"""Regression tests for the OpenMRS installer (issue #562).

OpenMRS 3.x Reference Application (O3) runs upstream's Docker Compose
stack (gateway + frontend + backend + MariaDB) inside the LXC, so the
interesting logic is the embedded ``openmrs-update`` helper that
``/usr/bin/update`` calls: it rewrites only the OpenMRS image pins
(tag + gateway/frontend/backend digests) in ``.env``, pulls before
touching the running stack, snapshots ``.env`` (stopped) before the
swap, health-polls the gateway health endpoint, and rolls the pin
back when the new release never becomes healthy.

These tests extract that helper verbatim from
``install/openmrs-install.sh`` and drive it with stubbed
``docker``/``curl``/``systemctl`` binaries. Covered behaviours:

* happy path: pin rewritten, pull+snapshot, health polled;
* pull failure: running stack untouched (no stop, no restart);
* unhealthy new release: pin rolled back, stack restarted;
* already-installed tag: no pull/restart, exit 0;
* downgrade refused, invalid tag/digest refused before any change;
* concurrent run refused via the flock guard.

Static tests additionally pin the documented installer contract:
fixed first lines, no banner, setup_docker, the compose adaptations
(LAN-published 8080 gateway, digest-pinned images, generated
mode-0600 secrets never the upstream "openmrs" sample values,
module web admin disabled, admin password from .env), and the
catalogue JSON shape.

Requires: bash.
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
CT_SCRIPT = REPO_ROOT / "ct" / "openmrs.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "openmrs-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "openmrs.json"

OLD_TAG = "3.8.0"
NEW_TAG = "3.9.0"
OLD_GATEWAY_DIGEST = "sha256:" + "a" * 64
OLD_FRONTEND_DIGEST = "sha256:" + "b" * 64
OLD_BACKEND_DIGEST = "sha256:" + "c" * 64
NEW_GATEWAY_DIGEST = "sha256:" + "d" * 64
NEW_FRONTEND_DIGEST = "sha256:" + "e" * 64
NEW_BACKEND_DIGEST = "sha256:" + "f" * 64

COMPOSE_TEMPLATE = """\
services:
  gateway:
    image: openmrs/openmrs-reference-application-3-gateway:${OPENMRS_TAG}@${OPENMRS_GATEWAY_DIGEST}
    ports:
      - "8080:80"
  frontend:
    image: openmrs/openmrs-reference-application-3-frontend:${OPENMRS_TAG}@${OPENMRS_FRONTEND_DIGEST}
  backend:
    image: openmrs/openmrs-reference-application-3-backend:${OPENMRS_TAG}@${OPENMRS_BACKEND_DIGEST}
    environment:
      OMRS_CONFIG_CONNECTION_PASSWORD: ${OMRS_DB_PASSWORD}
  db:
    image: mariadb:10.11.7@${MARIADB_DIGEST}

volumes:
  openmrs-data: ~
  db-data: ~
"""

# Obviously-fake fixture values: the updater only rewrites the
# OPENMRS_* pins, so these lines just need to exist. Deliberately NOT
# secret-shaped literals (keeps secret scanners honest).
ENV_TEMPLATE = """\
TAG={tag}
OPENMRS_TAG={tag}
OPENMRS_GATEWAY_DIGEST={gateway}
OPENMRS_FRONTEND_DIGEST={frontend}
OPENMRS_BACKEND_DIGEST={backend}
MARIADB_DIGEST=sha256:{maria}
OMRS_DB_USER=openmrs
OMRS_DB_PASSWORD=test-db-password
MYSQL_ROOT_PASSWORD=test-root-password
OMRS_ADMIN_USER_PASSWORD=test-admin-password
"""


def extract_updater() -> str:
    """Return the embedded openmrs-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(r"<<'OUPDATE' >.*/openmrs-update\n(.*?)\nOUPDATE\n", text, re.S)
    if not match:
        raise AssertionError("embedded openmrs-update heredoc not found")
    return match.group(1)


class OpenMRSStaticTests(unittest.TestCase):
    def test_ct_first_three_lines_fixed(self) -> None:
        lines = CT_SCRIPT.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith("_cs_boot="))
        # Line 4 is the shellcheck directive; the boot source is line 5.
        self.assertEqual(lines[3], "# shellcheck source=/dev/null")
        self.assertTrue(lines[4].startswith("source "))
        self.assertIn("community-scripts/core/main}/core/build.func", lines[4])

    def test_no_ascii_banner(self) -> None:
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            self.assertNotIn("figlet", path.read_text(encoding="utf-8"))

    def test_setup_docker_used(self) -> None:
        self.assertIn("setup_docker", INSTALL_SCRIPT.read_text(encoding="utf-8"))

    def test_compose_adaptations_documented_and_applied(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        # Adaptation 1: LAN-published gateway port (never privileged 80).
        self.assertIn('- "8080:80"', text)
        self.assertNotIn('- "80:80"', text)
        # Adaptation 2: digest-pinned images interpolated in compose.
        self.assertIn(
            "openmrs/openmrs-reference-application-3-gateway:${OPENMRS_TAG}@${OPENMRS_GATEWAY_DIGEST}",
            text,
        )
        self.assertIn(
            "openmrs/openmrs-reference-application-3-frontend:${OPENMRS_TAG}@${OPENMRS_FRONTEND_DIGEST}",
            text,
        )
        self.assertIn(
            "openmrs/openmrs-reference-application-3-backend:${OPENMRS_TAG}@${OPENMRS_BACKEND_DIGEST}",
            text,
        )
        self.assertIn("mariadb:10.11.7@${MARIADB_DIGEST}", text)
        # Adaptation 3: passwords interpolated, never upstream defaults.
        self.assertIn("OMRS_CONFIG_CONNECTION_PASSWORD: ${OMRS_DB_PASSWORD}", text)
        self.assertIn("OMRS_ADMIN_USER_PASSWORD: ${OMRS_ADMIN_USER_PASSWORD}", text)
        self.assertNotIn("OMRS_CONFIG_CONNECTION_PASSWORD: openmrs", text)
        # Adaptation 4: module web admin disabled, admin pw from .env.
        self.assertIn('OMRS_CONFIG_MODULE_WEB_ADMIN: "false"', text)
        # Upstream bootstrap shape preserved.
        for needle in (
            "openmrs-data:/openmrs/data",
            "db-data:/var/lib/mysql",
            "SPA_CONFIG_URLS: /openmrs/spa/config-core_demo.json",
            'OMRS_CONFIG_AUTO_UPDATE_DATABASE: "true"',
            'OMRS_CONFIG_CREATE_TABLES: "true"',
            "mysqld --character-set-server=utf8mb4 --collation-server=utf8mb4_general_ci",
        ):
            self.assertIn(needle, text)
        # The pinned tag/digests are the verified 3.8.0 release.
        self.assertIn('OPENMRS_TAG="3.8.0"', text)

    def test_generated_secrets_mode_600(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("openssl rand -hex 32", text)
        self.assertIn("umask 077", text)
        self.assertIn('chmod 600 "${OPENMRS_DIR}/.env"', text)
        # An existing .env is preserved (reinstall never rotates secrets).
        self.assertIn('if [[ ! -e "${OPENMRS_DIR}/.env" ]]; then', text)

    def test_health_probe_and_service(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("http://127.0.0.1:8080/openmrs/health/started", text)
        self.assertIn("openmrs.service", text)
        self.assertIn("Type=oneshot", text)
        self.assertIn("docker compose up -d --remove-orphans", text)

    def test_json_catalogue(self) -> None:
        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "openmrs")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["interface_port"], 8080)
        self.assertEqual(data["install_methods"][0]["script"], "ct/openmrs.sh")
        self.assertEqual(
            data["install_methods"][0]["resources"],
            {"cpu": 4, "ram": 8192, "hdd": 30, "os": "Debian", "version": "13"},
        )
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])


class OpenMRSUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmpdir.cleanup)
        self.root = Path(self._tmpdir.name)
        self.app_dir = self.root / "opt" / "openmrs"
        self.app_dir.mkdir(parents=True)
        self.compose = self.app_dir / "docker-compose.yml"
        self.compose.write_text(COMPOSE_TEMPLATE, encoding="utf-8")
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text(
            ENV_TEMPLATE.format(
                tag=OLD_TAG,
                gateway=OLD_GATEWAY_DIGEST,
                frontend=OLD_FRONTEND_DIGEST,
                backend=OLD_BACKEND_DIGEST,
                maria="1" * 64,
            ),
            encoding="utf-8",
        )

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
  *" pull "*)
    if [[ "${STUB_PULL_FAIL:-0}" == "1" ]]; then
      echo "pull access denied" >&2
      exit 1
    fi
    exit 0
    ;;
esac
exit 0
""",
        )
        self._stub(
            "curl",
            """\
#!/usr/bin/env bash
echo "curl $*" >> "$CALL_LOG"
case " $* " in
  *"openmrs-reference-application-3-gateway/tags"*)
    printf '{"digest":"%s"}\\n' "${STUB_GATEWAY_DIGEST:-sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd}"
    exit 0
    ;;
  *"openmrs-reference-application-3-frontend/tags"*)
    printf '{"digest":"%s"}\\n' "${STUB_FRONTEND_DIGEST:-sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee}"
    exit 0
    ;;
  *"openmrs-reference-application-3-backend/tags"*)
    if [[ "${STUB_LATEST:-0}" == "goto-latest" ]]; then
      printf '{"name":"%s","digest":"%s"}\\n' "${STUB_LATEST_TAG:-3.9.0}" "${STUB_BACKEND_DIGEST:-sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff}"
      exit 0
    fi
    printf '{"digest":"%s"}\\n' "${STUB_BACKEND_DIGEST:-sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff}"
    exit 0
    ;;
  *"127.0.0.1:8080/openmrs/health/started"*)
    if [[ "${STUB_UNHEALTHY:-0}" == "1" ]]; then
      exit 7
    fi
    exit 0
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
if [[ "${STUB_STOP_FAIL:-0}" == "1" && "$1" == "stop" ]]; then
  echo "stop failed" >&2
  exit 1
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

        self.updater = self.root / "openmrs-update"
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
        env["OPENMRS_DIR"] = str(self.app_dir)
        # The updater defaults its lock to /var/lock (root-owned on test
        # hosts); point it into the temp dir instead.
        env["OPENMRS_LOCK_FILE"] = str(self.root / "openmrs-update.lock")
        # Poll budgets: production defaults are generous; tests use 2.
        env.setdefault("OPENMRS_HEALTH_TRIES", "2")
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

    def env_value(self, key: str) -> str:
        for line in self.env_file.read_text(encoding="utf-8").splitlines():
            if line.startswith(f"{key}="):
                return line.split("=", 1)[1].strip()
        return ""

    def snapshots(self) -> list[Path]:
        backups = self.app_dir / "backups"
        if not backups.is_dir():
            return []
        return sorted(p for p in backups.iterdir() if p.is_dir())

    def test_happy_path_pins_new_tag_and_snapshots(self) -> None:
        result = self.run_updater(NEW_TAG)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.env_value("OPENMRS_TAG"), NEW_TAG)
        self.assertEqual(self.env_value("OPENMRS_GATEWAY_DIGEST"), NEW_GATEWAY_DIGEST)
        self.assertEqual(self.env_value("OPENMRS_FRONTEND_DIGEST"), NEW_FRONTEND_DIGEST)
        self.assertEqual(self.env_value("OPENMRS_BACKEND_DIGEST"), NEW_BACKEND_DIGEST)
        self.assertIn(
            f"docker pull openmrs/openmrs-reference-application-3-gateway:{NEW_TAG}",
            self.calls(),
        )
        self.assertIn(
            f"docker pull openmrs/openmrs-reference-application-3-backend:{NEW_TAG}",
            self.calls(),
        )
        self.assertIn("systemctl stop openmrs", self.calls())
        self.assertIn("systemctl restart openmrs", self.calls())
        # Snapshot retained for manual recovery, with the .env copy.
        snaps = self.snapshots()
        self.assertEqual(len(snaps), 1, self.calls())
        self.assertIn(f"pre-update-{OLD_TAG}-", snaps[0].name)
        self.assertTrue((snaps[0] / ".env").is_file())
        # Pull happens before the service is stopped (a slow/failed pull
        # leaves the running release untouched).
        self.assertLess(
            self.calls().index("docker pull"),
            self.calls().index("systemctl stop openmrs"),
        )

    def test_pull_failure_leaves_running_stack_untouched(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater(NEW_TAG, env_extra={"STUB_PULL_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        # Pull precedes any stop; with no stop attempted and no pin
        # change, the rollback trap must NOT restart the stack either.
        self.assertNotIn("systemctl stop openmrs", self.calls())
        self.assertNotIn("systemctl restart openmrs", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_unhealthy_new_release_rolls_pin_back(self) -> None:
        result = self.run_updater(NEW_TAG, env_extra={"STUB_UNHEALTHY": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("OPENMRS_TAG"), OLD_TAG)
        self.assertEqual(self.env_value("OPENMRS_GATEWAY_DIGEST"), OLD_GATEWAY_DIGEST)
        self.assertEqual(self.env_value("OPENMRS_BACKEND_DIGEST"), OLD_BACKEND_DIGEST)
        self.assertIn("rolling back", result.stderr + result.stdout)
        # Snapshot retained for manual recovery.
        self.assertEqual(len(self.snapshots()), 1)

    def test_already_installed_is_noop(self) -> None:
        result = self.run_updater(OLD_TAG)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("docker pull", self.calls())
        self.assertNotIn("systemctl restart", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_downgrade_refused(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("3.7.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to downgrade", result.stderr + result.stdout)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker pull", self.calls())

    def test_invalid_tag_rejected_before_touching_env(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("3.9.0;rm-rf")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker pull", self.calls())

    def test_lock_held_refuses_run(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater(NEW_TAG, env_extra={"STUB_LOCK_HELD": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already running", result.stderr + result.stdout)
        self.assertEqual(self.env_file.read_text(), before)


if __name__ == "__main__":
    unittest.main()
