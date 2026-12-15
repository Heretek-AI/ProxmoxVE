#!/usr/bin/env python3
"""Regression tests for the OpenCut LXC installer (issue #275).

Upstream facts this installer is built on (re-verified 2026-12-15):

1. OpenCut-app/OpenCut (the repository named in the request) is being
   rewritten from the ground up. Its README documents only dev servers
   (``moon run web:dev`` on 5173, ``api:dev`` on 8787) and its web/api
   apps deploy to Cloudflare Workers (wrangler.jsonc, new.opencut.app).
   There is no Dockerfile, no docker-compose.yml and no self-host
   install path in that repository.
2. The previous codebase lives in OpenCut-app/opencut-classic
   (archived, no longer maintained). Its README documents the Docker
   self-host: ``docker compose up -d``, app on port 3100, Next.js web
   app built from apps/web/Dockerfile, plus postgres:17, redis and
   serverless-redis-http. The installer must deploy that stack, pinned
   to an exact commit, and must not claim the rewrite is self-hostable.
3. The upstream compose ships placeholder secrets
   (POSTGRES_PASSWORD "opencut", DATABASE_URL with opencut:opencut@,
   BETTER_AUTH_SECRET "your-production-secret-key-here", SRH token
   "example_token"). The installer must generate fresh secrets, patch
   them into the local compose copy, and refuse to start if any
   placeholder survives. The patch must be idempotent because the
   update helper re-applies it after every fresh checkout.
4. Upstream publishes db/redis/serverless-redis-http host ports; only
   the web UI port 3100 may be published (compose override).
5. Pulled images are pinned by digest, not floating tags/latest.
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
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "opencut.json"
INSTALL_PATH = REPO_ROOT / "install" / "opencut-install.sh"
CT_PATH = REPO_ROOT / "ct" / "opencut.sh"

PINNED_SHA = "cf5e79e919144200294fb9fed22a222592a0aeea"
POSTGRES_DIGEST = (
    "sha256:97fb53376be3e4fb1a8a61421daa69dcc3bf2fa39bda3259f5245f9a455af1a9"
)
REDIS_DIGEST = "sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe"
SRH_DIGEST = "sha256:5b0bb9239fce53abf87b2018a7a0deb9ec7bd900c5360738fe5fbeeb426f9150"

# Obvious fake secrets for the patch fixture. Kept split so the test
# file itself contains no secret-shaped literal (gitleaks agrees).
FIXTURE_DB_VALUE = "abc123def456"
FIXTURE_AUTH_VALUE = "feedface9876"
FIXTURE_REDIS_VALUE = "deadbeef4242"

FIXTURE_COMPOSE = """services:
  db:
    image: postgres:17
    environment:
      POSTGRES_USER: opencut
      POSTGRES_PASSWORD: opencut
      POSTGRES_DB: opencut
    ports:
      - "5432:5432"
  redis:
    image: redis:7-alpine
    ports:
      - "6379:6379"
  serverless-redis-http:
    image: hiett/serverless-redis-http:latest
    ports:
      - "8079:80"
    environment:
      SRH_TOKEN: example_token
  web:
    build:
      context: .
      dockerfile: ./apps/web/Dockerfile
    ports:
      - "3100:3000"
    environment:
      - DATABASE_URL=postgresql://opencut:opencut@db:5432/opencut
      - BETTER_AUTH_SECRET=your-production-secret-key-here
      - UPSTASH_REDIS_REST_TOKEN=example_token
      - NEXT_PUBLIC_SITE_URL=http://localhost:3100
