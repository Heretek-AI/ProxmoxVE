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
import shlex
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
printf '%s\n' "$*" >> "$STUB_STATE/psql-args.log"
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
        self.assertIn("OPENCUT_SITE_URL=%q", self.install)
        # Update helper preserves the persisted URL, legacy fallback only.
        # The fallback (and the install default) is the scheme-less
        # plain-HTTP LAN address; opencut_patch_compose takes the scheme
        # from upstream's own NEXT_PUBLIC_SITE_URL entry when patching.
        self.assertIn(
            'OPENCUT_SITE_URL="${OPENCUT_SITE_URL:-${OPENCUT_SITE_IP}:3100}"',
            self.install,
        )
        self.assertNotIn("http://${OPENCUT_SITE_IP}:3100", self.install)
        self.assertNotIn("http://${IP}:3100", self.ct)
        warn = extract_function(self.install, "opencut_warn_insecure_site_url")
        # Parsed hostname check: userinfo stripped, exact localhost match.
        self.assertIn('authority="${authority##*@}"', warn)
        self.assertIn("http:localhost", warn)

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
            stdin=subprocess.DEVNULL,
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

    def test_fresh_volume_migration_runs_in_single_transaction(self):
        (self.state / "users-count").write_text("", encoding="utf-8")
        (self.state / "table-count").write_text("5\n", encoding="utf-8")
        result = self.run_init()
        self.assertEqual(result.returncode, 0, result.stderr)
        args_log = (self.state / "psql-args.log").read_text(encoding="utf-8")
        mig_lines = [line for line in args_log.splitlines() if "ON_ERROR_STOP" in line]
        self.assertTrue(mig_lines, args_log)
        # The migration invocation (reading the file via stdin) must be
        # transactional so an interrupted run rolls back instead of
        # leaving earlier CREATE TABLEs committed.
        self.assertTrue(
            any(
                "--single-transaction" in line and "-f -" in line for line in mig_lines
            ),
            args_log,
        )

    def test_existing_volume_skips_migration_but_ensures_feedback(self):
        (self.state / "users-count").write_text("1\n", encoding="utf-8")
        (self.state / "table-count").write_text("5\n", encoding="utf-8")
        result = self.run_init()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = (self.state / "psql-stdin.log").read_text(encoding="utf-8")
        self.assertNotIn("CREATE TABLE users", log)
        self.assertIn('CREATE TABLE IF NOT EXISTS "feedback"', log)


ROUND2_COMPOSE = """services:
  db:
    image: postgres:17
    environment:
      POSTGRES_PASSWORD: opencut
      DATABASE_URL: postgresql://opencut:opencut@db:5432/opencut
  redis:
    image: redis:7-alpine
  serverless-redis-http:
    image: hiett/serverless-redis-http:latest
    environment:
      SRH_TOKEN: example_token
  web:
    environment:
      - BETTER_AUTH_SECRET=your-production-secret-key-here
      - UPSTASH_REDIS_REST_TOKEN=example_token
      - NEXT_PUBLIC_SITE_URL=http://localhost:3100
"""


