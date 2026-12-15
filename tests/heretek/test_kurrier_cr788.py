#!/usr/bin/env python3
"""Regression tests for Kurrier CodeRabbit remediation (PR #788).

Covers: the COMMUNITY_SCRIPTS_URL fork default in the installer,
replacement of Baikal's shipped system.admin_passwordhash with a
per-install generated password (Baikal-compatible SHA-256 of
'admin:<auth_realm>:<password>'; executed against synthetic configs),
the updater flock serializing overlapping runs, complete-backup
validation before the live deployment is touched (partial backup
discarded, live files never overwritten; executed in a sandbox with a
simulated partial copy), and migration-completion checks gating
success in both the updater and the installer poll.
"""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "kurrier-install.sh"

SHIPPED_HASH = "076a5dd63e16744771d73feb0a067fa2098d10d2d279a2ad1b1dbd364ecb1be4"


def _update_script(install_text: str) -> str:
    start = install_text.index("cat <<'KURRIERUPDATEEOF' >")
    body_start = install_text.index("\n", start) + 1
    body_end = install_text.index("\nKURRIERUPDATEEOF\n", body_start)
    return install_text[body_start:body_end] + "\n"


def _hash_block(install_text: str) -> str:
    start = install_text.index("baikal_admin_password=")
    start = install_text.rfind("\n", 0, start)
    end = install_text.index('msg_ok "Generated Kurrier Secrets"', start)
    return install_text[start:end]


def _run_hash_block(install_text: str, *, realm: str) -> tuple[str, str, str]:
    """Execute the generated-hash block; return (password, hash, shipped_ref)."""
    block = _hash_block(install_text)
    with tempfile.TemporaryDirectory() as tmp:
        cfg = Path(tmp) / "baikal.yaml"
        cfg.write_text(
            f"system:\n    auth_realm: {realm}\n    admin_passwordhash: {SHIPPED_HASH}\n",
            encoding="utf-8",
        )
        realm_line = [ln for ln in block.splitlines() if "auth_realm=" in ln]
        hash_line = [ln for ln in block.splitlines() if "baikal_admin_hash=" in ln]
        pre = "\n".join(realm_line + hash_line).replace(
            "dav_config/baikal.yaml", str(cfg)
        )
        script = (
            "set -e\n"
            f'baikal_yaml="{cfg}"\n'
            "b64url() { openssl rand -base64 \"$1\" | tr '+/' '-_' | tr -d '=\\n'; }\n"
            'baikal_admin_password="$(b64url 24)"\n'
            + pre
            + '\nprintf "%s\\n%s\\n" "$baikal_admin_password" "$baikal_admin_hash"\n'
        )
        path = Path(tmp) / "block.sh"
        path.write_text(script, encoding="utf-8")
        result = subprocess.run(
            ["bash", str(path)], capture_output=True, text=True, timeout=30
        )
        lines = result.stdout.strip().splitlines()
        if result.returncode != 0 or len(lines) != 2:
            raise AssertionError(
                f"hash block failed rc={result.returncode}: {result.stderr}"
            )
        return lines[0], lines[1], block


