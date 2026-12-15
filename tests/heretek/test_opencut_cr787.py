#!/usr/bin/env python3
"""Regression tests for OpenCut CodeRabbit remediation (PR #787).

Upstream facts (pinned opencut-classic cf5e79e, verified 2026-12-15):
no sign-up/login route exists under apps/web/src/app (landing "Try
early beta" links /projects); the sole migration
0000_brainy_saracen.sql lacks the `feedback` table that
apps/web/src/db/schema.ts declares; OPFSAdapter.set() calls
navigator.storage.getDirectory() with no fallback.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "opencut.json"
INSTALL_PATH = REPO_ROOT / "install" / "opencut-install.sh"
CT_PATH = REPO_ROOT / "ct" / "opencut.sh"


def extract_function(text: str, name: str) -> str:
    start = text.index(f"{name}() {{")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


def db_init_script(install_text: str, stub_dir: Path, opencut_dir: Path) -> str:
    funcs = extract_function(install_text, "opencut_init_db")
    preamble = (
        "#!/usr/bin/env bash\n"
        'msg_error() { echo "ERROR $*" >&2; }\n'
        f'OPENCUT_DIR="{opencut_dir}"\n'
        f'export PATH="{stub_dir}:$PATH"\n'
    )
    return preamble + funcs + "\nopencut_init_db\n"


STUB_DOCKER = """#!/usr/bin/env bash
# Stub docker for opencut_init_db: pg_isready ok; psql -tAc queries are
# answered from state files; stdin SQL is recorded for assertions.
for a in "$@"; do
  if [[ "$a" == "pg_isready" ]]; then exit 0; fi
done
sql="$(cat)"
echo "$sql" >> "$STUB_STATE/psql-stdin.log"
combined="$* $sql"
case "$combined" in
  *count*pg_tables*) cat "$STUB_STATE/table-count" 2>/dev/null || echo "0" ;;
  *pg_tables*users*) cat "$STUB_STATE/users-count" 2>/dev/null || echo "" ;;
  *pg_tables*feedback*) cat "$STUB_STATE/table-count" 2>/dev/null || echo "0" ;;
  *) echo "ok" ;;
esac
exit 0
"""


class OpencutCr787DocTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.catalog = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_catalog_no_registration_instruction(self):
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertNotIn("register the first account", notes)
        self.assertNotIn("No account is pre-created", notes)
        self.assertIn("Try early beta", notes)
        self.assertIn("/projects", notes)
        self.assertIn("no sign-up or login", notes)

    def test_catalog_secure_context_note(self):
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("navigator.storage.getDirectory()", notes)
        self.assertIn("var_opencut_site_url", notes)
        self.assertIn("http://localhost:3100", notes)

    def test_checkout_and_compose_permissions(self):
        self.assertIn('install -d -m 0700 "$OPENCUT_DIR"', self.install)
        self.assertIn('chmod 700 "$OPENCUT_DIR"', self.install)
        # Both install path (patched function) and update helper chmod 600.
        self.assertGreaterEqual(self.install.count('chmod 600 "$compose"'), 2)
        self.assertIn("chmod 700 /opt/opencut", self.install)
        self.assertNotIn("install -d -m 0755", self.install)

    def test_site_url_var_wired_and_persisted(self):
        self.assertIn(
            'export var_opencut_site_url="${var_opencut_site_url:-}"', self.ct
        )
        self.assertIn("Invalid var_opencut_site_url", self.install)
        self.assertIn("OPENCUT_SITE_URL=%s", self.install)
        # Update helper preserves the persisted URL, legacy fallback only.
        self.assertIn(
            'OPENCUT_SITE_URL="${OPENCUT_SITE_URL:-http://${OPENCUT_SITE_IP}:3100}"',
            self.install,
        )
        warn = extract_function(self.install, "opencut_warn_insecure_site_url")
        self.assertIn("https://*", warn)

    def test_db_init_wired_install_and_update(self):
        self.assertIn("opencut_init_db() {", self.install)
        # Install: init runs before the final success message.
        init_call = self.install.index("if ! opencut_init_db; then")
        started = self.install.index('msg_ok "Started OpenCut"')
        self.assertLess(init_call, started)
        # Update helper carries its own idempotent copy (install heredoc
        # cannot call the installer's functions at update time).
        update = self.install.split('cat >"${OPENCUT_DIR}/opencut-update.src"')[1]
        self.assertIn("pg_isready", update)
        self.assertIn('CREATE TABLE IF NOT EXISTS "feedback"', update)
        self.assertIn("migrations/*.sql", update)


class OpencutDbInitExecutionTests(unittest.TestCase):
    """Execute opencut_init_db against a stubbed docker CLI."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.state = root / "state"
        self.state.mkdir()
        stub = root / "docker"
        stub.write_text(STUB_DOCKER, encoding="utf-8")
        stub.chmod(0o755)
        mig = root / "apps" / "web" / "migrations"
        mig.mkdir(parents=True)
        (mig / "0000_brainy_saracen.sql").write_text(
            "-- fake upstream migration\nCREATE TABLE users (id text);\n",
            encoding="utf-8",
        )
        install = INSTALL_PATH.read_text(encoding="utf-8")
        self.script = root / "init.sh"
        self.script.write_text(db_init_script(install, root, root), encoding="utf-8")
        self.env = dict(os.environ, STUB_STATE=str(self.state))

    def run_init(self):
        return subprocess.run(
            ["bash", str(self.script)],
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env,
        )

    def test_fresh_volume_migrates_creates_feedback_and_verifies(self):
        (self.state / "users-count").write_text("", encoding="utf-8")
        (self.state / "table-count").write_text("5\n", encoding="utf-8")
        result = self.run_init()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = (self.state / "psql-stdin.log").read_text(encoding="utf-8")
        self.assertIn("CREATE TABLE users", log)
        self.assertIn('CREATE TABLE IF NOT EXISTS "feedback"', log)

    def test_fresh_volume_fails_when_verification_short(self):
        (self.state / "users-count").write_text("", encoding="utf-8")
        (self.state / "table-count").write_text("4\n", encoding="utf-8")
        result = self.run_init()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("schema verification failed", result.stderr)

    def test_existing_volume_skips_migration_but_ensures_feedback(self):
        (self.state / "users-count").write_text("1\n", encoding="utf-8")
        (self.state / "table-count").write_text("5\n", encoding="utf-8")
        result = self.run_init()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = (self.state / "psql-stdin.log").read_text(encoding="utf-8")
        self.assertNotIn("CREATE TABLE users", log)
        self.assertIn('CREATE TABLE IF NOT EXISTS "feedback"', log)


if __name__ == "__main__":
    unittest.main()