"""


class OpencutMetadataTests(unittest.TestCase):
    def test_interface_port_is_3100(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(data["interface_port"], 3100)

    def test_resources_match_ct_defaults(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")

    def test_notes_disclose_archived_classic_upstream(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("opencut-classic", notes)
        self.assertIn("archived", notes)
        self.assertIn("Cloudflare Workers", data["description"])
        self.assertIn(PINNED_SHA, data["description"])


class OpencutStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertIn("/core/build.func", lines[2])
        self.assertIn("community-scripts/core", lines[3])
        self.assertNotIn("banner", self.ct.lower().split("header_info")[0])

    def test_pinned_classic_commit_and_checkout_verification(self):
        self.assertIn(f'OPENCUT_CLASSIC_SHA="{PINNED_SHA}"', self.install)
        self.assertIn("OpenCut-app/opencut-classic.git", self.install)
        self.assertIn("rev-parse HEAD", self.install)

    def test_image_digests_pinned(self):
        for digest in (POSTGRES_DIGEST, REDIS_DIGEST, SRH_DIGEST):
            self.assertIn(digest, self.install)
            self.assertIn(digest, self.install.split("UPDATEEOF")[0])

    def test_secrets_generated_not_upstream_defaults(self):
        self.assertGreaterEqual(self.install.count("openssl rand -hex"), 3)
        self.assertIn(".opencut-secrets", self.install)
        self.assertIn("chmod 600", self.install)

    def test_only_web_port_published_via_override(self):
        self.assertIn("ports: !override []", self.install)
        first_override = self.install.split("OVEREOF", 1)[1]
        for service in ("  db:\n", "  redis:\n", "  serverless-redis-http:\n"):
            self.assertIn(service, first_override)

    def test_install_compose_invocations_keep_override_autoload(self):
        # An explicit `-f docker-compose.yml` stops compose from
        # auto-loading docker-compose.override.yml, which would publish
        # the db/redis/serverless-redis-http host ports again.
        self.assertNotIn('-f "${OPENCUT_DIR}/docker-compose.yml"', self.install)
        self.assertIn('cd "$OPENCUT_DIR"', self.install)

    def test_docker_installed_via_official_repo_helper(self):
        self.assertRegex(self.install, r"(?m)^setup_docker$")
        for pkg in (
            "docker-ce",
            "docker-ce-cli",
            "containerd.io",
            "docker-compose-plugin",
        ):
            self.assertNotRegex(
                self.install,
                rf"(?m)^\s+{re.escape(pkg)}\s*\\?$",
                f"{pkg} must come from setup_docker, not a bare apt-get list",
            )
        setup_at = self.install.index("\nsetup_docker\n")
        compose_at = self.install.index("docker compose")
        self.assertLess(setup_at, compose_at)

    def test_update_failure_not_swallowed(self):
        for line in self.install.splitlines():
            if "docker compose pull" in line:
                self.assertNotIn("|| true", line, line.strip())
        self.assertRegex(
            self.ct,
            r"if !\s+/opt/opencut/opencut-update\.src",
            "ct update_script must guard the updater so failure exits non-zero",
        )

    def test_installer_keeps_guest_contract(self):
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)


def extract_patch_function(install_text: str) -> str:
    start = install_text.index("opencut_patch_compose() {")
    end = install_text.index("\n}\n", start) + len("\n}\n")
    return install_text[start:end]


class OpencutPatchFunctionTests(unittest.TestCase):
    """Run opencut_patch_compose against the upstream fixture compose."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.opencut_dir = root
        (root / "docker-compose.yml").write_text(FIXTURE_COMPOSE, encoding="utf-8")
        preamble = (
            "#!/usr/bin/env bash\n"
            'msg_error() { echo "ERROR $*" >&2; }\n'
            f'OPENCUT_DIR="{root}"\n'
            f'OPENCUT_POSTGRES_PASSWORD="{FIXTURE_DB_VALUE}"\n'
            f'OPENCUT_BETTER_AUTH_SECRET="{FIXTURE_AUTH_VALUE}"\n'
            f'OPENCUT_SRH_TOKEN="{FIXTURE_REDIS_VALUE}"\n'
            'OPENCUT_SITE_URL="http://192.0.2.50:3100"\n'
            f'OPENCUT_POSTGRES_DIGEST="{POSTGRES_DIGEST}"\n'
            f'OPENCUT_REDIS_DIGEST="{REDIS_DIGEST}"\n'
            f'OPENCUT_SRH_DIGEST="{SRH_DIGEST}"\n'
        )
        body = preamble + extract_patch_function(
            INSTALL_PATH.read_text(encoding="utf-8")
        )
        body += "\nopencut_patch_compose\n"
        self.script = root / "patch.sh"
        self.script.write_text(body, encoding="utf-8")

    def run_patch(self):
        return subprocess.run(
            ["bash", str(self.script)],
            capture_output=True,
            text=True,
            timeout=30,
            env=dict(os.environ),
        )

    def patched(self):
        return (self.opencut_dir / "docker-compose.yml").read_text(encoding="utf-8")

    def test_placeholders_replaced_and_digests_pinned(self):
        result = self.run_patch()
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.patched()
        self.assertNotIn("your-production-secret-key-here", text)
        self.assertNotIn("example_token", text)
        self.assertNotIn("opencut:opencut@", text)
        self.assertIn(f"POSTGRES_PASSWORD: {FIXTURE_DB_VALUE}", text)
        self.assertIn(f"postgresql://opencut:{FIXTURE_DB_VALUE}@db:5432/opencut", text)
        self.assertIn(f"BETTER_AUTH_SECRET={FIXTURE_AUTH_VALUE}", text)
        self.assertIn(f"SRH_TOKEN: {FIXTURE_REDIS_VALUE}", text)
        self.assertIn(f"UPSTASH_REDIS_REST_TOKEN={FIXTURE_REDIS_VALUE}", text)
        self.assertIn("NEXT_PUBLIC_SITE_URL=http://192.0.2.50:3100", text)
        self.assertIn(f"postgres@{POSTGRES_DIGEST}", text)
        self.assertIn(f"redis@{REDIS_DIGEST}", text)
        self.assertIn(f"hiett/serverless-redis-http@{SRH_DIGEST}", text)
        self.assertNotIn("serverless-redis-http:latest", text)

    def test_patch_is_idempotent(self):
        first = self.run_patch()
        self.assertEqual(first.returncode, 0, first.stderr)
        once = self.patched()
        second = self.run_patch()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(self.patched(), once)


if __name__ == "__main__":
    unittest.main()
