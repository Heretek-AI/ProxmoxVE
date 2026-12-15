#!/usr/bin/env python3
"""Regression tests for the bewCloud installer (issue #148).

bewCloud runs upstream's Docker Compose stack (website + PostgreSQL +
Radicale) inside the LXC, so the interesting logic is the embedded
``bewcloud-update`` helper that ``/usr/bin/update`` calls: it rewrites
only the bewcloud image pin (tag + digest) in ``.env``, pulls before
touching the running stack, snapshots the PostgreSQL volume (stopped)
plus ``.env``/``bewcloud.config.ts`` before the swap, health-polls the
app on loopback, runs upstream's ``make migrate-db`` migration, and
rolls the pin back when the new release never becomes healthy.

These tests extract that helper verbatim from
``install/bewcloud-install.sh`` and drive it with stubbed
``docker``/``curl``/``systemctl`` binaries. Covered behaviours:

* happy path: pin rewritten, pull+snapshot+migrate, VERSION recorded;
* pull failure: running stack untouched (no stop, no restart);
* unhealthy new release: pin rolled back, stack restarted;
* migration failure after health: pin rolled back;
* already-installed tag: no pull/restart, exit 0;
* downgrade refused, invalid tag/digest refused before any change;
* concurrent run refused via the flock guard;
* explicit GHCR digest argument honoured (digest reconciliation).

Static tests additionally pin the documented installer contract:
fixed first lines, no banner, setup_docker, the three compose
adaptations (LAN-published 8000, variable image pins, interpolated
PostgreSQL password), generated mode-0600 secrets (never the upstream
"fake" sample values), the embedded upstream Radicale config header,
first-run database migration, the 1993 data-files ownership, and the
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
CT_SCRIPT = REPO_ROOT / "ct" / "bewcloud.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "bewcloud-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "bewcloud.json"

OLD_TAG = "v4.26.0"
OLD_DIGEST = "sha256:" + "a" * 64
NEW_TAG = "v4.27.0"
NEW_DIGEST = "sha256:" + "b" * 64

COMPOSE_TEMPLATE = """\
services:
  website:
    image: ${BEWCLOUD_IMAGE}:${BEWCLOUD_VERSION}@${BEWCLOUD_DIGEST}
    restart: always
    ports:
      - 8000:8000
    env_file:
      - path: .env
        required: true
    volumes:
      - ./data-files:/app/data-files
      - ./bewcloud.config.ts:/app/bewcloud.config.ts
  postgresql:
    image: ${POSTGRES_IMAGE}@${POSTGRES_DIGEST}
    environment:
      - POSTGRES_USER=postgres
      - POSTGRES_PASSWORD=${POSTGRESQL_PASSWORD}
      - POSTGRES_DB=bewcloud
    restart: always
    volumes:
      - bewcloud-db:/var/lib/postgresql/18/docker
    mem_limit: '256m'
  radicale:
    image: ${RADICALE_IMAGE}@${RADICALE_DIGEST}
    restart: always
    volumes:
      - ./data-radicale:/data
      - ./radicale-config:/config:ro
    mem_limit: '256m'

volumes:
  bewcloud-db:
    driver: local
"""

# Obviously-fake fixture values: the updater only rewrites BEWCLOUD_*
# pins, so these lines just need to exist. Deliberately NOT
# secret-shaped literals (keeps secret scanners honest).
ENV_TEMPLATE = """\
PORT=8000
POSTGRESQL_HOST=postgresql
POSTGRESQL_USER=postgres
POSTGRESQL_PASSWORD=test-postgres-password
POSTGRESQL_DBNAME=bewcloud
POSTGRESQL_PORT=5432
POSTGRESQL_CAFILE=""
JWT_SECRET=test-jwt-secret
PASSWORD_SALT=test-password-salt
MFA_KEY=test-mfa-key
MFA_SALT=test-mfa-salt
BEWCLOUD_IMAGE=ghcr.io/bewcloud/bewcloud
BEWCLOUD_VERSION={tag}
BEWCLOUD_DIGEST={digest}
POSTGRES_IMAGE=postgres:18.6
POSTGRES_DIGEST=sha256:{pg_digest}
RADICALE_IMAGE=tomsquest/docker-radicale:3.7.8.0
RADICALE_DIGEST=sha256:{rad_digest}
"""


def extract_updater() -> str:
    """Return the embedded bewcloud-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(r"<<'BUPDATE' >.*/bewcloud-update\n(.*?)\nBUPDATE\n", text, re.S)
    if not match:
        raise AssertionError("embedded bewcloud-update heredoc not found")
    return match.group(1)


