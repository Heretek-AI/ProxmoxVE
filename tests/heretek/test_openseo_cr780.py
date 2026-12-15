"""Regression tests for OpenSEO CodeRabbit remediation (PR #780).

Covers: reinstall deriving the public bind from the preserved
``BETTER_AUTH_URL`` in ``.env``, Compose-compatible unquoting of
``OPENSEO_IMAGE``/``PORT``/``BETTER_AUTH_URL`` in the embedded updater,
and EXIT-trap rollback covering the ``.env``/compose writes.
"""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = ROOT / "install" / "openseo-install.sh"


class OpenSeoCr780Tests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_reinstall_derives_bind_from_preserved_env(self):
        self.assertIn("OPENSEO_EFFECTIVE_PUBLIC_URL", self.install)
        self.assertIn("OPENSEO_PRESERVED_AUTH_URL", self.install)
        self.assertLess(
            self.install.index("OPENSEO_EFFECTIVE_PUBLIC_URL"),
            self.install.index("sed -i 's|127.0.0.1:${PORT:-3001}:80|"),
        )

    def test_updater_unquotes_env_values(self):
        self.assertIn("env_value()", self.install)
        self.assertIn('current_image="$(env_value OPENSEO_IMAGE)"', self.install)
        self.assertIn('health_port="$(env_value PORT)"', self.install)
        self.assertIn('auth_url="$(env_value BETTER_AUTH_URL)"', self.install)
        # The operator-editable file must never be sourced as shell code.
        self.assertNotIn('source "$ENV_FILE"', self.install)
        self.assertNotIn('. "$ENV_FILE"', self.install)

    def test_exit_trap_rollback_covers_config_writes(self):
        self.assertIn("rollback_pending=1", self.install)
        self.assertIn("trap on_exit EXIT", self.install)
        self.assertLess(
            self.install.index("rollback_pending=1"),
            self.install.index("install -m 0644"),
        )
        self.assertIn("rollback_pending=0", self.install)

    def test_rollback_checks_copies_and_restart_before_clearing(self):
        self.assertNotIn(
            'cp -a "${workdir}/docker-compose.yml.bak" "$COMPOSE_FILE" 2>/dev/null || true',
            self.install,
        )
        self.assertNotIn(
            'cp -a "${workdir}/env.bak" "$ENV_FILE" 2>/dev/null || true',
            self.install,
        )
        self.assertIn(
            'if ! cp -a "${workdir}/docker-compose.yml.bak" "$COMPOSE_FILE"; then',
            self.install,
        )
        self.assertIn(
            'if ! cp -a "${workdir}/env.bak" "$ENV_FILE"; then',
            self.install,
        )
        # Restart is checked too, and only a fully successful
        # rollback clears rollback_pending (the failure branch
        # re-sets it to 1 inside rollback()).
        self.assertIn(
            'if [[ "$rollback_failed" -eq 0 ]] && ! docker compose',
            self.install,
        )
        rollback = self.install[
            self.install.index("rollback() {") : self.install.index("rollback_pending=1\non_exit()")
        ]
        self.assertIn("rollback_pending=1", rollback)
        self.assertIn("backups preserved in ${workdir}", rollback)
        self.assertIn("manual recovery:", rollback)
        # EXIT trap preserves the original exit status and removes
        # the backup dir only once recovery succeeded.
        self.assertIn("local exit_status=$?", self.install)
        self.assertIn('exit "${exit_status}"', self.install)
        self.assertIn("rollback || true\n  exit 1", self.install)

    def _rollback_segment(self) -> str:
        start = self.install.index("rollback() {")
        end = self.install.index("trap on_exit EXIT", start)
        return self.install[start : self.install.index("\n", end) + 1]

    def test_rollback_failure_preserves_backups_and_status(self):
        segment = self._rollback_segment()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workdir = root / "work"
            workdir.mkdir()
            (workdir / "docker-compose.yml.bak").write_text("old-compose\n")
            (workdir / "env.bak").write_text("old-env\n")
            bindir = root / "bin"
            bindir.mkdir()
            docker = bindir / "docker"
            docker.write_text("#!/usr/bin/env bash\nexit 0\n")
            docker.chmod(0o755)
            script = root / "harness.sh"
            script.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f'workdir="{workdir}"\n'
                'COMPOSE_FILE="$workdir/nope/compose.yml"\n'
                'ENV_FILE="$workdir/nope2/env"\n'
                f'export PATH="{bindir}:$PATH"\n'
                + segment
                + "rollback || true\n"
                + 'echo "PENDING=$rollback_pending"\n'
                + 'echo "WORKDIR=$workdir"\n'
                + "exit 42\n",
                encoding="utf-8",
            )
            r = subprocess.run(
                ["bash", str(script)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(r.returncode, 42, r.stdout + r.stderr)
            self.assertIn("PENDING=1", r.stdout)
            self.assertIn("backups preserved", r.stderr)
            self.assertIn("manual recovery:", r.stderr)
            # Backups survived the failed rollback + EXIT trap.
            self.assertTrue((workdir / "docker-compose.yml.bak").exists())
            self.assertTrue((workdir / "env.bak").exists())

    def test_rollback_success_restores_and_removes_backups(self):
        segment = self._rollback_segment()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workdir = root / "work"
            workdir.mkdir()
            (workdir / "docker-compose.yml.bak").write_text("old-compose\n")
            (workdir / "env.bak").write_text("old-env\n")
            live = root / "live"
            live.mkdir()
            (live / "compose.yml").write_text("new-compose\n")
            (live / "env").write_text("new-env\n")
            bindir = root / "bin"
            bindir.mkdir()
            docker = bindir / "docker"
            docker.write_text("#!/usr/bin/env bash\nexit 0\n")
            docker.chmod(0o755)
            script = root / "harness.sh"
            script.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f'workdir="{workdir}"\n'
                f'COMPOSE_FILE="{live}/compose.yml"\n'
                f'ENV_FILE="{live}/env"\n'
                f'export PATH="{bindir}:$PATH"\n'
                + segment
                + "rollback || true\n"
                + 'echo "PENDING=$rollback_pending"\n'
                + "exit 3\n",
                encoding="utf-8",
            )
            r = subprocess.run(
                ["bash", str(script)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
            self.assertIn("PENDING=0", r.stdout)
            self.assertEqual((live / "compose.yml").read_text(), "old-compose\n")
            self.assertEqual((live / "env").read_text(), "old-env\n")
            # Successful recovery removed the backup directory.
            self.assertFalse(workdir.exists())


if __name__ == "__main__":
    unittest.main()
