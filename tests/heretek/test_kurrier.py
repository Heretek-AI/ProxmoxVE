#!/usr/bin/env python3
"""Regression tests for the Kurrier LXC scripts.

1. frontend/public/json/kurrier.json interface_port is 3000 (the web
   UI port) and the JSON resources match ct/kurrier.sh.
2. The install script installs Docker in-container, sparse-clones the
   pinned upstream release's db/ deployment (upstream's documented
   quick start), generates every secret per-install in upstream's own
   shapes (never the shipped example secrets or shared placeholder
   passwords), and runs the stack only through a systemd unit.
3. The extracted in-container updater preserves .env, dav_config and
   all data directories, re-applies the generated database passwords
   to candidate files, and rolls the deployment files back on a failed
   start or health poll; ct/kurrier.sh propagates updater failure.
4. Behavioural: the extracted updater against fake curl/git/systemctl.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "kurrier.json"
METADATA_PATH = REPO_ROOT / "frontend" / "public" / "json" / "metadata.json"
INSTALL_PATH = REPO_ROOT / "install" / "kurrier-install.sh"
CT_PATH = REPO_ROOT / "ct" / "kurrier.sh"


def extract_updater(install_text: str) -> str:
    match = re.search(
        r"<<'KURRIERUPDATEEOF'[^\n]*\n(.*?)\nKURRIERUPDATEEOF", install_text, re.S
    )
    if not match:
        raise AssertionError("updater heredoc (KURRIERUPDATEEOF) not found")
    return match.group(1)


FAKE_CURL = """#!/bin/sh
url_effective=0
for arg in "$@"; do
  case "$arg" in
    *url_effective*) url_effective=1 ;;
  esac
done
if [ "$url_effective" = "1" ]; then
  if [ "${FAKE_CURL_FAIL_TAG:-0}" = "1" ]; then
    echo "curl: (22) simulated failure" >&2
    exit 22
  fi
  printf 'https://github.com/kurrier-org/kurrier/releases/tag/v9.9.9\\n'
  exit 0
fi
# Health poll against the loopback web UI.
if [ "${FAKE_CURL_FAIL_HEALTH:-0}" = "1" ]; then
  echo "curl: (7) simulated connect failure" >&2
  exit 7
fi
exit 0
"""

FAKE_GIT = """#!/bin/sh
# git clone ... <dest>  |  git -C <dir> sparse-checkout set db
if [ "$1" = "-C" ]; then
  exit 0
fi
dest=""
for arg in "$@"; do dest="$arg"; done
mkdir -p "$dest/db/init/migrations"
printf 'image: ghcr.io/kurrier-org/kurrier-web:v8.8.8\\nPOSTGRES_PASSWORD: strong_baikal_password\\n' > "$dest/db/docker-compose.yml"
printf 'CREATE ROLE kurrier LOGIN PASSWORD '"'"'replace_with_your_password'"'"';\\n' > "$dest/db/init/init.sql"
printf 'CREATE ROLE kurrier LOGIN PASSWORD '"'"'replace_with_your_password'"'"';\\n' > "$dest/db/init/migrations/001_migration.sql"
printf 'new-bootstrap\\n' > "$dest/db/init/db-bootstrap.sh"
printf 'WEB_PORT=3000\\n' > "$dest/db/example.env"
if [ "${FAKE_GIT_EXTRA_INIT_FILE:-0}" = "1" ]; then
  printf 'extra\\n' > "$dest/db/init/extra-init.sh"
fi
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
if [ -n "${FAKE_SYSTEMCTL_LOG:-}" ]; then
  echo "$1 ${2:-}" >> "${FAKE_SYSTEMCTL_LOG}"
fi
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START_ONCE:-0}" = "1" ]; then
  marker="${FAKE_SYSTEMCTL_LOG}.started-once"
  if [ ! -e "${marker}" ]; then
    touch "${marker}"
    echo "Failed simulated start" >&2
    exit 1
  fi
