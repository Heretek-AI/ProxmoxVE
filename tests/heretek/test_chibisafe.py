#!/usr/bin/env python3
"""Regression tests for the Chibisafe installer (issue #177).

Chibisafe v7 runs upstream's single Docker image
(``ghcr.io/chibisafe/chibisafe``: website + API, SQLite) inside the
LXC, so the interesting logic is the embedded ``chibisafe-update``
helper that ``/usr/bin/update`` calls: it rewrites only the image pin
(tag + digest) in ``.env``, pulls before touching the running stack,
snapshots ``database/`` + ``uploads/`` + ``.env`` (stopped) before the
swap, polls upstream's readiness endpoint (``GET /api/ready``) on
loopback, and rolls the pin back when the new release never becomes
healthy. Migrations are applied by the image entrypoint on startup,
so -- unlike bewCloud -- there is no separate migrate step.

These tests extract that helper verbatim from
``install/chibisafe-install.sh`` and drive it with stubbed
``docker``/``curl``/``systemctl`` binaries. Covered behaviours:

* happy path: pin rewritten, pull+snapshot+ready, VERSION recorded;
* pull failure: running stack untouched (no stop, no restart);
* unhealthy new release: pin rolled back, stack restarted;
* stop failure: no snapshot taken, pin rolled back;
* already-installed tag: no pull/restart, exit 0;
* downgrade refused, invalid tag/digest refused before any change;
* concurrent run refused via the flock guard;
* explicit GHCR digest argument honoured (digest reconciliation).

Static tests additionally pin the documented installer contract:
fixed first lines, no banner, setup_docker, the three compose
adaptations (LAN-published 24424 via BIND_ADDRESS, variable image
pins, bind-mounted database/uploads), generated mode-0600 secrets
(JWT_SECRET + initial-admin password in ~/chibisafe.creds), the
HTTPS PUBLIC_ORIGIN allowlist, the 1000:1000 data ownership, the
/api/ready readiness probe, and the catalogue JSON shape (including
the E2E waiver note).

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
CT_SCRIPT = REPO_ROOT / "ct" / "chibisafe.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "chibisafe-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "chibisafe.json"

OLD_TAG = "v7.0.3"
OLD_DIGEST = "sha256:" + "a" * 64
NEW_TAG = "v7.0.4"
NEW_DIGEST = "sha256:" + "b" * 64

COMPOSE_TEMPLATE = """\
services:
  chibisafe:
    image: ${CHIBISAFE_IMAGE}:${CHIBISAFE_VERSION}@${CHIBISAFE_DIGEST}
    restart: unless-stopped
    ports:
      - '${BIND_ADDRESS:-127.0.0.1}:${PORT:-24424}:24424'
    volumes:
      - ./database:/app/database
      - ./uploads:/app/uploads
"""

# Obviously-fake fixture values: the updater only rewrites CHIBISAFE_*
# pins, so these lines just need to exist. Deliberately NOT
# secret-shaped literals (keeps secret scanners honest).
ENV_TEMPLATE = """\
PUBLIC_ORIGIN=https://files.example.com
JWT_SECRET=test-jwt-secret
INSTANCE_ADMIN_USERNAME=admin
INSTANCE_ADMIN_PASSWORD=test-admin-password
FRONTEND_TRUST_PROXY_HOPS=1
BIND_ADDRESS=0.0.0.0
PORT=24424
CHIBISAFE_IMAGE=ghcr.io/chibisafe/chibisafe
CHIBISAFE_VERSION={tag}
CHIBISAFE_DIGEST={digest}
"""


def extract_updater() -> str:
    """Return the embedded chibisafe-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(
        r"<<'CSUPDATE' >.*/chibisafe-update\n(.*?)\nCSUPDATE\n", text, re.S
    )
    if not match:
        raise AssertionError("embedded chibisafe-update heredoc not found")
    return match.group(1)


