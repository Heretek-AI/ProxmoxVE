#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the OpenAEV PR (#697).

Covers: failed image pull restarting the service with the previous
version restored, using CHECK_UPDATE_RELEASE (validated before stopping
anything or touching .env), restrictive umask before secret files are
created, distinct bootstrap/application PostgreSQL roles, an externally
resolvable RabbitMQ hostname, the post-start readiness gate before the
version marker is written (PR #697), and rabbitmq.conf readability for
the broker (PR #697).
"""

from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "openaev.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "openaev-install.sh"


class OpenAevCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_update_uses_check_update_release_validated_first(self) -> None:
        self.assertNotIn("get_gh_release_from_repo", self.ct)
        validate = self.ct.index('local new_version="${CHECK_UPDATE_RELEASE#v}"')
        guard = self.ct.index('if [[ -z "${new_version}" ]]', validate)
        stop = self.ct.index("systemctl stop openaev", guard)
        sed_env = self.ct.index("OPENAEV_VERSION=${new_version}", stop)
        self.assertLess(validate, stop)
        self.assertLess(guard, stop)
        self.assertLess(stop, sed_env)
        self.assertIn('printf \'%s\\n\' "${new_version}" >"$HOME/.openaev"', self.ct)

    def test_failed_pull_restores_version_and_restarts(self) -> None:
        pull = self.ct.index("if ! $STD docker compose pull; then")
        restore = self.ct.index("OPENAEV_VERSION=${previous_version}", pull)
        restart = self.ct.index("systemctl start openaev", restore)
        exit_line = self.ct.index("exit 1", restart)
        success = self.ct.index('msg_ok "Pulled ${APP} Images"', pull)
        self.assertLess(pull, restore)
        self.assertLess(restore, restart)
        self.assertLess(restart, exit_line)
        self.assertLess(exit_line, success)

    def test_umask_before_secret_files(self) -> None:
        umask = self.install.index("umask 077")
        env_write = self.install.index("cat <<EOF >/opt/openaev/.env")
        creds_write = self.install.index("cat <<EOF >/opt/openaev/CREDENTIALS.txt")
        self.assertLess(umask, env_write)
        self.assertLess(umask, creds_write)

    def test_distinct_postgres_roles(self) -> None:
        self.assertIn('POSTGRES_USER="openaev"', self.install)
        self.assertIn('OPENAEV_POSTGRES_USER="openaev_app"', self.install)
        self.assertIn("OPENAEV_POSTGRES_USER=${OPENAEV_POSTGRES_USER}", self.install)
        self.assertNotIn("OPENAEV_POSTGRES_USER=openaev\n", self.install)
        self.assertIn('"$$OPENAEV_POSTGRES_USER" != "$$PGUSER"', self.install)
        self.assertIn("OpenAEV role: ${OPENAEV_POSTGRES_USER} /", self.install)

    def test_rabbitmq_hostname_externally_resolvable(self) -> None:
        self.assertNotIn("OPENAEV_RABBITMQ_HOSTNAME=rabbitmq", self.install)
        self.assertIn("OPENAEV_RABBITMQ_HOSTNAME=${LOCAL_IP}", self.install)
        self.assertIn(
            "OPENAEV_RABBITMQ_HOSTNAME=${OPENAEV_RABBITMQ_HOSTNAME}",
            self.install,
        )

    def test_install_records_version_file(self) -> None:
        self.assertIn(
            'printf \'%s\\n\' "${OPENAEV_VERSION#v}" >"${HOME:-/root}/.openaev"',
            self.install,
        )

    def test_update_waits_for_health_before_recording_version(self) -> None:
        # PR #697: Type=simple start success proves nothing about Compose.
        # The health probe (same /api/health the compose healthcheck
        # uses, key + published port read from .env) must gate the
        # marker write; on timeout the previous OPENAEV_VERSION is
        # restored (same as the pull-failure branch) and the script
        # exits nonzero without having recorded the new release.
        health = self.ct.index("/api/health?health_access_key=")
        self.assertIn("OPENAEV_HEALTHCHECK_KEY", self.ct)
        self.assertIn("OPENAEV_PORT=", self.ct)
        self.assertIn(
            "health_port=\"$(sed -n 's/^OPENAEV_PORT=//p' /opt/openaev/.env | head -n 1)\"",
            self.ct,
        )
        self.assertIn('health_port="${health_port:-8081}"', self.ct)
        marker = self.ct.index('printf \'%s\\n\' "${new_version}" >"$HOME/.openaev"')
        self.assertLess(health, marker)
        # Readiness failure restores the previous version in .env,
        # restarts, and exits nonzero BEFORE the marker write.
        restore = self.ct.index("OPENAEV_VERSION=${previous_version}", health)
        # Restart, not start: the unit can still be active (unhealthy
        # containers running) when the poll times out, and `start` on an
        # active unit is a no-op -- the restored .env would never take
        # effect. `restart` runs ExecStop (docker compose down) first.
        restart = self.ct.index("systemctl restart openaev", restore)
        exit_after = self.ct.index("exit 1", restart)
        self.assertLess(restore, restart)
        self.assertLess(restart, exit_after)
        self.assertLess(exit_after, marker)

    def test_rabbitmq_conf_readable_by_broker(self) -> None:
        # PR #697: the persistent `umask 077` would leave rabbitmq.conf
        # root-owned 0600, unreadable by the privilege-dropped broker
        # entrypoint. The installer must explicitly chmod it readable
        # after writing it, while .env/CREDENTIALS stay 0600 via chmod.
        write = self.install.index("cat <<'EOF' >/opt/openaev/rabbitmq.conf")
        chmod = self.install.index("chmod 0644 /opt/openaev/rabbitmq.conf")
        self.assertLess(write, chmod)
        self.assertIn("chmod 600 /opt/openaev/.env", self.install)
        self.assertIn("chmod 600 /opt/openaev/CREDENTIALS.txt", self.install)

    def test_scripts_syntax(self) -> None:
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
