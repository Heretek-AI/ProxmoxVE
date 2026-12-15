#!/usr/bin/env python3
"""Regression tests for the Urlaubsverwaltung installer (issue #214).

Urlaubsverwaltung (Spring Boot) has no login of its own: upstream's
documented deployment (.examples/with-docker-compose) pairs the app
image with PostgreSQL, Mailpit and a Keycloak OIDC provider. The
installer mirrors that stack inside the LXC with pinned
tag+digest images, per-install generated secrets, a Keycloak realm
import patched to the generated OIDC client secret and the container
address, and an embedded ``urlaubsverwaltung-update`` helper that
``/usr/bin/update`` calls: it resolves the Docker Hub index digest,
pulls before touching the running stack, snapshots both PostgreSQL
databases plus .env/the realm file, rewrites only the
UV_VERSION/UV_DIGEST pins, health-polls /actuator/health and rolls
the pin back when the new release never becomes healthy.

These tests extract that helper verbatim from
``install/urlaubsverwaltung-install.sh`` and drive it with stubbed
``docker``/``curl``/``systemctl``/``flock``/``sleep`` binaries.
Covered behaviours:

* happy path (explicit tag+digest): pull before stop, snapshot taken,
  pin rewritten, ~/.urlaubsverwaltung recorded;
* latest resolution via the GitHub API + Docker Hub digest flow;
* pull failure: running stack untouched (no stop, pin unchanged);
* unhealthy new release: pin rolled back, service restarted;
* already-installed tag+digest: no pull, exit 0;
* downgrade refused, invalid tag/digest refused before any change;
* concurrent run refused via the flock guard.

Static tests additionally pin the documented installer contract:
fixed first lines, no banner, setup_docker, the compose adaptations
(bridge networking instead of host mode, LAN-published 8080/8090,
container-internal PostgreSQL/Mailpit, variable image pins,
persistent Keycloak database, realm-only import patched with the
generated secret, never upstream's demo users or example secrets),
generated mode-0600 secrets, the oneshot systemd unit, and the
catalogue JSON shape (including the E2E resource waiver).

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
CT_SCRIPT = REPO_ROOT / "ct" / "urlaubsverwaltung.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "urlaubsverwaltung-install.sh"
JSON_SCRIPT = REPO_ROOT / "frontend" / "public" / "json" / "urlaubsverwaltung.json"

PINNED_VERSION = "6.29.2"
PINNED_DIGEST = (
    "sha256:41f6445b167aa712c07c5e27612d8a50740462ff9523fd69162affbeb6aa93c7"
)
OLD_DIGEST = "sha256:" + "a" * 64
NEW_VERSION = "6.30.0"
NEW_TAG = f"urlaubsverwaltung-{NEW_VERSION}"
NEW_DIGEST = "sha256:" + "b" * 64


def extract_updater() -> str:
    """Return the embedded urlaubsverwaltung-update script body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(
        r"<<'UVUPDATE' >/usr/local/bin/urlaubsverwaltung-update\n(.*?)\nUVUPDATE\n",
        text,
        re.S,
    )
    if not match:
        raise AssertionError("embedded urlaubsverwaltung-update heredoc not found")
    return match.group(1)


def extract_compose() -> str:
    """Return the embedded docker-compose.yml body."""
    text = INSTALL_SCRIPT.read_text(encoding="utf-8")
    match = re.search(r"<<'UVCOMPOSE'\n(.*?)\nUVCOMPOSE\n", text, re.S)
    if not match:
        raise AssertionError("embedded docker-compose heredoc not found")
    return match.group(1)