class ChibisafeStaticTests(unittest.TestCase):
    def test_ct_first_lines_fixed(self) -> None:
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
        # Adaptation 1: port published via BIND_ADDRESS (0.0.0.0 on the
        # container network), interpolating upstream's own variable.
        self.assertIn("BIND_ADDRESS=0.0.0.0", text)
        self.assertIn("'${BIND_ADDRESS:-127.0.0.1}:${PORT:-24424}:24424'", text)
        self.assertIn("PORT=24424", text)
        # Adaptation 2: variable image pins interpolated in compose.
        self.assertIn(
            "${CHIBISAFE_IMAGE}:${CHIBISAFE_VERSION}@${CHIBISAFE_DIGEST}", text
        )
        # Adaptation 3: bind mounts, not named volumes (upstream uses
        # database:/app/database and uploads:/app/uploads volumes).
        self.assertIn("- ./database:/app/database", text)
        self.assertIn("- ./uploads:/app/uploads", text)
        self.assertNotIn("\n      - database:/app/database", text)
        # Upstream compose shape preserved.
        for needle in (
            "pids_limit: 256",
            "mem_limit: 1g",
            "cpus: 2",
            "no-new-privileges:true",
            "stop_grace_period: 90s",
            "max-size: '10m'",
        ):
            self.assertIn(needle, text)

    def test_pinned_image_is_reproducible(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('CHIBISAFE_VERSION_PINNED="v7.0.3"', text)
        self.assertRegex(
            text,
            r'CHIBISAFE_DIGEST_PINNED="sha256:[0-9a-f]{64}"',
        )

    def test_generated_secrets_mode_600(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("openssl rand -hex 32", text)
        self.assertIn("openssl rand -base64 24", text)
        self.assertIn("umask 077", text)
        self.assertIn('chmod 600 "${CHIBISAFE_DIR}/.env" ~/chibisafe.creds', text)
        # An existing .env is preserved (reinstall never rotates secrets).
        self.assertIn('if [[ ! -e "${CHIBISAFE_DIR}/.env" ]]; then', text)

    def test_public_origin_allowlist(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn(
            r"CHIBISAFE_PUBLIC_ORIGIN}" + r'" =~ ^https://[A-Za-z0-9.\-]+(:[0-9]+)?$',
            text,
        )
        # Admin username allowlist (upstream: 3-24 letters/numbers/_).
        self.assertIn(r"^[A-Za-z0-9_]{3,24}$", text)

    def test_data_ownership_1000(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn(
            'chown 1000:1000 "${CHIBISAFE_DIR}/database" "${CHIBISAFE_DIR}/uploads"',
            text,
        )

    def test_readiness_probe_and_no_migrate_step(self) -> None:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("http://127.0.0.1:24424/api/ready", text)
        # v7 migrates on startup in the entrypoint; there must be no
        # separate db:migrate invocation (bewCloud has one, we don't).
        self.assertNotIn("db:migrate", text)
        self.assertNotIn("make migrate-db", text)

    def test_json_catalogue(self) -> None:
        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "chibisafe")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["interface_port"], 24424)
        self.assertEqual(data["categories"], [11])
        self.assertEqual(data["install_methods"][0]["script"], "ct/chibisafe.sh")
        self.assertEqual(
            data["install_methods"][0]["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 16, "os": "debian", "version": "13"},
        )
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])
        notes = " ".join(n["text"] for n in data.get("notes", []))
        self.assertIn("E2E waiver", notes)
        self.assertIn("PUBLIC_ORIGIN", notes)


class ChibisafeUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmpdir.cleanup)
        self.root = Path(self._tmpdir.name)
        self.app_dir = self.root / "opt" / "chibisafe"
        self.app_dir.mkdir(parents=True)
        (self.app_dir / "database").mkdir()
        (self.app_dir / "database" / "local.db").write_text(
            "sqlite-fixture\n", encoding="utf-8"
        )
        (self.app_dir / "uploads").mkdir()
        (self.app_dir / "uploads" / "hello.txt").write_text(
            "upload-fixture\n", encoding="utf-8"
        )
        self.compose = self.app_dir / "docker-compose.yml"
        self.compose.write_text(COMPOSE_TEMPLATE, encoding="utf-8")
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text(
            ENV_TEMPLATE.format(tag=OLD_TAG, digest=OLD_DIGEST),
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
    printf 'ghcr.io/chibisafe/chibisafe@%s\\n' "${STUB_IMAGE_DIGEST:-}"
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
    printf '{"tag_name":"%s"}\\n' "${STUB_LATEST_TAG:-v7.0.4}"
    exit 0
    ;;
  *"ghcr.io/token"*)
    printf '{"token":"stub-token"}\\n'
    exit 0
    ;;
  *"ghcr.io/v2/chibisafe/chibisafe/manifests"*)
    if [[ "${STUB_GHCR_UNHEALTHY:-0}" == "1" ]]; then
      exit 7
    fi
    printf 'Docker-Content-Digest: %s\\r\\n' "${STUB_GHCR_DIGEST:-sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}"
    exit 0
    ;;
  *"127.0.0.1:24424/api/ready"*)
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

        self.updater = self.root / "chibisafe-update"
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
        env["CHIBISAFE_DIR"] = str(self.app_dir)
        # The updater defaults its lock to /var/lock (root-owned on test
        # hosts); point it into the temp dir instead.
        env["CHIBISAFE_LOCK_FILE"] = str(self.root / "chibisafe-update.lock")
        # Poll budgets: production defaults are generous; tests use 2.
        env.setdefault("CHIBISAFE_HEALTH_TRIES", "2")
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
        self.assertEqual(self.env_value("CHIBISAFE_VERSION"), NEW_TAG)
        self.assertEqual(self.env_value("CHIBISAFE_DIGEST"), NEW_DIGEST)
        self.assertEqual(
            self.env_value("CHIBISAFE_IMAGE"), "ghcr.io/chibisafe/chibisafe"
        )
        self.assertIn(
            f"docker pull ghcr.io/chibisafe/chibisafe:{NEW_TAG}", self.calls()
        )
        self.assertIn("systemctl stop chibisafe", self.calls())
        self.assertIn("systemctl restart chibisafe", self.calls())
        self.assertIn("/api/ready", self.calls())
        # Snapshot retained for manual recovery, with database +
        # uploads + .env.
        snaps = self.snapshots()
        self.assertEqual(len(snaps), 1, self.calls())
        self.assertIn(f"pre-update-{OLD_TAG}-", snaps[0].name)
        self.assertTrue((snaps[0] / "database" / "local.db").is_file())
        self.assertTrue((snaps[0] / "uploads" / "hello.txt").is_file())
        self.assertTrue((snaps[0] / ".env").is_file())
        # Pull happens before the service is stopped (a slow/failed
        # pull leaves the running release untouched).
        self.assertLess(
            self.calls().index("docker pull"),
            self.calls().index("systemctl stop chibisafe"),
        )
        # VERSION recorded on success.
        self.assertEqual(
            (self.app_dir / "VERSION").read_text(encoding="utf-8").strip(), NEW_TAG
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
        self.assertEqual(self.env_value("CHIBISAFE_VERSION"), NEW_TAG)
        self.assertEqual(self.env_value("CHIBISAFE_DIGEST"), NEW_DIGEST)

    def test_pull_failure_leaves_running_stack_untouched(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_PULL_FAIL": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_file.read_text(), before)
        # Pull precedes any stop; with no stop attempted and no pin
        # change, the rollback trap must NOT restart the stack either.
        self.assertNotIn("systemctl stop chibisafe", self.calls())
        self.assertNotIn("systemctl restart chibisafe", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_unhealthy_new_release_rolls_pin_back(self) -> None:
        result = self.run_updater(
            NEW_TAG,
            NEW_DIGEST,
            env_extra={"STUB_UNHEALTHY": "1", "STUB_IMAGE_DIGEST": NEW_DIGEST},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("CHIBISAFE_VERSION"), OLD_TAG)
        self.assertEqual(self.env_value("CHIBISAFE_DIGEST"), OLD_DIGEST)
        self.assertIn("rolling back", result.stderr + result.stdout)
        # Snapshot retained for manual recovery.
        self.assertEqual(len(self.snapshots()), 1)

    def test_stop_failure_takes_no_snapshot_and_rolls_back(self) -> None:
        result = self.run_updater(
            NEW_TAG,
            NEW_DIGEST,
            env_extra={"STUB_STOP_FAIL": "1", "STUB_IMAGE_DIGEST": NEW_DIGEST},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("CHIBISAFE_VERSION"), OLD_TAG)
        # Never snapshot a live database: a failed stop aborts before
        # any copy.
        self.assertEqual(self.snapshots(), [])

    def test_already_installed_is_noop(self) -> None:
        result = self.run_updater(OLD_TAG)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("docker pull", self.calls())
        self.assertNotIn("systemctl restart", self.calls())
        self.assertEqual(self.snapshots(), [])

    def test_downgrade_refused(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("v7.0.2", NEW_DIGEST)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to downgrade", result.stderr + result.stdout)
        self.assertEqual(self.env_file.read_text(), before)
        self.assertNotIn("docker pull", self.calls())

    def test_invalid_tag_rejected_before_touching_env(self) -> None:
        before = self.env_file.read_text()
        result = self.run_updater("v7.0.4;rm-rf")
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
        self.assertEqual(self.env_value("CHIBISAFE_DIGEST"), NEW_DIGEST)


if __name__ == "__main__":
    unittest.main()
