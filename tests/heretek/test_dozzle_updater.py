#!/usr/bin/env python3
"""Behavioral tests for the Dozzle updater in ``ct/dozzle.sh``.

Exemplar for the shared updater sandbox in ``_updater_harness.py``
(see that module's docstring for the API and the stubbing idioms it
standardizes from test_twitch_cr825 / test_ferron_update).

Why Dozzle: there is no ``ct/smtp4dev.sh`` (nor a smtp4dev test) in
this tree to port, while Dozzle ships a full-featured docker-compose
updater — resolve-latest-before-stop, downgrade refusal, pin backup,
rollback-on-pull/start/health failure, leftover-backup rerun guard —
with *no* pre-existing test file, so this adds coverage without
touching any existing assertions.

Production flow against the sandbox (``update_script()`` in
ct/dozzle.sh): read current ``DOZZLE_VERSION``/``DOZZLE_DOCKER_GID``
from ``/opt/dozzle/.env``; resolve the latest tag+digest from Docker
Hub (``curl | jq | sort -V``) *before* stopping anything; refuse
downgrades; then stop, back up ``.env`` to ``.env.pre-update``, write
the new pin, ``docker compose pull``, ``systemctl start``, poll the
web UI on 127.0.0.1:8080, and only then consume the pin backup. Any
failure after the backup rolls the previous pin back and re-probes
before consuming the backup.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import (  # noqa: E402
    UpdaterSandbox,
    extract_heredoc,
    extract_update_function,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_DOZZLE = REPO_ROOT / "ct" / "dozzle.sh"

OLD_VERSION = "v11.6.3"
NEW_VERSION = "v12.0.0"
OLD_DIGEST = "sha256:" + "c" * 64
NEW_DIGEST = "sha256:" + "a" * 64
DOCKER_GID = "999"
ENV_CONTENT = (
    f"DOZZLE_VERSION={OLD_VERSION}\n"
    f"DOZZLE_DIGEST={OLD_DIGEST}\n"
    f"DOZZLE_DOCKER_GID={DOCKER_GID}\n"
)
NEW_ENV_CONTENT = (
    f"DOZZLE_VERSION={NEW_VERSION}\n"
    f"DOZZLE_DIGEST={NEW_DIGEST}\n"
    f"DOZZLE_DOCKER_GID={DOCKER_GID}\n"
)
COMPOSE_CONTENT = "services:\n  dozzle:\n    image: amir20/dozzle:${DOZZLE_VERSION}\n"
SENTINEL_CONTENT = "USER-DATA-DO-NOT-TOUCH\n"


def hub_body(*tags: tuple[str, str]) -> str:
    return json.dumps(
        {"results": [{"name": name, "digest": digest} for name, digest in tags]}
    )


class ExtractorTests(unittest.TestCase):
    """Harness extraction helpers on synthetic samples."""

    def test_extract_update_function_handles_nested_braces_and_quotes(self):
        text = (
            "function update_script() {\n"
            '  inner() { echo "}"; }\n'
            "  inner\n"
            "}\n"
            "unrelated() { echo no; }\n"
        )
        body = extract_update_function(text)
        self.assertIn('inner() { echo "}"; }', body)
        self.assertTrue(body.rstrip().endswith("}"))
        self.assertNotIn("unrelated", body)

    def test_extract_heredoc_by_dest_marker(self):
        text = (
            "cat <<'EOF' >/usr/local/bin/someapp-update\n"
            "line one\n"
            "EOF\n"
            "cat <<'EOF' >/usr/local/bin/other\n"
            "nope\n"
            "EOF\n"
        )
        self.assertEqual(extract_heredoc(text, "-update"), "line one\n")

    def test_extract_missing_raises(self):
        with self.assertRaises(AssertionError):
            extract_update_function("function other() { :; }\n")
        with self.assertRaises(AssertionError):
            extract_heredoc("cat <<'EOF' >/tmp/x\nhi\nEOF\n", "-update")


class DozzleUpdaterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not all(shutil.which(t) for t in ("bash", "jq", "sort", "sed")):
            raise unittest.SkipTest("requires bash, jq, sort, sed on host PATH")
        cls.raw_function = extract_update_function(
            CT_DOZZLE.read_text(encoding="utf-8")
        )

    def make_sandbox(self, *, date_step: int = 0) -> UpdaterSandbox:
        sb = UpdaterSandbox("dozzle", app_display="Dozzle", date_step=date_step)
        self.addCleanup(sb.cleanup)
        sb.write_rootfs("opt/dozzle/.env", ENV_CONTENT, mode=0o640)
        sb.write_rootfs("opt/dozzle/docker-compose.yml", COMPOSE_CONTENT)
        sb.write_rootfs("opt/dozzle/data/sentinel.txt", SENTINEL_CONTENT, mode=0o600)
        return sb

    def run_update(self, sb: UpdaterSandbox, curl_rules, extra_rules=None):
        sb.set_rules("curl", curl_rules)
        for command, rules in (extra_rules or {}).items():
            sb.set_rules(command, rules)
        driver = sb.write_driver(sb.rewrite(self.raw_function))
        return sb.run(driver)

    def env_path(self, sb: UpdaterSandbox) -> Path:
        return sb.rootfs_path("opt/dozzle/.env")

    def backup_path(self, sb: UpdaterSandbox) -> Path:
        return sb.rootfs_path("opt/dozzle/.env.pre-update")

    # -- harness self-check --------------------------------------------------
    def test_run_uses_env_i_minimal_environment(self):
        sb = self.make_sandbox()
        os.environ["UPDATER_LEAK_PROBE"] = "leaked"
        self.addCleanup(lambda: os.environ.pop("UPDATER_LEAK_PROBE", None))
        driver = sb.write_driver(
            'echo "TMPDIR=$TMPDIR"\necho "HOME=$HOME"\n'
            'echo "PATH=$PATH"\necho "LEAK=${UPDATER_LEAK_PROBE:-absent}"\n',
            call="",
            preamble="#!/usr/bin/env bash\n",
        )
        result = sb.run(driver)
        sb.assert_exit(result, 0)
        out = result.stdout
        self.assertIn(f"TMPDIR={sb.tmpdir}", out)
        self.assertIn(f"HOME={sb.home}", out)
        self.assertIn("LEAK=absent", out)
        # host PATH (e.g. linuxbrew / user dirs) must not leak through
        self.assertTrue(out.splitlines()[2].startswith(f"PATH={sb.bin_dir}:"), out)

    # -- happy path ------------------------------------------------------------
    def test_success_updates_pin_after_probe_and_consumes_backup(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body(
                        (OLD_VERSION, OLD_DIGEST), (NEW_VERSION, NEW_DIGEST)
                    ),
                },
                {"match": "127.0.0.1:8080"},  # probe succeeds (default exit 0)
            ],
        )
        sb.assert_exit(result, 0)
        # Resolution precedes any stop; pull precedes start; probe last.
        sb.assert_stop_not_before("dozzle", "hub.docker.com")
        sb.assert_call_order(
            "hub.docker.com",
            "systemctl stop dozzle",
            " pull",
            "systemctl start dozzle",
            "127.0.0.1:8080",
        )
        # Pin rewritten with the docker gid preserved, mode preserved.
        sb.assert_file_preserved(self.env_path(sb), NEW_ENV_CONTENT, 0o640)
        # Backup consumed only after the readiness probe ran.
        self.assertGreaterEqual(sb.find_call("127.0.0.1:8080"), 0)
        sb.assert_marker_absent(self.backup_path(sb))
        # Untouched user data + compose file survive the update.
        sb.assert_file_preserved(
            sb.rootfs_path("opt/dozzle/data/sentinel.txt"), SENTINEL_CONTENT, 0o600
        )
        sb.assert_file_content(
            sb.rootfs_path("opt/dozzle/docker-compose.yml"), COMPOSE_CONTENT
        )

    def test_health_probe_transient_failures_then_success(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                },
                {"match": "127.0.0.1:8080", "exit": 22, "times": 2},
            ],
        )
        sb.assert_exit(result, 0)
        probes = [ln for ln in sb.call_lines() if "127.0.0.1:8080" in ln]
        self.assertGreaterEqual(len(probes), 3)
        sb.assert_file_preserved(self.env_path(sb), NEW_ENV_CONTENT, 0o640)
        sb.assert_marker_absent(self.backup_path(sb))

    def test_already_latest_is_noop(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((OLD_VERSION, OLD_DIGEST)),
                }
            ],
        )
        sb.assert_exit(result, 0)
        sb.assert_no_calls("systemctl stop")
        sb.assert_no_calls(" pull")
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)
        sb.assert_marker_absent(self.backup_path(sb))

    # -- fail-closed before touching the service -------------------------------
    def test_hub_resolution_failure_leaves_service_and_pin_untouched(self):
        sb = self.make_sandbox()
        result = self.run_update(sb, [{"match": "hub.docker.com", "exit": 22}])
        sb.assert_exit(result, 1)
        sb.assert_no_calls("systemctl stop")
        sb.assert_no_calls(" pull")
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)
        sb.assert_marker_absent(self.backup_path(sb))

    def test_hub_malformed_body_fails_closed(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb, [{"match": "hub.docker.com", "stdout": "this is not json"}]
        )
        sb.assert_exit(result, 1)
        sb.assert_no_calls("systemctl stop")
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)

    def test_downgrade_refused_before_stop(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body(("v11.0.0", NEW_DIGEST)),
                }
            ],
        )
        sb.assert_exit(result, 1)
        sb.assert_no_calls("systemctl stop")
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)
        sb.assert_marker_absent(self.backup_path(sb))

    def test_missing_docker_gid_refuses_before_any_network(self):
        sb = self.make_sandbox()
        sb.write_rootfs(
            "opt/dozzle/.env",
            f"DOZZLE_VERSION={OLD_VERSION}\nDOZZLE_DIGEST={OLD_DIGEST}\n",
            mode=0o640,
        )
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                }
            ],
        )
        sb.assert_exit(result, 1)
        self.assertEqual(sb.find_call("hub.docker.com"), -1)
        sb.assert_no_calls("systemctl stop")

    def test_missing_compose_file_refuses_without_any_calls(self):
        sb = self.make_sandbox()
        sb.rootfs_path("opt/dozzle/docker-compose.yml").unlink()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                }
            ],
        )
        sb.assert_exit(result, 1)
        self.assertEqual(sb.call_lines(), [])

    # -- leftover backup guard ---------------------------------------------------
    def test_leftover_backup_blocks_rerun_untouched(self):
        sb = self.make_sandbox()
        leftover = (
            "DOZZLE_VERSION=v11.6.2\n"
            f"DOZZLE_DIGEST={OLD_DIGEST}\n"
            f"DOZZLE_DOCKER_GID={DOCKER_GID}\n"
        )
        sb.write_rootfs("opt/dozzle/.env.pre-update", leftover)
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                }
            ],
        )
        sb.assert_leftover_backup_blocks(
            result,
            self.backup_path(sb),
            leftover,
            self.env_path(sb),
            ENV_CONTENT,
        )
        sb.assert_file_preserved(
            sb.rootfs_path("opt/dozzle/data/sentinel.txt"), SENTINEL_CONTENT, 0o600
        )

    # -- rollback paths ------------------------------------------------------------
    def test_pull_failure_rolls_back_pin_and_restarts_old(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                },
                {"match": "127.0.0.1:8080"},
            ],
            extra_rules={"docker": [{"match": " pull", "exit": 1}]},
        )
        sb.assert_exit(result, 1)
        # Rollback recreates the previous deployment after the failed pull.
        sb.assert_call_order(" pull", " up -d", "systemctl start dozzle")
        # Previous pin restored byte-for-byte, mode preserved; backup
        # consumed only after the restored service probed healthy.
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)
        sb.assert_marker_absent(self.backup_path(sb))
        sb.assert_file_preserved(
            sb.rootfs_path("opt/dozzle/data/sentinel.txt"), SENTINEL_CONTENT, 0o600
        )

    def test_start_failure_rolls_back_pin(self):
        sb = self.make_sandbox()
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                },
                {"match": "127.0.0.1:8080"},
            ],
            # First `systemctl start` (new pin) fails; rollback's succeeds.
            extra_rules={
                "systemctl": [{"match": "start dozzle", "exit": 1, "times": 1}]
            },
        )
        sb.assert_exit(result, 1)
        starts = [ln for ln in sb.call_lines() if "systemctl start dozzle" in ln]
        self.assertEqual(len(starts), 2, sb.calls_text())
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)
        sb.assert_marker_absent(self.backup_path(sb))

    def test_never_ready_keeps_pin_backup_after_rollback(self):
        # date_step advances the fake clock past the 180s poll deadlines
        # in a few iterations (sleep is a no-op stub in the sandbox).
        sb = self.make_sandbox(date_step=61)
        result = self.run_update(
            sb,
            [
                {
                    "match": "hub.docker.com",
                    "stdout": hub_body((NEW_VERSION, NEW_DIGEST)),
                },
                {"match": "127.0.0.1:8080", "exit": 22},
            ],
        )
        sb.assert_exit(result, 1)
        # Both the update probe and the rollback probe ran and failed...
        probes = [ln for ln in sb.call_lines() if "127.0.0.1:8080" in ln]
        self.assertGreaterEqual(len(probes), 3, sb.calls_text())
        # ...the previous pin is restored...
        sb.assert_file_preserved(self.env_path(sb), ENV_CONTENT, 0o640)
        # ...but the backup is KEPT (not consumed) because the restored
        # service never proved ready; it blocks the next rerun.
        sb.assert_file_preserved(self.backup_path(sb), ENV_CONTENT)


if __name__ == "__main__":
    unittest.main()
