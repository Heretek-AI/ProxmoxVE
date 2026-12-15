#!/usr/bin/env python3
"""CodeRabbit remediation regressions for What's Up Docker (#849).

- ct slug: APP="What's Up Docker" derives NSAPP="what'supdocker" in
  variables(), requesting a nonexistent installer; the slug must be
  pinned to whats-up-docker AFTER variables().
- Guest bootstrap: COMMUNITY_SCRIPTS_URL default before the
  FUNCTIONS_FILE_PATH contract load.
- Trace mode: set -x must be suspended around WUD secret generation
  and restored afterwards.
- Health check: each curl bounded (--max-time) inside a 60s deadline.
- Catalogue: password rotation only after removing bootstrap
  credentials AND recreating the service; remote watchers are
  environment-configured, not a WUD UI action (9.10.1).
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "whats-up-docker.sh"
INSTALL_PATH = REPO_ROOT / "install" / "whats-up-docker-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "whats-up-docker.json"

HERETEK_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)


class WhatsUpDockerSlugTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_nsapp_pinned_after_variables(self):
        variables_at = self.ct.index("\nvariables\n")
        nsapp_at = self.ct.index('NSAPP="whats-up-docker"', variables_at)
        install_at = self.ct.index('var_install="${NSAPP}-install"', nsapp_at)
        self.assertLess(variables_at, nsapp_at)
        self.assertLess(nsapp_at, install_at)
        # The shipped installer the slug must resolve to.
        self.assertTrue(
            (REPO_ROOT / "install" / "whats-up-docker-install.sh").is_file()
        )


class WhatsUpDockerInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_guest_bootstrap_default_before_contract_load(self):
        self.assertLess(
            self.install.index(HERETEK_URL),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_tracing_suspended_around_secrets(self):
        off = self.install.index("  set +x\n")
        generate = self.install.index('WUD_ADMIN_PASSWORD="$(openssl rand -hex 24)"')
        unset = self.install.index("unset WUD_ADMIN_PASSWORD WUD_SESSION_SECRET")
        restore = self.install.index("if ((trace_was_on)); then set -x; fi")
        self.assertLess(off, generate)
        self.assertLess(generate, unset)
        self.assertLess(unset, restore)
        self.assertIn("if [[ $- == *x* ]]", self.install)

    def test_health_check_bounded_per_request_and_overall(self):
        self.assertIn(
            "curl -fsS --connect-timeout 2 --max-time 2 -o /dev/null "
            "http://127.0.0.1:3000/health",
            self.install,
        )
        self.assertIn("_health_deadline=$(($(date +%s) + 60))", self.install)
        self.assertIn("while (($(date +%s) < _health_deadline))", self.install)
        self.assertNotIn("for _try in $(seq 1 30)", self.install)

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


class WhatsUpDockerCatalogueTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.notes = " ".join(n.get("text", "") for n in cls.data.get("notes", []))

    def test_rotation_only_after_recreate(self):
        self.assertIn("Before rotating the password", self.notes)
        self.assertIn("remove the bootstrap credentials", self.notes)
        self.assertIn("recreate the Compose service", self.notes)
        self.assertIn("systemctl restart whats-up-docker", self.notes)
        self.assertIn("only after that recreation", self.notes)

    def test_no_ui_watcher_configuration(self):
        self.assertNotIn("in the WUD UI/environment", self.notes)
        self.assertIn("no UI action to add or edit a watcher", self.notes)
        self.assertIn("environment configuration", self.notes)


if __name__ == "__main__":
    unittest.main()
