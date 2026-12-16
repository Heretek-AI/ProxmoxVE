#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #988 (Appsmith).

The embedded ``appsmith-update`` heredoc in install/appsmith-install.sh
is driven in the shared updater sandbox (_updater_harness.py) with
systemctl/docker/curl stubbed and /opt/appsmith rewritten into a fake
rootfs. Covered, one scenario per thread:

* PRRT_kwDOT3k7I87EuztJ (install:264): the health probe ran
  ``timeout 30 compose exec ...`` but ``compose`` is a bash function and
  timeout(1) cannot invoke it (exit 127), so every probe failed.
* PRRT_kwDOT3k7I87EuztO (install:316): same-version + inactive was
  reported as "intentionally stopped" even when the unit was in a
  failed state left by a previous failed update (target pin installed,
  service never started) — a false success on retry. Failed-update
  exits must also restore the old pin instead of stranding the target.
* PRRT_kwDOT3k7I87EuztW (install:386): updating the version of a
  deliberately stopped stack started it via a bare ``compose up -d``;
  a stopped stack must stay stopped (pin/image only).
* PRRT_kwDOT3k7I87Euztf (install:397): readiness-failure cleanup was
  ``systemctl stop || compose stop``; stopping an inactive unit
  succeeds as a no-op, so Compose containers started outside systemd
  kept running while the updater claimed the stack was stopped.
  Compose cleanup must run explicitly and the stopped claim must only
  be made when cleanup actually succeeded.

