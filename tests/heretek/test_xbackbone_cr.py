#!/usr/bin/env python3
"""Regression tests for the CodeRabbit findings on the XBackBone PR (#696).

Covers: PHP execution inside uploaded storage (critical), the seeded
admin/admin password, services staying stopped after a failed update
download, and a previous attempt's backup snapshot being restored over
newer uploads. Static-order assertions mirror nginx's documented
first-matching-regex-location semantics and the update script's failure
path; shell syntax is checked with ``bash -n``.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "xbackbone.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "xbackbone-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "xbackbone.json"


class XBackBoneCrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_nginx_deny_precedes_php_location(self) -> None:
        deny = self.install.index(
            "location ~ ^/(app|bin|bootstrap|resources|storage|vendor|logs)/"
        )
        php = self.install.index(r"location ~ \.php\$")
        self.assertLess(
            deny,
            php,
            "protected-directory deny must precede PHP handling or uploaded "
            "storage/*.php reaches PHP-FPM",
        )

    def test_no_seeded_admin_password(self) -> None:
        self.assertNotIn("Password: admin\n", self.install)
        self.assertIn("/dev/urandom", self.install)
        self.assertIn("UPDATE users SET password", self.install)
        self.assertIn("password_hash($password, PASSWORD_DEFAULT)", self.install)
        bootstrap = self.install.index("UPDATE users SET password")
        enable_site = self.install.index("nginx_enable_site xbackbone")
        self.assertLess(bootstrap, enable_site)

    def test_credentials_created_mode_600_before_write(self) -> None:
        create = self.install.index("install -m 600 /dev/null ~/xbackbone.creds")
        write = self.install.index("cat <<EOF >~/xbackbone.creds")
        self.assertLess(create, write)

    def test_catalog_note_has_no_default_login(self) -> None:
        notes = "\n".join(
            note["text"] for note in json.loads(CATALOG.read_text())["notes"]
        )
        self.assertNotIn("admin/admin", notes)
        self.assertIn("~/xbackbone.creds", notes)

    def test_update_restarts_services_on_fetch_failure(self) -> None:
        self.assertIn('wait "${fetch_pid}" || fetch_status=$?', self.ct)
        failure_branch = self.ct.index("if ((fetch_status != 0))")
        restart = self.ct.index("systemctl start nginx php8.4-fpm", failure_branch)
        exit_line = self.ct.index('exit "${fetch_status}"', restart)
        self.assertLess(failure_branch, restart)
        self.assertLess(restart, exit_line)
        # The deploy call itself must not sit in a conditional context and
        # no new ERR/EXIT trap may be installed in the parent shell.
        fetch_line = next(
            line
            for line in self.ct.splitlines()
            if "fetch_and_deploy_gh_release" in line
        )
        self.assertNotIn("||", fetch_line)
        self.assertNotIn("trap '", self.ct)

    def test_backup_transaction_isolated_per_attempt(self) -> None:
        self.assertIn("update-backup-$(date +%Y%m%d%H%M%S)-$$", self.ct)
        self.assertIn('BACKUP_DIR="${update_backup_dir}" create_backup', self.ct)
        self.assertIn('BACKUP_DIR="${update_backup_dir}" restore_backup', self.ct)
        self.assertEqual(self.ct.count("create_backup"), 1)
        self.assertEqual(self.ct.count("restore_backup"), 1)

    def test_bootstrap_password_snippet_replaces_seeded_hash(self) -> None:
        php = shutil.which("php")
        if (
            php is None
            or "pdo_sqlite"
            not in subprocess.run(
                [php, "-m"], capture_output=True, text=True, check=False
            ).stdout
        ):
            self.skipTest("php with pdo_sqlite not available")
        lines = self.install.splitlines()
        start = next(i for i, line in enumerate(lines) if "<<'PHP'" in line)
        end = next(i for i, line in enumerate(lines) if line == "PHP")
        secret = "Probe-Secret-123"
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "xbackbone.db"
            seed = (
                f'$p = new PDO("sqlite:{db}");'
                '$p->exec("CREATE TABLE users (username TEXT, password TEXT)");'
                '$s = $p->prepare("INSERT INTO users VALUES (:u, :pw)");'
                '$s->execute(["u" => "admin", "pw" => password_hash("admin", PASSWORD_DEFAULT)]);'
            )
            run = subprocess.run(
                [php, "-r", seed], capture_output=True, text=True, check=False
            )
            self.assertEqual(run.returncode, 0, run.stderr)
            code = "\n".join(lines[start + 1 : end]).replace(
                "/opt/xbackbone/resources/database/xbackbone.db", str(db)
            )
            env = {**os.environ, "XBACKBONE_ADMIN_PASSWORD": secret}
            run = subprocess.run(
                [php], input=code, capture_output=True, text=True, env=env, check=False
            )
            self.assertEqual(run.returncode, 0, run.stderr)
            verify = (
                f'$p = new PDO("sqlite:{db}");'
                "$h = $p->query(\"SELECT password FROM users WHERE username = 'admin'\")->fetchColumn();"
                "echo (password_verify('admin', $h) ? 'old-ok' : 'old-rejected'), PHP_EOL;"
                "echo (password_verify('Probe-Secret-123', $h) ? 'new-ok' : 'new-rejected'), PHP_EOL;"
            )
            run = subprocess.run(
                [php, "-r", verify], capture_output=True, text=True, check=False
            )
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("old-rejected", run.stdout)
            self.assertIn("new-ok", run.stdout)

    def test_deploy_flag_propagated_to_parent_after_wait(self) -> None:
        # The deploy runs in a background subshell, which cannot set
        # _CS_DEPLOYED in the parent. Without propagation the parent
        # exits 0 with ~/.xbackbone.pending still present, and every
        # later update redeploys the release (stopping services) even
        # when the stored version already matches.
        wait_at = self.ct.index('wait "${fetch_pid}" || fetch_status=$?')
        # Require a bare assignment line in the parent shell: a substring
        # search also accepts "(_CS_DEPLOYED=1)", which sets the flag only
        # inside a subshell and never propagates it to the parent.
        bare = re.search(r"(?m)^[ \t]*_CS_DEPLOYED=1[ \t]*$", self.ct[wait_at:])
        self.assertIsNotNone(bare, "no bare _CS_DEPLOYED=1 assignment line after wait")
        flag_at = wait_at + bare.start()
        self.assertLess(wait_at, flag_at)
        # Every assignment occurrence must be bare (no subshell-scoped form).
        self.assertEqual(
            self.ct.count("_CS_DEPLOYED=1"),
            len(re.findall(r"(?m)^[ \t]*_CS_DEPLOYED=1[ \t]*$", self.ct)),
        )
        # The flag must only be set on the success path: not when the
        # deploy failed (the failure branch exits before it).
        failure_exit = self.ct.index('exit "${fetch_status}"', wait_at)
        self.assertLess(failure_exit, flag_at)
        # And it must be set before the script's final exit.
        final_exit = self.ct.rindex("  exit\n}")
        self.assertLess(flag_at, final_exit)

    def test_scripts_syntax(self) -> None:
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
