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

import os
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
        # Realm is read from the config, not assumed.
        _, digest2, _ = _run_hash_block(self.install, realm="OtherRealm")
        self.assertNotEqual(digest2, digest)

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
            fakebin = root / "fakebin"
            fakebin.mkdir()
            systemctl = fakebin / "systemctl"
            systemctl.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            systemctl.chmod(0o755)
            cp_stub = fakebin / "cp"
            cp_stub.write_text(
                "#!/bin/sh\n"
                "# Fail only the backup copy of docker-compose.yml,\n"
                "# leaving a partial destination behind.\n"
                'for a in "$@"; do last="$a"; done\n'
                'case "$last" in\n'
                "  *update-prior/docker-compose.yml)\n"
                '    printf partial > "$last"\n'
                "    exit 1 ;;\n"
                "esac\n"
                'exec /bin/cp "$@"\n',
                encoding="utf-8",
            )
            cp_stub.chmod(0o755)

            update = self.update
            start = update.index('prior_dir="${KURRIER_DIR}.update-prior"')
            end = update.index('cp "$candidate_compose"')
            flow = update[start:end]
            script = (
                "#!/usr/bin/env bash\n"
                "set -o pipefail\n"
                f'KURRIER_DIR="{live}"\n'
                'candidate="${KURRIER_DIR}.candidate"\n'
                'backup_dir="${KURRIER_DIR}.update-backup"\n'
                "rollback() { echo ROLLBACK-RAN >&2; exit 99; }\n"
                + flow
                + "echo FLOW-COMPLETED\n"
            )
            path = root / "flow.sh"
            path.write_text(script, encoding="utf-8")
            path.chmod(0o755)
            env = dict(os.environ)
            env["PATH"] = f"{fakebin}:{env['PATH']}"
            result = subprocess.run(
                [str(path)], capture_output=True, text=True, timeout=30, env=env
            )
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertNotIn("ROLLBACK-RAN", result.stderr)
            self.assertNotIn("FLOW-COMPLETED", result.stdout)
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
        check = self.update.index("run --rm migrate")
        http = self.update.index("127.0.0.1:3000/")
        backup_rm = self.update.index('rm -rf "$backup_dir"', http)
        self.assertLess(check, backup_rm)
        self.assertIn("migrate_ok", self.update)
        self.assertIn("rollback", self.update[check:backup_rm])

    def test_install_requires_migration_before_ready(self) -> None:
        start = self.install.index('msg_info "Starting Kurrier Service"')
        check = self.install.index("run --rm migrate", start)
        poll = self.install.index("127.0.0.1:3000/", start)
        self.assertLess(check, poll)
        self.assertIn("KURRIER_MIGRATE_OK", self.install)


if __name__ == "__main__":
    unittest.main()