class BewCloudStaticTests(unittest.TestCase):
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

    def test_compose_adaptations_documented_and_applied(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        # Adaptation 1: LAN-published website port (never loopback-only).
        self.assertIn("- 8000:8000", text)
        self.assertNotIn("127.0.0.1:8000:8000", text)
        # Adaptation 2: variable image pins interpolated in compose.
        self.assertIn("${BEWCLOUD_IMAGE}:${BEWCLOUD_VERSION}@${BEWCLOUD_DIGEST}", text)
        self.assertIn("${POSTGRES_IMAGE}@${POSTGRES_DIGEST}", text)
        self.assertIn("${RADICALE_IMAGE}@${RADICALE_DIGEST}", text)
        # Adaptation 3: PostgreSQL password interpolated, never "fake".
        self.assertIn("POSTGRES_PASSWORD=${POSTGRESQL_PASSWORD}", text)
        self.assertNotIn("POSTGRES_PASSWORD=fake", text)
        self.assertNotIn('JWT_SECRET="fake"', text)
        self.assertNotIn('PASSWORD_SALT="fake"', text)
        # Upstream compose shape preserved.
        for needle in (
            "mem_limit: '256m'",
            "bewcloud-db:/var/lib/postgresql/18/docker",
            "no-new-privileges:true",
            "./data-radicale:/data",
            "./radicale-config:/config:ro",
            "./bewcloud.config.ts:/app/bewcloud.config.ts",
        ):
            self.assertIn(needle, text)

    def test_generated_secrets_mode_600(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("openssl rand -hex 32", text)
        self.assertIn("umask 077", text)
        self.assertIn('chmod 600 "${BEWCLOUD_DIR}/.env"', text)
        # An existing .env is preserved (reinstall never rotates secrets).
        self.assertIn('if [[ ! -e "${BEWCLOUD_DIR}/.env" ]]; then', text)

    def test_data_files_ownership_1993(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('chown 1993:1993 "${BEWCLOUD_DIR}/data-files"', text)

    def test_first_run_migration_and_health(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("make migrate-db", text)
        self.assertIn("http://127.0.0.1:8000/", text)

    def test_embedded_radicale_config_is_upstream(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("# Config file for Radicale - A simple calendar server", text)
        self.assertIn("type = http_x_remote_user", text)
        self.assertIn("filesystem_folder = /data/collections", text)

    def test_json_catalogue(self) -> None:
        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "bewcloud")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["interface_port"], 8000)
        self.assertEqual(data["install_methods"][0]["script"], "ct/bewcloud.sh")
        self.assertEqual(
            data["install_methods"][0]["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 16, "os": "Debian", "version": "13"},
        )
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])


class BewCloudUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmpdir.cleanup)
        self.root = Path(self._tmpdir.name)
        self.app_dir = self.root / "opt" / "bewcloud"
        self.app_dir.mkdir(parents=True)
        self.compose = self.app_dir / "docker-compose.yml"
        self.compose.write_text(COMPOSE_TEMPLATE, encoding="utf-8")
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text(
            ENV_TEMPLATE.format(
                tag=OLD_TAG,
                digest=OLD_DIGEST,
                pg_digest="c" * 64,
                rad_digest="d" * 64,
            ),
            encoding="utf-8",
        )
        (self.app_dir / "bewcloud.config.ts").write_text(
            "export default {};\n", encoding="utf-8"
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
args=" $* "
case "$args" in
  *" pull "*)
    if [[ "${STUB_PULL_FAIL:-0}" == "1" ]]; then
      echo "pull access denied" >&2
      exit 1
    fi
    exit 0
    ;;
  *" image inspect "*)
    printf 'ghcr.io/bewcloud/bewcloud@%s\\n' "${STUB_IMAGE_DIGEST:-}"
    exit 0
    ;;
  *" pg_dumpall "*)
    printf -- '-- bewCloud test dump\\n'
    exit 0
    ;;
  *" pg_isready "*)
    exit 0
    ;;
  *" run --rm website "*)
    if [[ "${STUB_MIGRATE_FAIL:-0}" == "1" ]]; then
      echo "migration failed" >&2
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
  *"api.github.com"*)
    printf '{"tag_name":"%s"}\\n' "${STUB_LATEST_TAG:-v4.27.0}"
    exit 0
    ;;
  *"ghcr.io/token"*)
    printf '{"token":"stub-token"}\\n'
    exit 0
    ;;
  *"ghcr.io/v2/bewcloud/bewcloud/manifests"*)
    if [[ "${STUB_GHCR_UNHEALTHY:-0}" == "1" ]]; then
      exit 7
    fi
    printf 'Docker-Content-Digest: %s\\r\\n' "${STUB_GHCR_DIGEST:-sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}"
    exit 0
    ;;
  *"127.0.0.1:8000"*)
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

        self.updater = self.root / "bewcloud-update"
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
        env["BEWCLOUD_DIR"] = str(self.app_dir)
        # The updater defaults its lock to /var/lock (root-owned on test
        # hosts); point it into the temp dir instead.
        env["BEWCLOUD_LOCK_FILE"] = str(self.root / "bewcloud-update.lock")
        # Poll budgets: production defaults are generous; tests use 2.
        env.setdefault("BEWCLOUD_HEALTH_TRIES", "2")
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
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_IMAGE_DIGEST": NEW_DIGEST}
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.env_value("BEWCLOUD_VERSION"), NEW_TAG)
        self.assertEqual(self.env_value("BEWCLOUD_DIGEST"), NEW_DIGEST)
        self.assertEqual(self.env_value("BEWCLOUD_IMAGE"), "ghcr.io/bewcloud/bewcloud")
        self.assertIn(f"docker pull ghcr.io/bewcloud/bewcloud:{NEW_TAG}", self.calls())
        self.assertIn("systemctl stop bewcloud", self.calls())
        self.assertIn("systemctl restart bewcloud", self.calls())
        self.assertIn("pg_dumpall", self.calls())
        self.assertIn("make migrate-db", self.calls())
        # Snapshot retained for manual recovery, with dump + .env + config.
        snaps = self.snapshots()
        self.assertEqual(len(snaps), 1, self.calls())
        self.assertIn(f"pre-update-{OLD_TAG}-", snaps[0].name)
        self.assertTrue((snaps[0] / "bewcloud-db.sql").is_file())
        self.assertTrue((snaps[0] / ".env").is_file())
        self.assertTrue((snaps[0] / "bewcloud.config.ts").is_file())
        # Pull happens before the service is stopped (a slow/failed pull
        # leaves the running release untouched).
        self.assertLess(
            self.calls().index("docker pull"),
            self.calls().index("systemctl stop bewcloud"),
        )

    def test_latest_resolves_tag_and_digest_via_ghcr(self) -> None:
        result = self.run_updater(
            "latest",
            env_extra={
                "STUB_LATEST_TAG": NEW_TAG,
                "STUB_GHCR_DIGEST": NEW_DIGEST,
                "STUB_IMAGE_DIGEST": NEW_DIGEST,
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.env_value("BEWCLOUD_VERSION"), NEW_TAG)
        self.assertEqual(self.env_value("BEWCLOUD_DIGEST"), NEW_DIGEST)

    def test_pull_failure_leaves_running_stack_untouched(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_PULL_FAIL": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        # Pull precedes any stop; with no stop attempted and no pin
        # change, the rollback trap must NOT restart the stack either.
        self.assertNotIn("systemctl stop bewcloud", self.calls())
        self.assertNotIn("systemctl restart bewcloud", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_unhealthy_new_release_rolls_pin_back(self) -> None:
        result = self.run_updater(
            NEW_TAG,
            NEW_DIGEST,
            env_extra={"STUB_UNHEALTHY": "1", "STUB_IMAGE_DIGEST": NEW_DIGEST},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("BEWCLOUD_VERSION"), OLD_TAG)
        self.assertEqual(self.env_value("BEWCLOUD_DIGEST"), OLD_DIGEST)
        self.assertIn("rolling back", result.stderr + result.stdout)
        # Snapshot retained for manual recovery.
        self.assertEqual(len(self.snapshots()), 1)

    def test_migration_failure_rolls_pin_back(self) -> None:
        result = self.run_updater(
            NEW_TAG,
            NEW_DIGEST,
            env_extra={"STUB_MIGRATE_FAIL": "1", "STUB_IMAGE_DIGEST": NEW_DIGEST},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("BEWCLOUD_VERSION"), OLD_TAG)
        self.assertEqual(self.env_value("BEWCLOUD_DIGEST"), OLD_DIGEST)
        self.assertIn("rolling back", result.stderr + result.stdout)

    def test_already_installed_is_noop(self) -> None:
        result = self.run_updater(OLD_TAG)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("docker pull", self.calls())
        self.assertNotIn("systemctl restart", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_downgrade_refused(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("v4.25.0", NEW_DIGEST)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to downgrade", result.stderr + result.stdout)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker pull", self.calls())

    def test_invalid_tag_rejected_before_touching_env(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("v4.27.0;rm-rf")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker pull", self.calls())

    def test_invalid_digest_rejected_before_touching_env(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater(NEW_TAG, "sha256:not-hex")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker pull", self.calls())

    def test_lock_held_refuses_run(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_LOCK_HELD": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already running", result.stderr + result.stdout)
        self.assertEqual(self.env_file.read_text(), before)

    def test_explicit_digest_corrected_by_pulled_index_digest(self) -> None:
        # `docker manifest inspect` (explicit-tag path) yields a
        # single-arch child digest; after the pull the updater records
        # the pulled multi-arch index digest instead.
        child_digest = "sha256:" + "e" * 64
        result = self.run_updater(
            NEW_TAG,
            child_digest,
            env_extra={"STUB_IMAGE_DIGEST": NEW_DIGEST},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.env_value("BEWCLOUD_DIGEST"), NEW_DIGEST)


if __name__ == "__main__":
    unittest.main()
