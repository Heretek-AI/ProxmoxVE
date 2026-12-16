#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #1008 (Saleor).

Verified at HEAD e6c923b (pre-fix) against the live thread bodies:

* PRRT_kwDOT3k7I87EznAz (install:321): ``PUBLIC_URL`` was never
  written, so Saleor 3.23.54 seeded product-media URLs from the Site
  domain (``localhost:8000``) instead of the configured API origin.
  The shared .env must carry ``PUBLIC_URL=${SALEOR_API_ORIGIN}``.
* PRRT_kwDOT3k7I87EznA4 (install:322): ``ALLOWED_CLIENT_HOSTS`` was
  never written, so password-reset redirects built from the
  dashboard origin failed validation. It must be generated from the
  validated dashboard host (distinct from ALLOWED_HOSTS).
* PRRT_kwDOT3k7I87EznA6 (install:727): the updater saved the new
  pins before migrating; a SIGKILL there left matching pins and a
  stopped service, and a retry reported success without resuming.
  An update-in-progress marker must be persisted before the service
  is stopped, cleared only after readiness succeeds, and a
  matching-pin retry with the marker present must resume (migrate +
  restart + readiness) instead of no-oping - while a completed,
  deliberately stopped install (no marker) stays a no-op.
* PRRT_kwDOT3k7I87EznA8 (e2e_waivers.json:655): the waiver claimed
  the harness caps Saleor at 1 GB RAM / 8 GB disk. run-ct-test.sh
  instead derives sizing from the script defaults floored/capped
  (RAM cap 8192 MB, disk cap 32 GB), so ct/saleor.sh's declared
  8192 MB / 25 GB fits exactly - no resource mismatch. The waiver
  text (registry + catalog note, verbatim) must drop the resource
  rationale, keep the "E2E waiver" marker and the triple-nesting
  limitation, and name the registry as the source of truth.