class UrlaubsverwaltungStaticTests(unittest.TestCase):
    def setUp(self) -> None:
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.compose = extract_compose()

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith("_cs_boot="))
        self.assertIn("community-scripts/core/main}/core/build.func", lines[3])

    def test_no_ascii_banner(self) -> None:
        for text in (self.ct, self.install):
            self.assertNotIn("figlet", text)

    def test_setup_docker_used(self) -> None:
        self.assertIn("setup_docker", self.install)

    def test_compose_adaptations_documented_and_applied(self) -> None:
        # Bridge networking with service DNS, never upstream's host mode.
        self.assertNotIn('network_mode: "host"', self.compose)
        self.assertIn("jdbc:postgresql://postgres:5432/urlaubsverwaltung", self.compose)
        self.assertIn("SPRING_MAIL_HOST: ${SPRING_MAIL_HOST:-mailpit}", self.compose)
        # LAN-published app + Keycloak login ports only.
        self.assertIn('- "8080:8080"', self.compose)
        self.assertIn('- "8090:8090"', self.compose)
        self.assertNotIn("127.0.0.1:8080:8080", self.compose)
        self.assertNotIn("5434:5432", self.compose)
        # Variable image pins interpolated in compose.
        self.assertIn("${UV_IMAGE}:${UV_VERSION}@${UV_DIGEST}", self.compose)
        self.assertIn("${POSTGRES_IMAGE}@${POSTGRES_DIGEST}", self.compose)
        self.assertIn("${KEYCLOAK_IMAGE}@${KEYCLOAK_DIGEST}", self.compose)
        self.assertIn("${MAILPIT_IMAGE}@${MAILPIT_DIGEST}", self.compose)
        # Health-gated startup (OIDC discovery needs Keycloak first).
        self.assertIn("condition: service_healthy", self.compose)
        # Persistent Keycloak (own database), production start mode.
        self.assertIn('command: ["start", "--import-realm"]', self.compose)
        self.assertNotIn("start-dev", self.compose)
        self.assertIn(
            "KC_DB_URL: jdbc:postgresql://postgres:5432/keycloak", self.compose
        )
        self.assertIn("CREATE DATABASE keycloak OWNER keycloak;", self.install)
        # Browser-reachable issuer/redirects pinned to the container IP.
        self.assertIn(
            "http://${UV_HOST_IP}:8090/realms/urlaubsverwaltung", self.compose
        )
        self.assertIn(
            "http://${UV_HOST_IP}:8080/login/oauth2/code/{registrationId}",
            self.compose,
        )

    def test_generated_secrets_mode_600_and_never_upstream_examples(self) -> None:
        self.assertIn("umask 077", self.install)
        self.assertIn('chmod 600 "${UV_DIR}/.env"', self.install)
        self.assertGreaterEqual(self.install.count("openssl rand -hex 32"), 4)
        # An existing .env is preserved (reinstall never rotates secrets).
        self.assertIn('if [[ ! -e "${UV_DIR}/.env" ]]; then', self.install)
        # Upstream's committed example credentials are never installed.
        self.assertNotIn("OIDC_CLIENT_SECRET=urlaubsverwaltung-secret", self.install)
        self.assertNotIn("POSTGRES_PASSWORD=urlaubsverwaltung\n", self.install)
        self.assertNotIn("KC_BOOTSTRAP_ADMIN_PASSWORD=admin", self.install)

    def test_realm_import_is_realm_only_and_patched(self) -> None:
        # Only the pinned release's realm file is fetched; the demo-users
        # import (known upstream passwords) is never downloaded.
        self.assertIn(
            "raw.githubusercontent.com/urlaubsverwaltung/urlaubsverwaltung/"
            "urlaubsverwaltung-${UV_VERSION}/.examples/with-docker-compose/"
            "keycloak/import/urlaubsverwaltung-realm.json",
            self.install,
        )
        self.assertNotIn("urlaubsverwaltung-users-0.json", self.install)
        # Client secret + redirect URIs patched from generated values,
        # via a map() so the rest of the realm document is preserved
        # (a bare select() pipe would emit only the client object).
        self.assertIn(".clients |= map(", self.install)
        self.assertIn("(.secret = $secret", self.install)
        self.assertIn("http://\\($ip):8080/*", self.install)
        self.assertIn("http://localhost:8080/*", self.install)

    def test_service_unit_and_health_probe(self) -> None:
        self.assertIn("Type=oneshot", self.install)
        self.assertIn("docker compose up -d", self.install)
        self.assertIn("http://127.0.0.1:8080/actuator/health", self.install)

    def test_pinned_images(self) -> None:
        self.assertIn(f'UV_VERSION="{PINNED_VERSION}"', self.install)
        self.assertIn(f'UV_DIGEST="{PINNED_DIGEST}"', self.install)
        self.assertIn('POSTGRES_IMAGE="postgres:18.6"', self.install)
        self.assertIn(
            'KEYCLOAK_IMAGE="quay.io/keycloak/keycloak:26.8.2-4"', self.install
        )
        self.assertIn('MAILPIT_IMAGE="axllent/mailpit:v1.34.1"', self.install)

    def test_ct_resources_match_json(self) -> None:
        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        for var, key in (
            ("var_cpu", "cpu"),
            ("var_ram", "ram"),
            ("var_disk", "hdd"),
        ):
            match = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(int(match.group(1)), resources[key])
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])
        self.assertEqual(data["interface_port"], 8080)

    def test_json_catalogue_shape_and_waiver(self) -> None:
        data = json.loads(JSON_SCRIPT.read_text(encoding="utf-8"))
        self.assertEqual(data["slug"], "urlaubsverwaltung")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(
            data["install_methods"][0]["script"], "ct/urlaubsverwaltung.sh"
        )
        self.assertIn(PINNED_VERSION, data["description"])
        self.assertIn(PINNED_DIGEST, data["description"])
        self.assertEqual(data["default_credentials"]["username"], None)
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("E2E waiver", notes)
        self.assertIn("1 GB RAM / 8 GB disk", notes)
        self.assertIn("OIDC is mandatory", notes)
        self.assertIn("demo users", notes)
        self.assertIn("KEYCLOAK_ADMIN_PASSWORD", notes)


class UrlaubsverwaltungUpdaterTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmpdir.cleanup)
        self.root = Path(self._tmpdir.name)
        self.app_dir = self.root / "opt" / "urlaubsverwaltung"
        (self.app_dir / "keycloak" / "import").mkdir(parents=True)
        (self.app_dir / "docker-compose.yml").write_text(
            "services: {}\n", encoding="utf-8"
        )
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text(
            "UV_IMAGE=urlaubsverwaltung/urlaubsverwaltung\n"
            f"UV_VERSION={PINNED_VERSION}\n"
            f"UV_DIGEST={OLD_DIGEST}\n"
            "UV_HOST_IP=192.0.2.50\n"
            f"POSTGRES_PASSWORD={'d' * 64}\n",
            encoding="utf-8",
        )
        (
            self.app_dir / "keycloak" / "import" / "urlaubsverwaltung-realm.json"
        ).write_text("{}\n", encoding="utf-8")

        self.bindir = self.root / "bin"
        self.bindir.mkdir()
        self.home = self.root / "home"
        self.home.mkdir()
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
  *" pg_dump "*)
    printf -- '-- Urlaubsverwaltung test dump\\n'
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
  *"127.0.0.1:8080/actuator/health"*)
    if [[ "${STUB_UNHEALTHY:-0}" == "1" ]]; then
      exit 7
    fi
    exit 0
    ;;
  *"auth.docker.io/token"*)
    printf '{"token":"stub-token"}\\n'
    exit 0
    ;;
  *"registry-1.docker.io/v2/urlaubsverwaltung/urlaubsverwaltung/manifests"*)
    printf 'Docker-Content-Digest: %s\\r\\n' "${STUB_RESOLVED_DIGEST:-sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}"
    exit 0
    ;;
  *"api.github.com/repos/urlaubsverwaltung/urlaubsverwaltung/releases/latest"*)
    printf '{"tag_name":"%s"}\\n' "${STUB_LATEST_TAG:-urlaubsverwaltung-6.30.0}"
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
        self._stub(
            "sleep",
            """\
#!/usr/bin/env bash
exit 0
""",
        )

        self.updater = self.root / "urlaubsverwaltung-update"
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
        env["UV_DIR"] = str(self.app_dir)
        env["UV_LOCK_FILE"] = str(self.root / "urlaubsverwaltung-update.lock")
        env["HOME"] = str(self.home)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            [str(self.updater), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def calls(self) -> str:
        return self.log.read_text(encoding="utf-8")

    def env_value(self, key: str) -> str:
        for line in self.env_file.read_text(encoding="utf-8").splitlines():
            if line.startswith(f"{key}="):
                return line.split("=", 1)[1]
        return ""

    def test_happy_path_explicit_tag_and_digest(self) -> None:
        result = self.run_updater(NEW_TAG, NEW_DIGEST)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.env_value("UV_VERSION"), NEW_VERSION)
        self.assertEqual(self.env_value("UV_DIGEST"), NEW_DIGEST)
        # Pull happens before the service is stopped.
        calls = self.calls()
        self.assertIn(
            f"docker pull urlaubsverwaltung/urlaubsverwaltung:{NEW_VERSION}@{NEW_DIGEST}",
            calls,
        )
        self.assertLess(calls.index("docker pull"), calls.index("systemctl stop"))
        # Snapshot of both databases (plus .env) was taken.
        snaps = list((self.app_dir / "backups").glob(f"pre-update-{NEW_VERSION}-*/"))
        self.assertEqual(len(snaps), 1)
        self.assertTrue((snaps[0] / "urlaubsverwaltung-db.sql").is_file())
        self.assertTrue((snaps[0] / "keycloak-db.sql").is_file())
        self.assertTrue((snaps[0] / ".env").is_file())
        self.assertIn("systemctl start urlaubsverwaltung", calls)
        # Version file for core's check_for_gh_release recorded.
        recorded = (self.home / ".urlaubsverwaltung").read_text(encoding="utf-8")
        self.assertEqual(recorded.strip(), NEW_TAG)

    def test_latest_resolution_via_github_and_docker_hub(self) -> None:
        result = self.run_updater(env_extra={"STUB_RESOLVED_DIGEST": NEW_DIGEST})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.env_value("UV_VERSION"), NEW_VERSION)
        self.assertEqual(self.env_value("UV_DIGEST"), NEW_DIGEST)

    def test_already_installed_is_noop(self) -> None:
        result = self.run_updater(PINNED_VERSION, OLD_DIGEST)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already installed", result.stdout)
        self.assertNotIn("docker pull", self.calls())

    def test_downgrade_refused(self) -> None:
        result = self.run_updater("6.28.0", NEW_DIGEST)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing downgrade", result.stderr)
        self.assertEqual(self.env_value("UV_VERSION"), PINNED_VERSION)
        self.assertNotIn("docker pull", self.calls())

    def test_invalid_tag_and_digest_refused(self) -> None:
        result = self.run_updater("not-a-version", NEW_DIGEST)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("UV_VERSION"), PINNED_VERSION)
        result = self.run_updater(NEW_VERSION, "sha256:not-hex")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid image digest", result.stderr)
        self.assertEqual(self.env_value("UV_VERSION"), PINNED_VERSION)
        self.assertNotIn("docker pull", self.calls())

    def test_pull_failure_leaves_stack_untouched(self) -> None:
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_PULL_FAIL": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.env_value("UV_VERSION"), PINNED_VERSION)
        self.assertEqual(self.env_value("UV_DIGEST"), OLD_DIGEST)
        self.assertNotIn("systemctl stop", self.calls())

    def test_unhealthy_release_rolls_pin_back(self) -> None:
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_UNHEALTHY": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rolling the pin back", result.stderr)
        self.assertEqual(self.env_value("UV_VERSION"), PINNED_VERSION)
        self.assertEqual(self.env_value("UV_DIGEST"), OLD_DIGEST)
        self.assertIn("systemctl restart urlaubsverwaltung", self.calls())

    def test_concurrent_run_refused(self) -> None:
        result = self.run_updater(
            NEW_TAG, NEW_DIGEST, env_extra={"STUB_LOCK_HELD": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already running", result.stderr)
        self.assertNotIn("docker pull", self.calls())


if __name__ == "__main__":
    unittest.main()