class KurrierCr788Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = _update_script(cls.install)

    # --- fork default ------------------------------------------------------
    def test_installer_defines_fork_default_near_top(self) -> None:
        lines = self.install.splitlines()
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            lines[:3],
        )
        # Install scripts run inside the guest: no host core loads.
        self.assertNotIn("community-scripts/core", self.install)

    # --- Baikal admin credential -------------------------------------------
    def test_baikal_admin_hash_is_per_install_and_realm_bound(self) -> None:
        self.assertIn("baikal_admin_password=", self.install)
        self.assertIn("admin_passwordhash", self.install)
        self.assertIn(SHIPPED_HASH, self.install)
        password, digest, _ = _run_hash_block(self.install, realm="BaikalDAV")
        expected = subprocess.run(
            ["printf", "%s", f"admin:BaikalDAV:{password}"],
            capture_output=True,
            check=True,
        )
        want = (
            subprocess.run(
                ["sha256sum"], input=expected.stdout, capture_output=True, check=True
            )
            .stdout.decode()
            .split()[0]
        )
        self.assertEqual(digest, want)
        self.assertNotEqual(digest, SHIPPED_HASH)
        # Realm is read from the config, not assumed. The second
        # call generates a fresh password, so compare digest2 with
        # the expected digest for THAT password under OtherRealm —
        # not with the first digest (an implementation that always
        # used BaikalDAV would pass a mere inequality check).
        password2, digest2, _ = _run_hash_block(self.install, realm="OtherRealm")
        want2 = hashlib.sha256(
            f"admin:OtherRealm:{password2}".encode("utf-8")
        ).hexdigest()
        self.assertEqual(digest2, want2)

    def test_admin_password_stored_separately_with_0600(self) -> None:
        self.assertIn("BAIKAL_ADMIN_PASSWORD=", self.install)
        self.assertIn("install -m 0600 /dev/stdin", self.install)
        self.assertIn("baikal-admin-password", self.install)

    # --- updater flock -------------------------------------------------------
    def test_updater_locks_before_touching_shared_paths(self) -> None:
        lock = self.update.index("flock -n 9")
        candidate_rm = self.update.index('rm -rf "$candidate"')
        self.assertLess(lock, candidate_rm)
        self.assertIn("update.lock", self.update)
        self.assertIn("Another Kurrier update is already running", self.update)
        # Lock precedes the cleanup trap so a rejected run touches nothing.
        self.assertLess(lock, self.update.index("trap cleanup EXIT"))

    # --- complete backup before modification --------------------------------
    def test_backup_validated_before_stop_and_sync(self) -> None:
        validate = self.update.index("validate_backup")
        stop = self.update.index("systemctl stop kurrier || exit 1")
        sync = self.update.index('cp "$candidate_compose"')
        self.assertLess(validate, stop)
        self.assertLess(stop, sync)
        # Backup is created BEFORE the point of no return (stop).
        backup = self.update.index('prior_dir="${KURRIER_DIR}.update-prior"')
        self.assertLess(backup, stop)
        # A failed backup discards only the incomplete copy and aborts
        # without rollback overwriting live files.
        body = self.update[validate:stop]
        self.assertIn('rm -rf "$prior_dir"', body)
        self.assertIn("exit 1", body)

    def test_partial_backup_never_restores_over_live(self) -> None:
        """Execute the staged-backup + validate flow with a failing cp.

        The live compose file must survive untouched, the incomplete
        backup must be discarded, and rollback() must not run.
        """
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            live = root / "kurrier"
            live.mkdir()
            (live / "docker-compose.yml").write_text("LIVE-COMPOSE\n", encoding="utf-8")
            (live / "init").mkdir()
            (live / "init" / "keep.txt").write_text("LIVE-INIT\n", encoding="utf-8")
            # Full preflight prerequisites (presence of docker-
            # compose.yml + .env) so execution reaches the staged
            # backup instead of exiting at install preflight.
            (live / ".env").write_text(
                "DATABASE_URL=postgresql://postgres:pgpw123@postgres:5432/postgres\n"
                "DAV_DATABASE_URL=postgresql://baikal:baikalpw123@baikal-postgres:5432/baikal\n",
                encoding="utf-8",
            )
            (live / "init" / "init.sql").write_text("LIVE-SQL\n", encoding="utf-8")
            (live / "init" / "migrations").mkdir(parents=True)
            (live / "init" / "migrations" / "001_migration.sql").write_text(
                "LIVE-MIGRATION\n", encoding="utf-8"
            )
            fakebin = root / "fakebin"
            fakebin.mkdir()
            systemctl = fakebin / "systemctl"
            systemctl.write_text(
                '#!/bin/sh\necho "$@" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}"\nexit 0\n',
                encoding="utf-8",
            )
            systemctl.chmod(0o755)
            flutter = fakebin / "flock"
            flutter.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            flutter.chmod(0o755)
            docker = fakebin / "docker"
            docker.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            docker.chmod(0o755)
            curl = fakebin / "curl"
            curl.write_text(
                "#!/bin/sh\n"
                "printf 'https://github.com/kurrier-org/kurrier/releases/tag/v9.9.9\\n'\n",
                encoding="utf-8",
            )
            curl.chmod(0o755)
            git = fakebin / "git"
            git.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = "-C" ]; then exit 0; fi\n'
                'dest=""\n'
                'for arg in "$@"; do dest="$arg"; done\n'
                'mkdir -p "$dest/db/init/migrations"\n'
                "printf 'image: ghcr.io/kurrier-org/kurrier-web:v8.8.8\\nPOSTGRES_PASSWORD: strong_baikal_password\\n' > \"$dest/db/docker-compose.yml\"\n"
                "printf 'CREATE ROLE kurrier LOGIN PASSWORD '\"'\"'replace_with_your_password'\"'\"';\\n' > \"$dest/db/init/init.sql\"\n"
                "printf 'CREATE ROLE kurrier LOGIN PASSWORD '\"'\"'replace_with_your_password'\"'\"';\\n' > \"$dest/db/init/migrations/001_migration.sql\"\n"
                "printf 'new-bootstrap\\n' > \"$dest/db/init/db-bootstrap.sh\"\n"
                "printf 'WEB_PORT=3000\\n' > \"$dest/db/example.env\"\n"
                "exit 0\n",
                encoding="utf-8",
            )
            git.chmod(0o755)
            cp_log = root / "cp.log"
            real_cp = shutil.which("cp") or "/bin/cp"
            cp_stub = fakebin / "cp"
            cp_stub.write_text(
                "#!/bin/sh\n"
                'echo "$*" >> "$FAKE_CP_LOG"\n'
                "# Fail only the backup copy of docker-compose.yml,\n"
                "# leaving a partial destination behind.\n"
                'for a in "$@"; do last="$a"; done\n'
                'case "$last" in\n'
                "  *update-prior/docker-compose.yml)\n"
                '    printf partial > "$last"\n'
                "    exit 1 ;;\n"
                "esac\n"
                f'exec {real_cp} "$@"\n',
                encoding="utf-8",
            )
            cp_stub.chmod(0o755)

            update = self.update
            # Extracted definitions (up to, excluding, the
            # preflight) plus the execution flow from the staged
            # backup to just before the point-of-no-return sync.
            # The rollback sentinel is installed AFTER the
            # definitions so the production rollback() is replaced
            # (and any accidental invocation is observable).
            defs_end = update.index('if [[ ! -d "$KURRIER_DIR"')
            defs = update[:defs_end]
            flow_start = update.index('rm -rf "$prior_dir"')
            flow_end = update.index("# Point of no return")
            flow = update[flow_start:flow_end]
            script = (
                "#!/usr/bin/env bash\n"
                "set -o pipefail\n"
                f'KURRIER_DIR="{live}"\n'
                + defs
                + "rollback() { echo ROLLBACK-RAN >&2; exit 99; }\n"
                + flow
                + "echo FLOW-COMPLETED\n"
            )
            path = root / "flow.sh"
            path.write_text(script, encoding="utf-8")
            path.chmod(0o755)
            env = dict(os.environ)
            env["PATH"] = f"{fakebin}:{env['PATH']}"
            env["FAKE_CP_LOG"] = str(cp_log)
            env["FAKE_SYSTEMCTL_LOG"] = str(root / "systemctl.log")
            result = subprocess.run(
                [str(path)], capture_output=True, text=True, timeout=30, env=env
            )
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertNotIn("ROLLBACK-RAN", result.stderr)
            self.assertNotIn("FLOW-COMPLETED", result.stdout)
            # The injected copy failure was actually reached (the
            # preflight would have exited before any backup copy),
            # and the expected backup error caused the exit.
            self.assertTrue(cp_log.exists(), "cp stub never ran")
            self.assertIn("update-prior/docker-compose.yml", cp_log.read_text())
            self.assertIn("Failed to create a complete Kurrier backup", result.stderr)
            self.assertEqual(
                (live / "docker-compose.yml").read_text(encoding="utf-8"),
                "LIVE-COMPOSE\n",
            )
            self.assertEqual(
                (live / "init" / "keep.txt").read_text(encoding="utf-8"),
                "LIVE-INIT\n",
            )
            self.assertFalse((root / "kurrier.update-prior").exists())

    # --- migration completion gates success ----------------------------------
    def test_update_requires_migration_before_success(self) -> None:
        check = self.update.index("run --rm --name")
        http = self.update.index("127.0.0.1:3000/")
        backup_rm = self.update.index('rm -rf "$backup_dir"', http)
        self.assertLess(check, backup_rm)
        self.assertIn("migrate_ok", self.update)
        self.assertIn("rollback", self.update[check:backup_rm])
        # Each foreground attempt is bounded (timeout) inside a
        # total deadline, with the one-off container removed on
        # failure — an unbounded attempt must never hang the update.
        self.assertIn("timeout 60 docker compose", self.update)
        self.assertIn("migrate_deadline", self.update)
        self.assertIn('docker rm -f "$migrate_name"', self.update)

    def test_backup_promotion_failure_aborts_before_stop(self) -> None:
        # A failed `mv prior -> backup` must exit BEFORE the
        # point-of-no-return stop, leaving the staged backup in
        # prior_dir and the service running.
        mv_line = 'mv "$prior_dir" "$backup_dir" || exit 1'
        self.assertIn(mv_line, self.update)
        stop = self.update.index("systemctl stop kurrier || exit 1")
        self.assertLess(self.update.index(mv_line), stop)

    def test_validate_backup_uses_recorded_original_count(self) -> None:
        # Rollback validation must check the backup against the
        # count recorded BEFORE replacement (the manifest inside
        # the backup), never only against the live candidate tree.
        validate = self.update[
            self.update.index("validate_backup()") : self.update.index("rollback()")
        ]
        self.assertIn(".init-file-count", validate)
        self.assertIn("expected_init_count", validate)
        staging = self.update[
            self.update.index('rm -rf "$prior_dir"') : self.update.index(
                'mv "$prior_dir" "$backup_dir"'
            )
        ]
        self.assertIn("backup_init_count", staging)
        self.assertIn(".init-file-count", staging)

    def test_install_requires_migration_before_ready(self) -> None:
        start = self.install.index('msg_info "Starting Kurrier Service"')
        check = self.install.index("run --rm --name", start)
        poll = self.install.index("127.0.0.1:3000/", start)
        self.assertLess(check, poll)
        self.assertIn("KURRIER_MIGRATE_OK", self.install)
        tail = self.install[start:]
        self.assertIn("timeout 60 docker compose", tail)
        self.assertIn("KURRIER_MIGRATE_DEADLINE", tail)
        self.assertIn('docker rm -f "$KURRIER_MIGRATE_NAME"', tail)


if __name__ == "__main__":
    unittest.main()
