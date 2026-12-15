#!/usr/bin/env python3
"""CodeRabbit remediation regressions for MediathekViewWeb (#850).

- Release-less upstream: neither call site may use the
  release-metadata helper fetch_and_deploy_gh_release (empty release
  list -> hard fail). Both resolve the default-branch HEAD commit,
  download the explicit commit archive, deploy via the core
  source-tarball tail, and record the deployed commit only after a
  successful build.
- Clean source replacement must preserve the generated compose.yaml
  (upstream ships docker-compose.yaml): the ct backs up .env, data/
  and compose.yaml with create_backup before stopping the service
  and restores them over the fresh tree.
- Readiness probes use the configured WEBSERVER_PORT (default 8000).
- Both Docker backends carry restart: unless-stopped so they return
  after a guest reboot (the systemd unit only starts Docker).
- Catalogue logo points at an existing upstream asset
  (client/public/favicon.svg, not the 404 images/logo.svg).
- Guest installer keeps the COMMUNITY_SCRIPTS_URL default before the
  FUNCTIONS_FILE_PATH contract load.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "mediathekviewweb.sh"
INSTALL_PATH = REPO_ROOT / "install" / "mediathekviewweb-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "mediathekviewweb.json"

HERETEK_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)
ARCHIVE_URL = (
    "https://github.com/mediathekview/mediathekviewweb/archive/"
    "${MVW_FETCHED_COMMIT}.tar.gz"
)


class MediathekViewWebFetchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_no_release_metadata_fetch_at_either_call_site(self):
        for text, name in ((self.ct, "ct"), (self.install, "install")):
            self.assertNotIn("fetch_and_deploy_gh_release", text, name)
            self.assertIn("git ls-remote https://github.com/mediathekview/", text, name)
            self.assertIn("_deploy_source_tarball", text, name)
            self.assertIn("_download_source_tarball", text, name)

    def test_installer_fetches_explicit_commit_archive(self):
        self.assertIn("archive/${MVW_FETCHED_COMMIT}.tar.gz", self.install)
        self.assertIn("refusing to deploy an unpinned source snapshot", self.install)

    def test_ct_fetches_explicit_commit_archive(self):
        self.assertIn("archive/${fetched_commit}.tar.gz", self.ct)
        self.assertIn("CLEAN_INSTALL=1 _deploy_source_tarball", self.ct)

    def test_deployed_commit_recorded_only_after_build(self):
        # ct: version-file write must come after the client build.
        build = self.ct.index("npm run build --prefix client")
        record = self.ct.index(
            'printf \'%s\\n\' "${fetched_commit}" >"${version_file}"'
        )
        self.assertLess(build, record)
        # installer: version-file write after the build + readiness.
        built = self.install.index('msg_ok "Built ${APP:-MediathekViewWeb}"')
        installed = self.install.index("printf '%s\\n' \"$MVW_FETCHED_COMMIT\"")
        self.assertLess(built, installed)


class MediathekViewWebPreservationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_compose_yaml_preserved_across_source_replacement(self):
        backup = self.ct.index("create_backup")
        self.assertIn("/opt/mediathekviewweb/compose.yaml", self.ct[backup:])
        self.assertIn("/opt/mediathekviewweb/.env", self.ct[backup:])
        self.assertIn("/opt/mediathekviewweb/data", self.ct[backup:])
        stop = self.ct.index("systemctl stop mediathekviewweb")
        deploy = self.ct.index("_deploy_source_tarball")
        restore = self.ct.index("restore_backup")
        self.assertLess(backup, stop)
        self.assertLess(deploy, restore)

    def test_backends_restart_after_guest_reboot(self):
        compose = self.install.split(
            "cat <<EOF >/opt/mediathekviewweb/compose.yaml", 1
        )[1].split("\nEOF", 1)[0]
        self.assertEqual(compose.count("restart: unless-stopped"), 2, compose)
        self.assertIn("opensearch:", compose)
        self.assertIn("valkey:", compose)

    def test_readiness_uses_configured_port(self):
        for text, name in ((self.ct, "ct"), (self.install, "install")):
            self.assertIn("WEBSERVER_PORT", text, name)
            self.assertNotIn("http://127.0.0.1:8000/stats", text, name)

    def test_guest_bootstrap_default_before_contract_load(self):
        self.assertLess(
            self.install.index(HERETEK_URL),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


class MediathekViewWebCatalogueTests(unittest.TestCase):
    def test_logo_uses_existing_upstream_asset(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertTrue(
            data["logo"].endswith("/client/public/favicon.svg"), data["logo"]
        )
        self.assertNotIn("images/logo.svg", data["logo"])


if __name__ == "__main__":
    unittest.main()