The preserved invariants (digest pin, fail-closed ${VAR:?} Compose
interpolation, ALL_CAPS VAR_APPSMITH_* names, scheme-less banner) are
asserted statically in PreservedInvariantsTests.
"""

from __future__ import annotations

import shlex
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import UpdaterSandbox, extract_heredoc  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_APPSMITH = REPO_ROOT / "install" / "appsmith-install.sh"
CT_APPSMITH = REPO_ROOT / "ct" / "appsmith.sh"

OLD_VERSION = "v2.8.1"
NEW_VERSION = "v2.9.0"
OLD_DIGEST = "sha256:" + "c" * 64
NEW_DIGEST = "sha256:" + "a" * 64
ENV_CONTENT = (
    f"APPSMITH_VERSION={OLD_VERSION}\n"
    f"APPSMITH_DIGEST={OLD_DIGEST}\n"
    "APPSMITH_ENCRYPTION_PASSWORD=test-password-1234567890\n"
    "APPSMITH_ENCRYPTION_SALT=test-salt-1234567890\n"
)
NEW_ENV_CONTENT = ENV_CONTENT.replace(OLD_VERSION, NEW_VERSION).replace(
    OLD_DIGEST, NEW_DIGEST
)
COMPOSE_CONTENT = (
    "services:\n"
    "  appsmith:\n"
    "    image: appsmith/appsmith-ce:${APPSMITH_VERSION}@${APPSMITH_DIGEST}\n"
)
INACTIVE = [{"match": "is-active", "exit": 3, "stdout": "inactive\n"}]
NOT_FAILED = [{"match": "is-failed", "exit": 1}]
FAILED = [{"match": "is-failed", "exit": 0}]


def curl_rules():
    return [
        {"match": "auth.docker.io", "stdout": '{"token":"test-token"}'},
        {
            "match": "registry-1.docker.io",
            "stdout": f"docker-content-digest: {NEW_DIGEST}\n",
        },
    ]


class AppsmithUpdateCr988Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not all(shutil.which(t) for t in ("bash", "jq", "sort", "sed", "timeout")):
            raise unittest.SkipTest(
                "requires bash, jq, sort, sed, timeout on host PATH"
            )
        cls.raw_updater = extract_heredoc(
            INSTALL_APPSMITH.read_text(encoding="utf-8"), "-update"
        )

    def make_sandbox(self, *, date_step: int = 301) -> UpdaterSandbox:
        # date_step bounds every wait_for_ready poll loop in a few
        # iterations (sleep is a no-op stub); 0 would spin on real time.
        sb = UpdaterSandbox("appsmith", app_display="Appsmith", date_step=date_step)
        self.addCleanup(sb.cleanup)
        sb.write_rootfs("opt/appsmith/.env", ENV_CONTENT, mode=0o600)
        sb.write_rootfs("opt/appsmith/docker-compose.yml", COMPOSE_CONTENT)
        return sb

    def run_update(
        self,
        sb: UpdaterSandbox,
        version: str,
        *,
        systemctl_rules=None,
        docker_rules=None,
        with_curl: bool = False,
    ):
        sb.set_rules("curl", curl_rules() if with_curl else [])
        if systemctl_rules is not None:
            sb.set_rules("systemctl", systemctl_rules)
        if docker_rules is not None:
            sb.set_rules("docker", docker_rules)
        driver = sb.write_driver(
            sb.rewrite(self.raw_updater),
            call="",
            preamble=f"#!/usr/bin/env bash\nset -- {shlex.quote(version)}\n",
        )
        return sb.run(driver)

    def env_path(self, sb: UpdaterSandbox) -> Path:
        return sb.rootfs_path("opt/appsmith/.env")

    def assert_exit_code(self, sb: UpdaterSandbox, result, expected: int) -> None:
        self.assertEqual(
            result.returncode,
            expected,
            f"stdout/stderr:\n{result.stdout}{result.stderr}\n{sb.calls_text()}",
        )

    # -- PRRT_kwDOT3k7I87EuztJ: timeout must exec a program, not a function --
    def test_health_probe_runs_docker_compose_under_timeout(self):
        sb = self.make_sandbox()
        result = self.run_update(sb, OLD_VERSION)
        self.assert_exit_code(sb, result, 0)
        self.assertIn("already installed and healthy", result.stdout)
        self.assertGreaterEqual(sb.find_call("healthcheck.sh", name="docker"), 0)
        sb.assert_no_calls("restart appsmith")

    def test_active_upgrade_succeeds_when_probe_passes(self):
        sb = self.make_sandbox()
        result = self.run_update(sb, NEW_VERSION, with_curl=True)
        self.assert_exit_code(sb, result, 0)
        sb.assert_call_order(" pull", "restart appsmith", "healthcheck.sh")
        sb.assert_file_preserved(self.env_path(sb), NEW_ENV_CONTENT, 0o600)
        sb.assert_no_calls(" stop", name="docker")

    # -- PRRT_kwDOT3k7I87EuztO: failed != deliberately stopped --------------
    def test_same_version_deliberately_stopped_stays_stopped(self):
        sb = self.make_sandbox()
        result = self.run_update(sb, OLD_VERSION, systemctl_rules=INACTIVE + NOT_FAILED)
        self.assert_exit_code(sb, result, 0)
        self.assertIn("intentionally stopped; not started", result.stdout)
        sb.assert_no_calls("restart appsmith")
        sb.assert_no_calls(" up -d")

    def test_same_version_failed_unit_is_restarted_not_reported_success(self):
        sb = self.make_sandbox()
        result = self.run_update(sb, OLD_VERSION, systemctl_rules=INACTIVE + FAILED)
        self.assert_exit_code(sb, result, 0)
        self.assertNotIn("intentionally stopped", result.stdout)
        self.assertIn("already installed and healthy", result.stdout)
        self.assertGreaterEqual(sb.find_call("restart appsmith"), 0)

    def test_same_version_failed_unit_never_healthy_exits_nonzero(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            OLD_VERSION,
            systemctl_rules=INACTIVE + FAILED,
            docker_rules=[{"match": "healthcheck.sh", "exit": 1}],
        )
        self.assert_exit_code(sb, result, 1)
        self.assertGreaterEqual(sb.find_call("restart appsmith"), 0)

    def test_restart_failure_restores_old_pin(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            NEW_VERSION,
            with_curl=True,
            systemctl_rules=[{"match": "restart appsmith", "exit": 1}],
        )
        self.assert_exit_code(sb, result, 1)
        # The target pin must not be stranded by a failed start: a retry
        # of the same target re-enters the upgrade path.
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o600)
        self.assertGreaterEqual(sb.find_call(" stop", name="docker"), 0)

    # -- PRRT_kwDOT3k7I87EuztW: stopped stack stays stopped on upgrade -----
    def test_upgrade_of_stopped_stack_updates_pin_without_starting(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            NEW_VERSION,
            with_curl=True,
            systemctl_rules=INACTIVE + NOT_FAILED,
        )
        self.assert_exit_code(sb, result, 0)
        self.assertIn("remains stopped", result.stdout)
        sb.assert_file_preserved(self.env_path(sb), NEW_ENV_CONTENT, 0o600)
        sb.assert_no_calls(" up -d")
        sb.assert_no_calls("restart appsmith")
        self.assertEqual(sb.find_call("healthcheck.sh", name="docker"), -1)

    # -- PRRT_kwDOT3k7I87Euztf: compose cleanup independent of unit stop ---
    def test_readiness_failure_stops_compose_containers_and_restores_pin(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            NEW_VERSION,
            with_curl=True,
            docker_rules=[{"match": "healthcheck.sh", "exit": 1}],
        )
        self.assert_exit_code(sb, result, 1)
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o600)
        self.assertGreaterEqual(sb.find_call("stop appsmith", name="systemctl"), 0)
        self.assertGreaterEqual(sb.find_call(" stop", name="docker"), 0)
        sb.assert_call_order("restart appsmith", " stop")
        self.assertIn("the stack was stopped", result.stdout + result.stderr)

    def test_readiness_failure_cleanup_failure_does_not_claim_stopped(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            NEW_VERSION,
            with_curl=True,
            docker_rules=[
                {"match": " stop", "exit": 1},
                {"match": "healthcheck.sh", "exit": 1},
            ],
        )
        self.assert_exit_code(sb, result, 1)
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o600)
        self.assertGreaterEqual(sb.find_call(" stop", name="docker"), 0)
        combined = result.stdout + result.stderr
        self.assertNotIn("the stack was stopped", combined)
        self.assertIn("may still be running", combined)


class PreservedInvariantsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_APPSMITH.read_text(encoding="utf-8")
        cls.ct = CT_APPSMITH.read_text(encoding="utf-8")
        cls.updater = extract_heredoc(cls.install, "-update")

    def test_embedded_updater_is_valid_bash(self):
        result = subprocess.run(
            ["bash", "-n"], input=self.updater, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_health_probe_uses_executable_under_timeout(self):
        self.assertNotIn("timeout 30 compose exec", self.install)
        self.assertIn(
            "timeout 30 docker compose -p appsmith --project-directory "
            '/opt/appsmith -f "${compose_file}" exec',
            self.install,
        )

    def test_digest_pin_and_fail_closed_interpolation_preserved(self):
        self.assertIn(
            'APPSMITH_PINNED_DIGEST="sha256:'
            '2a15f4f9ade46a3da4882bc92b9c54f50d0899aeeae6e28164c2b3bee47975ce"',
            self.install,
        )
        self.assertIn(
            "${APPSMITH_ENCRYPTION_PASSWORD:?APPSMITH_ENCRYPTION_PASSWORD "
            "must be set in /opt/appsmith/.env}",
            self.install,
        )
        self.assertIn(
            "${APPSMITH_ENCRYPTION_SALT:?APPSMITH_ENCRYPTION_SALT "
            "must be set in /opt/appsmith/.env}",
            self.install,
        )

    def test_var_appsmith_names_stay_all_caps_and_banner_scheme_less(self):
        combined = self.install + self.ct
        self.assertNotIn("var_appsmith", combined)
        self.assertNotIn("Var_Appsmith", combined)
        for name in (
            "VAR_APPSMITH_VERSION",
            "VAR_APPSMITH_ENCRYPTION_PASSWORD",
            "VAR_APPSMITH_ENCRYPTION_SALT",
        ):
            self.assertIn(f"export {name}=", self.ct)
        self.assertIn("${IP}:8080", self.ct)
        self.assertNotIn("http://${IP}", self.ct)


if __name__ == "__main__":
    unittest.main()
