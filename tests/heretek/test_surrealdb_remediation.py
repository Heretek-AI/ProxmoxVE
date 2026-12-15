#!/usr/bin/env python3
"""Regression tests for the SurrealDB CodeRabbit remediation (#757).

Contracts:

* The connection note uses a scheme-ful CLI endpoint
  (``http://<IP>:8000``; the CLI validator rejects a bare host:port) and
  shows supplying the generated password via ``SURREAL_PASS`` (the CLI
  reads the client shell's env, not the server's env file; ``--user``
  also requires a password).
* Both the installer and the emitted updater wait (bounded) for the
  API on port 8000 to answer after ``systemctl start`` and fail
  nonzero otherwise; Type=simple reports started before init ends.
  The probe is ``/ready`` (503 until startup finishes), not
  ``/health`` (200 from storage reachability while query/auth
  endpoints still return 503).
* The install script keeps the standard install bootstrap
  (``source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"``) shared by every
  install/*.sh, with the exception documented at the load (prestashop
  precedent); the ct script carries the fixed three-line header.
  (CodeRabbit suggested the ct header in the installer; that would
  source the host build engine inside the container instead of the
  install functions the core loader passes via FUNCTIONS_FILE_PATH.)
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "surrealdb.sh"
INSTALL_PATH = REPO_ROOT / "install" / "surrealdb-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "surrealdb.json"


class SurrealdbRemediationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.notes = "\n".join(n["text"] for n in cls.meta["notes"])

    def test_cli_example_has_scheme_and_password_input(self) -> None:
        self.assertIn("--endpoint http://<IP>:8000", self.notes)
        self.assertIn("export SURREAL_PASS", self.notes)
        self.assertIn("requires a scheme", self.notes)
        self.assertNotIn("--endpoint <IP>:8000", self.notes)

    def test_readiness_waits_in_installer_and_updater(self) -> None:
        self.assertIn("surrealdb_wait_ready()", self.install)
        # /ready, not /health: /health answers 200 on storage
        # reachability while startup is still running (query/auth
        # endpoints 503), so probing it reports success too early.
        self.assertIn("http://127.0.0.1:8000/ready", self.install)
        self.assertNotIn("http://127.0.0.1:8000/health", self.install)
        updater = self.install[self.install.index("declare -f") :]
        self.assertIn("surrealdb_wait_ready", updater.split("cat <<'MAIN'")[0])
        # Installer: readiness before the success message.
        start_at = self.install.index("systemctl start surrealdb\nsurrealdb_wait_ready")
        ok_at = self.install.index('msg_ok "Created Service"', start_at)
        self.assertIn("exit 1", self.install[start_at:ok_at])
        # Emitted updater: readiness before the success echo.
        up_start = self.install.index("systemctl start surrealdb\n# Type=simple")
        up_echo = self.install.index('echo "SurrealDB ${LATEST} installed"', up_start)
        up_branch = self.install[up_start:up_echo]
        self.assertIn("surrealdb_wait_ready", up_branch)
        self.assertIn("exit 1", up_branch)

    def test_install_bootstrap_is_standard_loader_ct_header_fixed(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        # The FUNCTIONS_FILE_PATH exception is documented at the load,
        # as on the jfa-go/prestashop installers, so the ct-header rule
        # is visibly addressed rather than silently not applied.
        self.assertIn("FUNCTIONS_FILE_PATH", self.install)
        self.assertIn("does not apply here", self.install)
        ct_lines = self.ct.splitlines()[:3]
        self.assertTrue(ct_lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("COMMUNITY_SCRIPTS_URL", ct_lines[1])
        self.assertIn("core/build.func", ct_lines[2])


if __name__ == "__main__":
    unittest.main()