Preserved invariants asserted statically: ALL_CAPS ``VAR_SALEOR_*``
names, scheme-less ``*_DISPLAY`` forms built at the origin branches
(Sonar clear-text taint - the fallback ``http://`` origin assignment
must never be joined into a display string), digest pins, and the
generated-secret flow (never the upstream shipped defaults).
"""

from __future__ import annotations

import json
import shlex
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import UpdaterSandbox, extract_heredoc  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "saleor-install.sh"
CT = REPO_ROOT / "ct" / "saleor.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "saleor.json"
REGISTRY = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"

OLD_API = "3.23.54"
OLD_DASHBOARD = "3.23.47"
NEW_API = "3.24.0"
NEW_DASHBOARD = "3.24.1"
OLD_API_DIGEST = "sha256:" + "c" * 64
OLD_DASHBOARD_DIGEST = "sha256:" + "d" * 64
NEW_API_DIGEST = "sha256:" + "a" * 64
NEW_DASHBOARD_DIGEST = "sha256:" + "b" * 64

ENV_TEMPLATE = (
    "SALEOR_API_VERSION={api}\n"
    "SALEOR_API_DIGEST={api_digest}\n"
    "SALEOR_DASHBOARD_VERSION={dashboard}\n"
    "SALEOR_DASHBOARD_DIGEST={dashboard_digest}\n"
    "SECRET_KEY=test-secret-key-not-real\n"
    "POSTGRES_PASSWORD=test-postgres-password\n"
)
COMPOSE_CONTENT = "services:\n  api:\n    image: ghcr.io/saleor/saleor:${SALEOR_API_VERSION}@${SALEOR_API_DIGEST}\n"

MARKER_REL = "opt/saleor/.update-in-progress"
INACTIVE = [{"match": "is-active", "exit": 3}]


def env_content(
    api: str, api_digest: str, dashboard: str, dashboard_digest: str
) -> str:
    return ENV_TEMPLATE.format(
        api=api,
        api_digest=api_digest,
        dashboard=dashboard,
        dashboard_digest=dashboard_digest,
    )


def curl_rules():
    # Token rule first (the token URL also embeds the repo scope);
    # it fires exactly once per digest resolution (2x total).
    return [
        {"match": "ghcr.io/token", "stdout": '{"token":"test-token"}', "times": 2},
        {
            "match": "saleor/saleor-dashboard/manifests/",
            "stdout": f"docker-content-digest: {NEW_DASHBOARD_DIGEST}\n",
        },
        {
            "match": "saleor/saleor/manifests/",
            "stdout": f"docker-content-digest: {NEW_API_DIGEST}\n",
        },
    ]


class SaleorEnvStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")

    def test_public_url_written_from_api_origin(self):
        self.assertIn("PUBLIC_URL=${SALEOR_API_ORIGIN}", self.install)

    def test_allowed_client_hosts_from_validated_dashboard_host(self):
        self.assertIn('SALEOR_ALLOWED_CLIENT_HOSTS="localhost,127.0.0.1"', self.install)
        self.assertIn(
            "SALEOR_ALLOWED_CLIENT_HOSTS="
            '"${SALEOR_ALLOWED_CLIENT_HOSTS},${SALEOR_DASHBOARD_HOST}"',
            self.install,
        )
        self.assertIn(
            "ALLOWED_CLIENT_HOSTS=${SALEOR_ALLOWED_CLIENT_HOSTS}", self.install
        )

    def test_allowed_hosts_behavior_unchanged(self):
        self.assertIn('SALEOR_ALLOWED_HOSTS="localhost,127.0.0.1,api"', self.install)
        self.assertIn("ALLOWED_HOSTS=${SALEOR_ALLOWED_HOSTS}", self.install)

    def test_marker_lifecycle_static_order(self):
        # Marker persisted before the service is stopped ...
        create = self.install.index("printf 'API=%s\\nDASHBOARD=%s\\n'")
        stop = self.install.index("systemctl stop saleor", create)
        self.assertLess(create, stop)
        # ... tested in the matching-pin branch ...
        branch = self.install.index(
            'if [[ "${new_api_version}" == "${previous_api_version}"'
        )
        self.assertLess(
            branch, self.install.index('-f "${UPDATE_IN_PROGRESS_FILE}"', branch)
        )
        # ... and cleared only after the readiness probe succeeds in
        # the main update path.
        health = self.install.index("wait_for_health || {", stop)
        clear = self.install.index('rm -f "${UPDATE_IN_PROGRESS_FILE}"', health)
        self.assertLess(health, clear)

    def test_var_saleor_names_all_caps(self):
        combined = self.install + self.ct
        self.assertNotIn("var_saleor", combined)
        for name in (
            "VAR_SALEOR_URL",
            "VAR_SALEOR_API_URL",
            "VAR_SALEOR_VERSION",
            "VAR_SALEOR_DASHBOARD_VERSION",
        ):
            self.assertIn(f"export {name}=", self.ct)

    def test_scheme_less_displays_preserved(self):
        # Sonar S5332 taint regression: displays are built at the
        # origin branches, scheme-less; never a joined http:// form.
        self.assertIn('SALEOR_DASHBOARD_DISPLAY="${saleor_ip}:9000/"', self.install)
        self.assertIn('SALEOR_API_DISPLAY="${saleor_ip}:8000/graphql/"', self.install)
        self.assertNotIn('SALEOR_DASHBOARD_DISPLAY="http://', self.install)
        self.assertNotIn('SALEOR_API_DISPLAY="http://', self.install)
        self.assertNotIn("http://${IP}", self.ct)

    def test_digest_pins_and_generated_secrets_preserved(self):
        self.assertIn(
            "SALEOR_API_DIGEST="
            '"sha256:90bebf9f0e881be0c0111719cff5852aa34fc50b84d873c4bdb30daee30d129b"',
            self.install,
        )
        self.assertIn(
            "SALEOR_DASHBOARD_DIGEST="
            '"sha256:19eb2f6bb231e5dea4c60efd6562a7c9bf53cfbfcf0b894ea0ee83e935624c74"',
            self.install,
        )
        self.assertIn("SECRET_KEY=${secret_key}", self.install)
        self.assertIn("POSTGRES_PASSWORD=${postgres_password}", self.install)
        # Only ports 8000/9000 are published.
        self.assertIn("SALEOR_API_PUBLISH=8000", self.install)
        self.assertIn("SALEOR_DASHBOARD_PUBLISH=9000", self.install)

    def test_updater_is_valid_bash(self):
        updater = extract_heredoc(self.install, "-update")
        result = subprocess.run(
            ["bash", "-n"], input=updater, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)


class SaleorWaiverTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.registry = json.loads(REGISTRY.read_text(encoding="utf-8"))
        cls.entries = [w for w in cls.registry["waivers"] if w["app"] == "saleor"]
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_exactly_one_saleor_waiver(self):
        self.assertEqual(len(self.entries), 1)

    def test_waiver_text_matches_catalog_verbatim(self):
        notes = [n["text"] for n in self.catalog["notes"] if "E2E waiver" in n["text"]]
        self.assertEqual(len(notes), 1)
        self.assertEqual(self.entries[0]["waiver_note"], notes[0])

    def test_no_resource_cap_rationale(self):
        note = self.entries[0]["waiver_note"]
        self.assertNotIn("caps test containers at 1 GB", note)
        self.assertNotIn("on resources alone", note)
        self.assertNotIn("lives in the PR body", note)

    def test_registry_named_as_source_of_truth(self):
        note = self.entries[0]["waiver_note"]
        self.assertTrue(note.startswith("E2E waiver"))
        self.assertIn("source of truth", note)
        self.assertIn("tests/heretek/e2e_waivers.json", note)
        self.assertIn("triple-nested", note)

    def test_sizing_derivation_matches_ct_defaults(self):
        ct = CT.read_text(encoding="utf-8")
        self.assertIn('var_ram="${var_ram:-8192}"', ct)
        self.assertIn('var_disk="${var_disk:-25}"', ct)


class SaleorUpdaterBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not all(shutil.which(t) for t in ("bash", "jq", "sort", "sed", "flock")):
            raise unittest.SkipTest("requires bash, jq, sort, sed, flock on host PATH")
        cls.raw_updater = extract_heredoc(
            INSTALL.read_text(encoding="utf-8"), "-update"
        )

    def make_sandbox(self, env: str, *, marker: str | None = None) -> UpdaterSandbox:
        sb = UpdaterSandbox("saleor", app_display="Saleor")
        self.addCleanup(sb.cleanup)
        sb.mkdir_rootfs("var/lock")
        sb.write_rootfs("opt/saleor/.env", env, mode=0o600)
        sb.write_rootfs("opt/saleor/docker-compose.yml", COMPOSE_CONTENT)
        if marker is not None:
            sb.write_rootfs(MARKER_REL, marker)
        return sb

    def run_update(
        self,
        sb: UpdaterSandbox,
        api: str,
        dashboard: str,
        *,
        systemctl_rules=None,
        docker_rules=None,
    ):
        sb.set_rules("curl", curl_rules())
        if systemctl_rules is not None:
            sb.set_rules("systemctl", systemctl_rules)
        if docker_rules is not None:
            sb.set_rules("docker", docker_rules)
        rewritten = sb.rewrite(
            self.raw_updater,
            extra={
                "/var/lock/saleor-update.lock": str(
                    sb.rootfs / "var/lock/saleor-update.lock"
                )
            },
        )
        driver = sb.write_driver(
            rewritten,
            call="",
            preamble=(
                "#!/usr/bin/env bash\n"
                f"set -- {shlex.quote(api)} {shlex.quote(dashboard)}\n"
            ),
        )
        return sb.run(driver)

    def assert_code(self, sb: UpdaterSandbox, result, expected: int) -> None:
        self.assertEqual(
            result.returncode,
            expected,
            f"stdout/stderr:\n{result.stdout}{result.stderr}\n{sb.calls_text()}",
        )

    def marker_path(self, sb: UpdaterSandbox) -> Path:
        return sb.rootfs_path(MARKER_REL)

    # PRRT...znA6: SIGKILL after pins saved, before migrate/restart.
    # The marker survives; the matching-pin retry must resume.
    def test_interrupted_update_resumes_on_matching_retry(self):
        env = env_content(NEW_API, NEW_API_DIGEST, NEW_DASHBOARD, NEW_DASHBOARD_DIGEST)
        sb = self.make_sandbox(
            env, marker=f"API={NEW_API}\nDASHBOARD={NEW_DASHBOARD}\n"
        )
        result = self.run_update(sb, NEW_API, NEW_DASHBOARD, systemctl_rules=INACTIVE)
        self.assert_code(sb, result, 0)
        out = result.stdout + result.stderr
        self.assertIn("interrupted", out)
        self.assertGreaterEqual(
            sb.find_call("manage.py migrate", name="docker"), 0, sb.calls_text()
        )
        self.assertGreaterEqual(sb.find_call("restart saleor"), 0, sb.calls_text())
        sb.assert_marker_absent(self.marker_path(sb))
        sb.assert_file_preserved(sb.rootfs_path("opt/saleor/.env"), env, 0o600)

    def test_completed_intentionally_stopped_is_noop(self):
        env = env_content(NEW_API, NEW_API_DIGEST, NEW_DASHBOARD, NEW_DASHBOARD_DIGEST)
        sb = self.make_sandbox(env)
        result = self.run_update(sb, NEW_API, NEW_DASHBOARD, systemctl_rules=INACTIVE)
        self.assert_code(sb, result, 0)
        self.assertIn("intentionally stopped; not started", result.stdout)
        sb.assert_no_calls("manage.py migrate")
        sb.assert_no_calls("restart saleor")
        sb.assert_marker_absent(self.marker_path(sb))

    def test_successful_update_clears_marker_and_moves_pins(self):
        sb = self.make_sandbox(
            env_content(OLD_API, OLD_API_DIGEST, OLD_DASHBOARD, OLD_DASHBOARD_DIGEST)
        )
        result = self.run_update(sb, NEW_API, NEW_DASHBOARD)
        self.assert_code(sb, result, 0)
        sb.assert_call_order(
            " pull", "stop saleor", "manage.py migrate", "restart saleor"
        )
        sb.assert_file_preserved(
            sb.rootfs_path("opt/saleor/.env"),
            env_content(NEW_API, NEW_API_DIGEST, NEW_DASHBOARD, NEW_DASHBOARD_DIGEST),
            0o600,
        )
        sb.assert_marker_absent(self.marker_path(sb))

    def test_failed_migrate_keeps_marker_and_restores_pins(self):
        sb = self.make_sandbox(
            env_content(OLD_API, OLD_API_DIGEST, OLD_DASHBOARD, OLD_DASHBOARD_DIGEST)
        )
        result = self.run_update(
            sb,
            NEW_API,
            NEW_DASHBOARD,
            docker_rules=[{"match": "manage.py migrate", "exit": 1}],
        )
        # The EXIT-trap rollback restores the old pins best-effort;
        # the in-progress marker must survive so a retry resumes or
        # reports the incomplete update instead of no-oping.
        self.assertTrue(self.marker_path(sb).exists(), sb.calls_text())
        sb.assert_file_preserved(
            sb.rootfs_path("opt/saleor/.env"),
            env_content(OLD_API, OLD_API_DIGEST, OLD_DASHBOARD, OLD_DASHBOARD_DIGEST),
            0o600,
        )
        self.assertIn(result.returncode, (0, 1))


if __name__ == "__main__":
    unittest.main()