fi
exit 0
"""

FAKE_SLEEP = """#!/bin/sh
exit 0
"""

FAKE_DOCKER = """#!/bin/sh
# docker compose ... run --rm [--name X] migrate  -> migrate gate
# docker rm -f <name>                             -> attempt cleanup
if [ -n "${FAKE_DOCKER_LOG:-}" ]; then
  echo "$*" >> "${FAKE_DOCKER_LOG}"
fi
for arg in "$@"; do
  case "$arg" in
    migrate)
      if [ "${FAKE_DOCKER_FAIL_MIGRATE:-0}" = "1" ]; then
        echo "simulated migration failure" >&2
        exit 1
      fi
      exit 0
      ;;
  esac
done
exit 0
"""


class KurrierMetadataTests(unittest.TestCase):
    def setUp(self):
        self.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_interface_port_is_web_ui(self):
        self.assertEqual(self.meta["interface_port"], 3000)

    def test_resources_match_ct_script(self):
        def ct_var(name):
            m = re.search(rf'^{name}="\$\{{{name}:-([^}}]+)\}}"', self.ct, re.M)
            self.assertIsNotNone(m, f"{name} not found in ct script")
            return m.group(1)

        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], int(ct_var("var_cpu")))
        self.assertEqual(resources["ram"], int(ct_var("var_ram")))
        self.assertEqual(resources["hdd"], int(ct_var("var_disk")))

    def test_categories_exist_in_metadata(self):
        metadata = json.loads(METADATA_PATH.read_text(encoding="utf-8"))
        valid = {c["id"] for c in metadata["categories"]}
        for category in self.meta["categories"]:
            self.assertIn(category, valid)

    def test_ct_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            lines[1],
        )
        self.assertIn("_cs_boot=", lines[2])
        self.assertIn("community-scripts/core/main", "".join(lines[:5]))
        # No ASCII banner (core only serves banners for its catalogue).
        self.assertNotIn("figlet", self.ct)

    def test_install_clones_pinned_release_sparse_db(self):
        self.assertIn('KURRIER_VERSION="v4.4.1"', self.install)
        self.assertIn(
            'git clone --depth 1 --branch "$KURRIER_VERSION" --filter=blob:none --sparse',
            self.install,
        )
        self.assertIn("sparse-checkout set db", self.install)
        self.assertIn("ExecStart=/usr/bin/docker compose up", self.install)

    def test_secrets_generated_never_upstream_placeholders(self):
        # Every secret is generated in upstream's own shapes and written
        # through set_env_var; placeholders are only ever sed *sources*.
        # Sonar shell:S7679: the positional parameter is assigned to a
        # local variable before use.
        self.assertIn('local bytes="$1"', self.install)
        self.assertIn('openssl rand -base64 "$bytes"', self.install)
        self.assertIn("openssl rand -base64 32", self.install)
        self.assertIn("openssl rand -hex 32", self.install)
        self.assertIn('set_env_var .env JWT_SECRET "$jwt_secret"', self.install)
        self.assertIn(
            'set_env_var .env POSTGRES_PASSWORD "$postgres_password"', self.install
        )
        self.assertIn("s/strong_baikal_password/${baikal_password}/g", self.install)
        self.assertIn(
            "s/replace_with_your_password/${postgres_password}/g", self.install
        )
        self.assertIn("chmod 600 .env", self.install)

    def test_update_propagates_failure(self):
        self.assertIn("if ! /opt/kurrier/kurrier-update; then", self.ct)

    def test_no_clear_text_scheme_literal_on_loopback_polls(self):
        # Sonar shell:S5332: WEB_URL is https (nginx terminates TLS on
        # 443 with an install-generated self-signed certificate and
        # proxies to the plain-HTTP app on loopback), so the only
        # clear-text URLs in the scripts are exempt loopback ones
        # (health polls and the nginx proxy_pass target).
        for text in (self.install, self.ct):
            for url in re.findall(r"http://[^\s\"']*", text):
                self.assertTrue(
                    url.startswith("http://127.0.0.1"),
                    f"non-loopback clear-text URL: {url}",
                )
        self.assertNotIn('web_scheme="http"', self.install)
        self.assertIn('set_env_var .env WEB_URL "https://${web_host}"', self.install)
        self.assertIn("proxy_pass http://127.0.0.1:3000;", self.install)
        self.assertIn("ssl_certificate /etc/nginx/ssl/kurrier.crt;", self.install)
        self.assertIn("127.0.0.1:3000/", self.install)
        self.assertNotIn("NOSONAR", self.install)
        self.assertNotIn("NOSONAR", self.ct)

    def test_ct_footer_uses_printf_v_and_https(self):
        # Sonar shell:S1192: the completion footer is one printf -v
        # string with the reset hoisted into CL_RESET, so no literal
        # is repeated per line.
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("https://%s/auth/signup", self.ct)
        self.assertNotIn("http://${IP}", self.ct)

    def test_install_exit_trap_chains_core_on_exit(self):
        self.assertIn("trap 'on_exit' EXIT", self.install)

    def test_shell_syntax(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(
                result.returncode, 0, f"bash -n failed for {path}: {result.stderr}"
            )
        updater = extract_updater(self.install)
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "kurrier-update"
            target.write_text(updater, encoding="utf-8")
            result = subprocess.run(
                ["bash", "-n", str(target)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(
                result.returncode, 0, f"bash -n failed for updater: {result.stderr}"
            )


class KurrierUpdaterBehaviourTests(unittest.TestCase):
    def setUp(self):
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="kurrier-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.live = self.tmp / "opt" / "kurrier"
        (self.live / "init" / "migrations").mkdir(parents=True)
        (self.live / "dav_config").mkdir(parents=True)
        (self.live / "data").mkdir(parents=True)
        (self.live / "docker-compose.yml").write_text(
            "image: ghcr.io/kurrier-org/kurrier-web:v4.4.0\n"
            "POSTGRES_PASSWORD: baikalpw123\n",
            encoding="utf-8",
        )
        (self.live / ".env").write_text(
            "POSTGRES_PASSWORD=pgpw123\n"
            "DATABASE_URL=postgresql://postgres:pgpw123@postgres:5432/postgres\n"
            "DAV_DATABASE_URL=postgresql://baikal:baikalpw123@baikal-postgres:5432/baikal\n",
            encoding="utf-8",
        )
        (self.live / "init" / "init.sql").write_text(
            "CREATE ROLE kurrier LOGIN PASSWORD 'pgpw123';\n", encoding="utf-8"
        )
        (self.live / "init" / "migrations" / "001_migration.sql").write_text(
            "CREATE ROLE kurrier LOGIN PASSWORD 'pgpw123';\n", encoding="utf-8"
        )
        (self.live / "init" / "db-bootstrap.sh").write_text(
            "old-bootstrap\n", encoding="utf-8"
        )
        (self.live / "dav_config" / "baikal.yaml").write_text(
            "pgsql_password: baikalpw123\n", encoding="utf-8"
        )
        (self.live / "data" / "USERDATA").write_text("keep-me\n", encoding="utf-8")
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self._write_fake("curl", FAKE_CURL)
        self._write_fake("git", FAKE_GIT)
        self._write_fake("systemctl", FAKE_SYSTEMCTL)
        self._write_fake("sleep", FAKE_SLEEP)
        self._write_fake("docker", FAKE_DOCKER)
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        self.updater = self.tmp / "kurrier-update"
        self.updater.write_text(extract_updater(install_text), encoding="utf-8")
        self.updater.chmod(0o755)
        self.log = self.tmp / "systemctl.log"

    def _write_fake(self, name, body):
        path = self.bin / name
        path.write_text(body, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def run_updater(self, extra_env=None):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin}:{env['PATH']}"
        env["KURRIER_DIR"] = str(self.live)
        env["FAKE_SYSTEMCTL_LOG"] = str(self.log)
        env["FAKE_DOCKER_LOG"] = str(self.tmp / "docker.log")
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(self.updater)],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    def test_success_syncs_and_preserves_secrets_and_data(self):
        result = self.run_updater()
        self.assertEqual(result.returncode, 0, result.stderr)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v9.9.9", compose)
        self.assertIn("baikalpw123", compose)
        self.assertNotIn("strong_baikal_password", compose)
        init_sql = (self.live / "init" / "init.sql").read_text(encoding="utf-8")
        self.assertIn("pgpw123", init_sql)
        self.assertNotIn("replace_with_your_password", init_sql)
        self.assertEqual(
            (self.live / "init" / "db-bootstrap.sh").read_text().strip(),
            "new-bootstrap",
        )
        self.assertIn("pgpw123", (self.live / ".env").read_text(encoding="utf-8"))
        self.assertIn(
            "baikalpw123",
            (self.live / "dav_config" / "baikal.yaml").read_text(encoding="utf-8"),
        )
        self.assertEqual(
            (self.live / "data" / "USERDATA").read_text().strip(), "keep-me"
        )
        self.assertFalse(Path(str(self.live) + ".update-backup").exists())
        self.assertFalse(Path(str(self.live) + ".candidate").exists())

    def test_failed_release_resolution_leaves_live_stack(self):
        result = self.run_updater({"FAKE_CURL_FAIL_TAG": "1"})
        self.assertNotEqual(result.returncode, 0)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v4.4.0", compose)
        self.assertFalse(Path(str(self.live) + ".candidate").exists())
        if self.log.exists():
            self.assertNotIn("stop", self.log.read_text())

    def test_failed_start_rolls_back(self):
        result = self.run_updater({"FAKE_SYSTEMCTL_FAIL_START_ONCE": "1"})
        self.assertNotEqual(result.returncode, 0)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v4.4.0", compose)
        self.assertEqual(
            (self.live / "init" / "db-bootstrap.sh").read_text().strip(),
            "old-bootstrap",
        )
        self.assertFalse(Path(str(self.live) + ".update-backup").exists())

    def test_failed_health_poll_rolls_back(self):
        result = self.run_updater({"FAKE_CURL_FAIL_HEALTH": "1"})
        self.assertNotEqual(result.returncode, 0)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v4.4.0", compose)

    def test_migration_failure_rolls_back(self):
        # Controlled docker stub: migration always fails, so the
        # update must roll back instead of reporting success.
        result = self.run_updater({"FAKE_DOCKER_FAIL_MIGRATE": "1"})
        self.assertNotEqual(result.returncode, 0)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v4.4.0", compose)
        self.assertNotIn("kurrier-web:v9.9.9", compose)
        docker_log = (self.tmp / "docker.log").read_text(encoding="utf-8")
        self.assertIn("migrate", docker_log)

    def test_failed_start_with_added_init_file_rolls_back(self):
        # The candidate adds an init/ file (live count grows past
        # the backed-up count). Rollback must validate against the
        # original count recorded before replacement, not the
        # candidate's live tree, and restore the previous files.
        result = self.run_updater(
            {"FAKE_SYSTEMCTL_FAIL_START_ONCE": "1", "FAKE_GIT_EXTRA_INIT_FILE": "1"}
        )
        self.assertNotEqual(result.returncode, 0)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v4.4.0", compose)
        self.assertEqual(
            (self.live / "init" / "db-bootstrap.sh").read_text().strip(),
            "old-bootstrap",
        )
        self.assertFalse((self.live / "init" / "extra-init.sh").exists())

    def test_missing_generated_passwords_refuses_update(self):
        (self.live / ".env").write_text("WEB_PORT=3000\n", encoding="utf-8")
        result = self.run_updater()
        self.assertNotEqual(result.returncode, 0)
        compose = (self.live / "docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("kurrier-web:v4.4.0", compose)
        if self.log.exists():
            self.assertNotIn("stop", self.log.read_text())


if __name__ == "__main__":
    unittest.main()
