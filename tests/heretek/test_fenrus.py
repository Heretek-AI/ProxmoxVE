#!/usr/bin/env python3
"""Regression tests for the Fenrus LXC installer (issue #651).

Pins the lessons from the NATS/Keto PRs: the build helper must publish
and verify the staging output *before* it stops the running service,
the install must not break the core exit trap, the health checks must
be time-bounded, the publish step must copy the Apps tree that
`dotnet publish` omits (Fenrus will not start without it), and the
catalog must document the first-run behaviour (no default user, the
first registered user becomes admin) and the data directory holding
the LiteDB database plus its encryption key.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "fenrus.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "fenrus-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "fenrus.json"

EXPECTED_COMMIT = "ec75b75d26d80f2dac6ad636ba0ce8f5356a1656"


def _update_function(text: str) -> str:
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start:end]


def _build_helper(text: str) -> str:
    start = text.index("#!/usr/bin/env bash\n# Builds a Fenrus commit")
    end = text.index("\nEOF2\n", start)
    return text[start:end]


class FenrusTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = _update_function(cls.ct)
        cls.helper = _build_helper(cls.install)

    def test_ct_first_lines_are_fixed_heretek_pattern(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("/refs/heads/main}", lines[1])
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("# shellcheck source=/dev/null", lines[3])
        self.assertIn("community-scripts/core/main", lines[4])

    def test_install_pins_upstream_commit(self) -> None:
        self.assertIn(f'FENRUS_COMMIT="{EXPECTED_COMMIT}"', self.install)
        self.assertIn("dotnet-sdk-10.0", self.install)
        self.assertIn("packages.microsoft.com/debian/13/prod/", self.install)

    def test_helper_builds_and_verifies_before_touching_service(self) -> None:
        publish = self.helper.index("dotnet publish -c Release")
        guard = self.helper.index("publish output is incomplete")
        stop = self.helper.index('systemctl stop "$SERVICE"')
        swap = self.helper.index('cp -a "$STAGE/." "$INSTALL_DIR/"')
        start = self.helper.index('systemctl start "$SERVICE"')
        self.assertLess(publish, guard)
        self.assertLess(guard, stop)
        self.assertLess(stop, swap)
        self.assertLess(swap, start)

    def test_helper_copies_apps_tree_publish_omits(self) -> None:
        self.assertIn('cp -r "$SRC/Apps" "$STAGE/Apps"', self.helper)
        self.assertIn('"$STAGE/Apps/Smart"', self.helper)
        self.assertIn('"$STAGE/wwwroot/js"', self.helper)
        self.assertIn("dotnet publish", self.helper)

    def test_helper_preserves_data_directory(self) -> None:
        # The swap copies publish output only; data/ is (re)created and
        # chowned after the swap, never deleted before it.
        swap = self.helper.index('cp -a "$STAGE/." "$INSTALL_DIR/"')
        mkdir_data = self.helper.index('mkdir -p "$INSTALL_DIR/data"', swap)
        chown_data = self.helper.index(
            'chown -R fenrus:fenrus "$INSTALL_DIR/data"', mkdir_data
        )
        self.assertLess(swap, mkdir_data)
        self.assertLess(mkdir_data, chown_data)
        self.assertNotIn('rm -rf "$INSTALL_DIR/data"', self.helper)

    def test_helper_validates_commit_and_supports_latest(self) -> None:
        self.assertIn("--latest", self.helper)
        self.assertIn("refs/heads/master", self.helper)
        self.assertIn("^[0-9a-f]{40}$", self.helper)
        self.assertIn("--depth 1", self.helper)

    def test_update_checks_latest_before_building(self) -> None:
        latest = self.update.index("fenrus-build --latest")
        build = self.update.index('/usr/local/bin/fenrus-build "$LATEST"')
        self.assertLess(latest, build)
        self.assertIn(".fenrus-commit", self.update)
        self.assertIn("already at the latest commit", self.update)
        # The update never stops the service itself; the helper does
        # that only after a successful build.
        self.assertNotIn("systemctl stop", self.update)

    def test_install_bounds_health_check(self) -> None:
        self.assertIn("FENRUS_HEALTH_DEADLINE=$((SECONDS + 30))", self.install)
        self.assertIn("--connect-timeout 2", self.install)
        self.assertIn('--max-time "${FENRUS_CURL_MAX_TIME}"', self.install)
        self.assertIn("http://127.0.0.1:3000/", self.install)
        self.assertIn("if ((FENRUS_TIME_LEFT <= 0)); then", self.install)

    def test_install_preserves_core_exit_trap(self) -> None:
        # The installer process itself must not replace the core
        # on_exit handler; the build helper runs as its own process,
        # so its trap (cleaning its staging dir) is fine and expected.
        outside_helper = self.install.replace(self.helper, "")
        self.assertNotIn("trap '", outside_helper)
        self.assertNotIn("trap - EXIT", outside_helper)
        self.assertIn("trap 'rm -rf \"$WORK\"' EXIT", self.helper)

    def test_unit_runs_unprivileged_on_port_3000(self) -> None:
        self.assertIn("User=fenrus", self.install)
        self.assertIn("WorkingDirectory=/opt/fenrus", self.install)
        self.assertIn(
            "ExecStart=/usr/bin/dotnet /opt/fenrus/Fenrus.dll --urls=http://+:3000",
            self.install,
        )
        self.assertIn("ReadWritePaths=/opt/fenrus/data", self.install)
        self.assertIn("ProtectSystem=full", self.install)

    def test_no_plaintext_downloads_or_curl_pipe(self) -> None:
        for text in (self.ct, self.install):
            self.assertNotIn("curl -s http://", text)
            self.assertNotIn("| bash", text)
            self.assertNotIn("|bash", text)
        self.assertIn("https://github.com/revenz/Fenrus.git", self.install)

    def test_catalog_documents_first_run_and_data_dir(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertEqual(catalog["slug"], "fenrus")
        self.assertEqual(catalog["interface_port"], 3000)
        self.assertEqual(catalog["categories"], [10])
        self.assertIsNone(catalog["default_credentials"]["username"])
        self.assertIsNone(catalog["default_credentials"]["password"])
        self.assertEqual(
            catalog["install_methods"][0]["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 10, "os": "Debian", "version": "13"},
        )
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("no default user", notes)
        self.assertIn("becomes the administrator", notes)
        self.assertIn("/opt/fenrus/data", notes)
        self.assertIn("Fenrus.db", notes)
        self.assertIn("encryptionkey.txt", notes)
        self.assertIn("plain HTTP", notes)
        self.assertIn(EXPECTED_COMMIT, catalog["description"])

    def test_build_failure_message_does_not_claim_running(self) -> None:
        # The helper may fail to restart the restored service, so the
        # ct failure path must not claim the previous version is
        # running; it must direct the operator to check service state.
        self.assertNotIn("left or restored running", self.ct)
        self.assertNotIn("previous version was left", self.ct)
        self.assertIn("check the service state", self.ct)
        self.assertIn("systemctl status fenrus", self.ct)

    def test_helper_health_check_inside_transaction_before_commit(self) -> None:
        # Health validation lives in the helper's deployment
        # transaction: the PREV snapshot is taken, the new build is
        # started, then HTTP health is probed, and only on success is
        # the new commit recorded. A health failure flips DEPLOY_OK
        # so the rollback below restores the previous files.
        snapshot = self.helper.index('PREV="$WORK/prev-app"')
        start = self.helper.index('systemctl start "$SERVICE" || DEPLOY_OK=0')
        health = self.helper.index(
            'curl -fsS --connect-timeout 2 --max-time "${FENRUS_HELPER_CURL_MAX}" "http://127.0.0.1:3000/"'
        )
        rollback_gate = self.helper.index('if [[ "$DEPLOY_OK" -ne 1 ]]; then')
        # Match the complete successful-commit write, not the
        # "$PREV_COMMIT" restore inside the rollback block: both end
        # with >"$INSTALL_DIR/.fenrus-commit", so searching that suffix
        # from `health` finds the rollback restore and would still
        # pass if the successful write moved before the health check.
        commit_write = 'printf \'%s\\n\' "$COMMIT" >"$INSTALL_DIR/.fenrus-commit"'
        self.assertEqual(self.helper.count(commit_write), 1)
        commit = self.helper.index(commit_write)
        prev_restore = self.helper.index(
            'printf \'%s\\n\' "$PREV_COMMIT" >"$INSTALL_DIR/.fenrus-commit"'
        )
        self.assertLess(snapshot, start)
        self.assertLess(start, health)
        self.assertLess(health, rollback_gate)
        # The rollback restore sits inside the rollback block, and the
        # successful-commit write follows the whole block.
        self.assertLess(rollback_gate, prev_restore)
        self.assertLess(prev_restore, commit)
        self.assertLess(rollback_gate, commit)
        health_block = self.helper[health:rollback_gate]
        self.assertIn("DEPLOY_OK=0", health_block)
        self.assertIn("did not become healthy", health_block)

    def test_helper_stops_installed_unit_even_when_activating(self) -> None:
        # A unit waiting in RestartSec is "activating", not "active":
        # the pre-copy stop must key on the installed unit file (and
        # require success), while WAS_ACTIVE (which now also counts
        # activating) stays separate for the rollback restart.
        self.assertIn("activating", self.helper)
        self.assertIn(
            'if [[ -f "$SERVICE_FILE" ]]; then\n  if ! systemctl stop "$SERVICE"; then',
            self.helper,
        )
        self.assertNotIn(
            'if [[ "$WAS_ACTIVE" -eq 1 ]]; then\n  if ! systemctl stop',
            self.helper,
        )
        stop = self.helper.index('systemctl stop "$SERVICE"')
        swap = self.helper.index('cp -a "$STAGE/." "$INSTALL_DIR/"')
        self.assertLess(stop, swap)

    def test_already_current_path_keeps_startup_and_health_checks(self) -> None:
        already = self.update.index("already at the latest commit")
        healthy_wait = self.update.index("Waiting for Fenrus to become healthy")
        self.assertLess(already, healthy_wait)
        self.assertIn("systemctl start fenrus", self.update)

    def test_scripts_syntax_catalog_json_and_helper_syntax(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")
        with tempfile.TemporaryDirectory() as tmp:
            helper_path = Path(tmp) / "fenrus-build"
            helper_path.write_text(self.helper + "\n", encoding="utf-8")
            result = subprocess.run(
                ["bash", "-n", str(helper_path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"fenrus-build: {result.stderr}")

    def test_ct_footer_scheme_less_and_no_repeated_empty_literal(self) -> None:
        # Sonar shell:S5332: Fenrus serves plain HTTP on 3000, so the
        # footer address is printed scheme-less; the loopback health
        # probes in ct/install stay exempt and unchanged. Sonar
        # shell:S1192: the footer is built as one printf -v string
        # with CL_RESET hoisted, so no empty string literal repeats.
        self.assertNotIn("http://${IP}:3000", self.ct)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("%s%s%s%s:3000%s", self.ct)
        self.assertIn("http://127.0.0.1:3000/", self.ct)
        self.assertIn("http://127.0.0.1:3000/", self.install)
        self.assertNotIn("NOSONAR", self.ct)

    def test_ct_resources_match_catalog(self) -> None:
        for line in (
            'var_cpu="${var_cpu:-2}"',
            'var_ram="${var_ram:-2048}"',
            'var_disk="${var_disk:-10}"',
            'var_os="${var_os:-debian}"',
            'var_version="${var_version:-13}"',
            'var_unprivileged="${var_unprivileged:-1}"',
        ):
            self.assertIn(line, self.ct)


if __name__ == "__main__":
    unittest.main()
