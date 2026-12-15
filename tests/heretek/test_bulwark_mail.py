#!/usr/bin/env python3
"""Static regression tests for the Bulwark Mail LXC installer (issue #603).

Invariants pinned here (each was a review finding class on sibling
installers):

- ct bootstrap: first three lines after the shebang are the fixed
  Heretek pair (COMMUNITY_SCRIPTS_URL default to this repo, then the
  two community-scripts/core loads); the missing-installation branch
  exits 1, never a bare ``exit``.
- installer bootstrap: keeps the Heretek COMMUNITY_SCRIPTS_URL default
  plus the guest FUNCTIONS_FILE_PATH contract; host-side
  core/build.func loads must not be copied into the guest script.
- release pinning: the updater downloads the official
  bulwark-lite-<tag>.zip over HTTPS, resolves its SHA-256 digest from
  the GitHub release asset metadata (with the 1.22.2 canonical digest
  as the rate-limit fallback), verifies it with ``sha256sum -c``
  before extraction, and refuses absolute/parent-traversing zip
  entries and trees missing root index.html/config.json.
- tags are bare upstream versions (``1.22.2``, no leading ``v``): the
  updater strips an optional leading ``v`` and validates the bare
  ``N.N.N`` form.
- static deployment per upstream docs: nginx serves /opt/bulwark-mail
  on port 80 with the deep-link surface rewrite, the webmanifest MIME
  type, immutable /_next/static/ caching, and the upstream security
  headers; config.json keys (jmapServerUrl/appName) are written with
  jq, and a pinned JMAP URL must be https.
- update flow: config.json/policy.json survive the webroot swap; the
  ct update targets bulwarkmail/webmail and calls the updater.
- catalog JSON: updateable, config_path, interface port 80, resources
  matching the ct defaults, and notes naming the Stalwart/CORS setup.
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "bulwark-mail-install.sh"
CT_PATH = REPO_ROOT / "ct" / "bulwark-mail.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "bulwark-mail.json"
SITE_CONFIG = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"

HERETEK_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)


class BulwarkMailStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_ct_bootstrap_header_is_fixed_three_lines(self):
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(lines[1], HERETEK_URL)
        self.assertTrue(lines[2].startswith('_cs_boot="'), lines[2])
        self.assertIn("core/build.func", lines[2])
        self.assertTrue(lines[3].startswith('source "$_cs_boot"'), lines[3])

    def test_ct_missing_installation_exits_failure(self):
        block = self.ct.index("No ${APP} Installation Found!")
        snippet = self.ct[block : block + 200]
        self.assertIn("exit 1", snippet)
        self.assertNotRegex(snippet, r"(?m)^\s*exit\s*$")

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(HERETEK_URL, self.install)
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_release_tags_are_bare_versions(self):
        # Upstream tags carry no leading v (release 1.22.2); the updater
        # validates the bare N.N.N form and strips an optional v.
        self.assertIn('asset="bulwark-lite-${tag}.zip"', self.install)
        self.assertIn('tag="${requested#v}"', self.install)
        self.assertRegex(self.install, r"\^\[0-9\]\+\\\.\[0-9\]\+\\\.\[0-9\]\+\$")
        self.assertIn("releases/download/${tag}", self.install)

    def test_release_digest_required_and_verified_before_extract(self):
        self.assertIn(
            "curl -fsSL --proto '=https' --tlsv1.2 --retry 3",
            self.install,
        )
        # Canonical 1.22.2 digest fallback for API rate limits, and
        # fail-closed (no unverified install) for any other release.
        self.assertRegex(
            self.install,
            r'"\$\{tag\}" == "1\.22\.2"',
        )
        self.assertRegex(self.install, r"[0-9a-f]{64}")
        self.assertIn("refusing to install unverified", self.install)
        download = self.install.index('"${base_url}/${asset}" -o "${tmpdir}/${asset}"')
        verify = self.install.index("sha256sum -c")
        extract = self.install.index('unzip -q "${tmpdir}/${asset}"')
        self.assertLess(download, verify)
        self.assertLess(verify, extract)

    def test_zip_layout_and_traversal_guards(self):
        self.assertIn("missing index.html/config.json", self.install)
        self.assertIn("refusing to deploy", self.install)
        self.assertIn("parent-traversing", self.install)
        # The live tree is only touched after extraction checks pass.
        extract = self.install.index('unzip -q "${tmpdir}/${asset}"')
        swap = self.install.index(".bulwark-mail.new")
        self.assertLess(extract, swap)

    def test_config_preserved_across_update(self):
        self.assertIn("for keep in config.json policy.json", self.install)
        preserve = self.install.index("for keep in config.json policy.json")
        stop = self.install.index("systemctl stop nginx")
        self.assertLess(preserve, stop)

    def test_static_nginx_deployment(self):
        self.assertIn("root /opt/bulwark-mail;", self.install)
        self.assertIn("listen 80;", self.install)
        # Deep-link surface rewrite mirrors upstream nginx.conf.example.
        self.assertIn("(?<locale>[a-zA-Z-]+)", self.install)
        self.assertIn("(?<surface>mail|calendar|contacts|files|settings", self.install)
        self.assertIn("/$locale/$surface/index.html", self.install)
        self.assertIn("default_type application/manifest+json;", self.install)
        self.assertIn("max-age=31536000, immutable", self.install)
        self.assertIn("X-Content-Type-Options nosniff", self.install)
        self.assertIn("connect-src 'self' *", self.install)

    def test_jmap_config_written_with_jq_and_https_only(self):
        self.assertIn("var_bulwark_mail_jmap_server_url", self.install)
        self.assertRegex(self.install, r"\^https://\[A-Za-z0-9\.\-\]\+")
        self.assertIn(".jmapServerUrl = $url", self.install)
        self.assertIn("Invalid var_bulwark_mail_jmap_server_url", self.install)
        # No Node runtime and no build step in the static deployment.
        self.assertNotIn("npm ", self.install)
        self.assertNotIn("node ", self.install)

    def test_update_flow_targets_upstream_repo(self):
        self.assertIn(
            'check_for_gh_release "bulwark-mail" "bulwarkmail/webmail"',
            self.ct,
        )
        self.assertIn(
            '$STD /usr/local/bin/bulwark-mail-update "${CHECK_UPDATE_RELEASE}"',
            self.ct,
        )

    def test_exported_vars_reach_installer(self):
        self.assertIn(
            'export var_bulwark_mail_version="${var_bulwark_mail_version:-}"',
            self.ct,
        )
        self.assertIn(
            'export var_bulwark_mail_jmap_server_url="${var_bulwark_mail_jmap_server_url:-}"',
            self.ct,
        )

    def test_no_banner_or_agent_ready(self):
        for text, name in ((self.ct, "ct"), (self.install, "install")):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotRegex(text, r"(?m)^\s*#.*(ASCII|banner art)", name)
            self.assertNotIn("/home/", text, name)
            self.assertNotIn("NOSONAR", text, name)

    def test_zip_names_listed_without_date_parsing(self):
        # Debian unzip builds use year-first (DF_YMD) dates under
        # `unzip -l`; a month-first date regex then yields an empty
        # listing for a valid archive. Entry names must come from
        # `unzip -Z1` (filename-only mode), never from parsed dates.
        self.assertIn('unzip -Z1 "${tmpdir}/${asset}"', self.install)
        self.assertNotIn("listing.txt", self.install)
        self.assertNotRegex(
            self.install,
            r"\$2 ~ /\^\[0-9\]\[0-9\]-\[0-9\]\[0-9\]",
        )

    def test_installed_version_marker_written_after_swap(self):
        # check_for_gh_release compares against ${HOME}/.bulwark-mail;
        # without the marker every update redeploys the same release.
        # The write must come after the webroot swap so a failed deploy
        # leaves the previous marker (and retries next time).
        marker = self.install.index(
            'printf \'%s\\n\' "${tag}" >"${HOME}/.bulwark-mail"'
        )
        swap = self.install.index('mv "${parent}/.bulwark-mail.new" /opt/bulwark-mail')
        self.assertLess(swap, marker)

    def test_failed_swap_restores_previous_webroot(self):
        # SIGTERM between moving the live webroot aside and moving the
        # new tree in must restore .bulwark-mail.old before nginx
        # restarts; the backup is removed only after a completed swap.
        self.assertIn("swap_completed=0", self.install)
        self.assertIn("swap_completed=1", self.install)
        restore = self.install.index(
            'mv "${parent}/.bulwark-mail.old" /opt/bulwark-mail 2>/dev/null || true'
        )
        restart = self.install.index("systemctl start nginx 2>/dev/null || true")
        self.assertLess(restore, restart)
        self.assertIn("trap cleanup_update EXIT", self.install)
        self.assertNotIn("restart_stopped_service", self.install)

    def test_updater_serialized_with_flock(self):
        # Overlapping updaters share .new/.old paths; the lock must be
        # taken before staging (which deletes .new) and held through
        # the swap, or one run can commit another run's defaults.
        lock = self.install.index("flock 9")
        staging = self.install.index('rm -rf "${parent}/.bulwark-mail.new"')
        preserve = self.install.index("for keep in config.json policy.json")
        self.assertLess(lock, staging)
        self.assertLess(staging, preserve)
        self.assertIn('exec 9>"/run/bulwark-mail-update.lock"', self.install)

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


class BulwarkMailCatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def _editor_os_names(self) -> set[str]:
        text = SITE_CONFIG.read_text(encoding="utf-8")
        return set(re.findall(r'\{\s*\n\s*name:\s*"([^"]+)"', text))

    def test_catalog_identity(self):
        self.assertEqual(self.data["slug"], "bulwark-mail")
        self.assertEqual(self.data["name"], "Bulwark Mail")
        self.assertEqual(self.data["type"], "ct")
        self.assertTrue(self.data["updateable"])
        self.assertFalse(self.data["privileged"])
        self.assertEqual(self.data["config_path"], "/opt/bulwark-mail/config.json")
        self.assertEqual(self.data["interface_port"], 80)

    def test_catalog_resources_match_ct_defaults(self):
        resources = self.data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertIn(resources["os"], self._editor_os_names())
        self.assertEqual(resources["version"], "13")
        self.assertEqual(
            (resources["cpu"], resources["ram"], resources["hdd"]),
            (1, 512, 5),
        )
        self.assertEqual(
            self.data["install_methods"][0]["script"], "ct/bulwark-mail.sh"
        )

    def test_catalog_documents_stalwart_and_cors_setup(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("Stalwart", notes)
        self.assertIn("usePermissiveCors", notes)
        self.assertIn("jmapServerUrl", notes)
        self.assertIn("Bulwark Lite", notes)


if __name__ == "__main__":
    unittest.main()