class OpencutRound2Tests(unittest.TestCase):
    """Round-2 CodeRabbit findings: localhost prefix, sed escaping of the
    configurable URL, %q quoting in the secrets file, updater copies."""

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def _run_bash(self, script: str, timeout: int = 30):
        return subprocess.run(
            ["bash", "-c", script],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def _warn_output(self, url: str) -> str:
        func = extract_function(self.install, "opencut_warn_insecure_site_url")
        script = (
            'msg_error() { echo "WARN $*"; }\n'
            f"OPENCUT_SITE_URL={shlex.quote(url)}\n"
            + func
            + "\nopencut_warn_insecure_site_url\n"
        )
        result = self._run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_warn_exact_localhost_only(self):
        for url in (
            "https://edit.example.com",
            "http://localhost:3100",
            "http://localhost",
            "http://127.0.0.1:3100",
            "http://user@localhost:3100",
        ):
            self.assertEqual(self._warn_output(url), "", url)
        for url in (
            "http://localhost.example.com:3100",
            "http://192.0.2.50:3100",
            "192.0.2.50:3100",
            "http://localhost@evil.example.com/",
            "http://evil.example.com",
        ):
            self.assertIn("not a secure context", self._warn_output(url), url)

    def test_ct_completion_warns_on_insecure_configured_url(self):
        self.assertIn("is not a secure context", self.ct)
        self.assertIn("##*@", self.ct)

    def test_patch_escapes_site_url_for_sed(self):
        nasty = "https://edit.example.com/?a=1&b=2|\\path"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "docker-compose.yml").write_text(ROUND2_COMPOSE, encoding="utf-8")
            preamble = "\n".join(
                [
                    "#!/usr/bin/env bash",
                    'msg_error() { echo "ERROR $*" >&2; }',
                    f"OPENCUT_DIR={shlex.quote(str(root))}",
                    "OPENCUT_POSTGRES_PASSWORD='abc123'",
                    "OPENCUT_BETTER_AUTH_SECRET='feedface'",
                    "OPENCUT_SRH_TOKEN='deadbeef'",
                    f"OPENCUT_SITE_URL={shlex.quote(nasty)}",
                    "OPENCUT_POSTGRES_DIGEST='sha256:aa'",
                    "OPENCUT_REDIS_DIGEST='sha256:bb'",
                    "OPENCUT_SRH_DIGEST='sha256:cc'",
                    "",
                ]
            )
            script = root / "patch.sh"
            script.write_text(
                preamble
                + extract_function(self.install, "opencut_patch_compose")
                + "\nopencut_patch_compose\nopencut_patch_compose\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                ["bash", str(script)],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            text = (root / "docker-compose.yml").read_text(encoding="utf-8")
            self.assertIn(f"NEXT_PUBLIC_SITE_URL={nasty}", text)

    def test_patch_derives_scheme_for_schemeless_site_url(self):
        # The scheme-less plain-HTTP default ("<ip>:3100") must reach the
        # app as an absolute URL: patching takes the scheme from
        # upstream's own NEXT_PUBLIC_SITE_URL entry (the app env schema
        # rejects a scheme-less value). Idempotent on a second run.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "docker-compose.yml").write_text(ROUND2_COMPOSE, encoding="utf-8")
            preamble = "\n".join(
                [
                    "#!/usr/bin/env bash",
                    'msg_error() { echo "ERROR $*" >&2; }',
                    f"OPENCUT_DIR={shlex.quote(str(root))}",
                    "OPENCUT_POSTGRES_PASSWORD='abc123'",
                    "OPENCUT_BETTER_AUTH_SECRET='feedface'",
                    "OPENCUT_SRH_TOKEN='deadbeef'",
                    "OPENCUT_SITE_URL='192.0.2.50:3100'",
                    "OPENCUT_POSTGRES_DIGEST='sha256:aa'",
                    "OPENCUT_REDIS_DIGEST='sha256:bb'",
                    "OPENCUT_SRH_DIGEST='sha256:cc'",
                    "",
                ]
            )
            script = root / "patch.sh"
            script.write_text(
                preamble
                + extract_function(self.install, "opencut_patch_compose")
                + "\nopencut_patch_compose\nopencut_patch_compose\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                ["bash", str(script)],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            text = (root / "docker-compose.yml").read_text(encoding="utf-8")
            self.assertIn("NEXT_PUBLIC_SITE_URL=http://192.0.2.50:3100", text)
            self.assertNotIn("NEXT_PUBLIC_SITE_URL=192.0.2.50:3100", text)

    def test_persisted_site_url_survives_sourcing(self):
        nasty = "https://edit.example.com/?a=1&b=2"
        line = next(
            ln
            for ln in self.install.splitlines()
            if "OPENCUT_SITE_URL=" in ln and ".opencut-secrets" in ln and "printf" in ln
        )
        with tempfile.TemporaryDirectory() as tmp:
            script = "\n".join(
                [
                    f"OPENCUT_DIR={shlex.quote(tmp)}",
                    f"OPENCUT_SITE_URL={shlex.quote(nasty)}",
                    line.strip(),
                    'source "${OPENCUT_DIR}/.opencut-secrets"',
                    "printf '%s' \"$OPENCUT_SITE_URL\"",
                    "",
                ]
            )
            result = self._run_bash(script)
            self.assertEqual(result.stdout, nasty, result.stderr + result.stdout)

    def test_updater_escapes_url_and_uses_single_transaction(self):
        update = self.install.split('cat >"${OPENCUT_DIR}/opencut-update.src"')[1]
        self.assertIn("OPENCUT_SITE_URL_SED", update)
        self.assertIn("NEXT_PUBLIC_SITE_URL=${OPENCUT_SITE_URL_SED}", update)
        self.assertNotIn("NEXT_PUBLIC_SITE_URL=${OPENCUT_SITE_URL}|", update)
        # Both migration copies (installer helper + updater) transactional.
        self.assertGreaterEqual(self.install.count("--single-transaction"), 2)


if __name__ == "__main__":
    unittest.main()
