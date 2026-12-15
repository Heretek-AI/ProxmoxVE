"""Regression tests for the Open DroneLog ct/install scripts (CodeRabbit #713).

Covers: pulling the candidate image before stopping the service (and
keeping the previous .env on failure), using the release selected by
check_for_gh_release (CHECK_UPDATE_RELEASE, normalized) instead of the
nonexistent get_gh_release_from_repo helper, recording the installed
version marker (~/.open-dronelog) at install and after a successful
update only, the completion message honoring var_open_dronelog_port,
and the catalog backup/DJI_API_KEY guidance. Also: the marker must not
be written until the container is confirmed running (systemctl start
with Type=simple returns before docker compose up succeeds), and the
installer must carry the COMMUNITY_SCRIPTS_URL header default before
the FUNCTIONS_FILE_PATH guest setup without host-side build.func loads.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "open-dronelog.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "open-dronelog-install.sh"
CATALOG_JSON = REPO_ROOT / "frontend" / "public" / "json" / "open-dronelog.json"


def _extract_update_script(text: str) -> str:
    lines = text.splitlines()
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
    return "\n".join(lines[start : end + 1]) + "\n"


class OpenDroneLogUpdateFlowTests(unittest.TestCase):
    """Drive the real update_script() with stubbed core helpers/docker."""

    def _run_update(
        self, *, pull_rc: int, release: str = "v4.1.0", running: bool = True
    ) -> tuple[int, list[str], Path, Path]:
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        function_src = _extract_update_script(ct_text)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        sandbox = Path(tmp.name)
        app_dir = sandbox / "opt" / "open-dronelog"
        app_dir.mkdir(parents=True)
        (app_dir / "docker-compose.yml").write_text("services: {}\n", encoding="utf-8")
        env_file = app_dir / ".env"
        env_file.write_text(
            "OPEN_DRONELOG_VERSION=4.0.0\nOPEN_DRONELOG_PORT=8080\n", encoding="utf-8"
        )
        home = sandbox / "home"
        home.mkdir()

        function_src = function_src.replace("/opt/open-dronelog", str(app_dir))
        log = sandbox / "calls.log"
        harness = sandbox / "harness.sh"
        harness.write_text(
            "#!/usr/bin/env bash\n"
            "set -Ee\n"
            "trap 'exit 1' ERR\n"
            f'CALLS_LOG="{log}"\n'
            f'HOME="{home}"\n'
            "APP='Open DroneLog'\n"
            'STD=""\n'
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            'msg_info() { printf "INFO %s\\n" "$*"; }\n'
            'msg_ok() { printf "OK %s\\n" "$*"; }\n'
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            'msg_warn() { printf "WARN %s\\n" "$*" >&2; }\n'
            'systemctl() { printf "systemctl %s\\n" "$*" >> "$CALLS_LOG"; return 0; }\n'
            "sleep() { :; }\n"
            'docker() { printf "docker %s VERSION=${OPEN_DRONELOG_VERSION:-}\\n" "$*" >> "$CALLS_LOG"; case "$*" in *inspect*) printf "%s\\n" "${FAKE_RUNNING:-true}"; return 0;; esac; return "${FAKE_PULL_RC:-0}"; }\n'
            f'check_for_gh_release() {{ CHECK_UPDATE_RELEASE="{release}"; return 0; }}\n'
            + function_src
            + "update_script\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        env["FAKE_PULL_RC"] = str(pull_rc)
        env["FAKE_RUNNING"] = "true" if running else "false"
        env["HOME"] = str(home)
        result = subprocess.run(
            ["bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )
        calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
        return result.returncode, calls, env_file, home / ".open-dronelog"

    def test_failed_pull_keeps_service_running_and_env_unchanged(self):
        rc, calls, env_file, marker = self._run_update(pull_rc=1)
        self.assertNotEqual(rc, 0)
        joined = "\n".join(calls)
        self.assertIn("docker compose pull", joined)
        # The service must never be stopped when the pull fails.
        self.assertNotIn("systemctl stop", joined)
        self.assertNotIn("systemctl start", joined)
        self.assertEqual(
            env_file.read_text(encoding="utf-8"),
            "OPEN_DRONELOG_VERSION=4.0.0\nOPEN_DRONELOG_PORT=8080\n",
        )
        self.assertFalse(marker.exists())

    def test_successful_update_pulls_first_then_stops_and_records_marker(self):
        rc, calls, env_file, marker = self._run_update(pull_rc=0)
        self.assertEqual(rc, 0, "\n".join(calls))
        pull_idx = next(i for i, c in enumerate(calls) if "docker compose pull" in c)
        stop_idx = next(i for i, c in enumerate(calls) if "systemctl stop" in c)
        start_idx = next(i for i, c in enumerate(calls) if "systemctl start" in c)
        self.assertLess(pull_idx, stop_idx)
        self.assertLess(stop_idx, start_idx)
        # The pull must target the normalized selected release.
        self.assertIn("VERSION=4.1.0", calls[pull_idx])
        self.assertIn(
            "OPEN_DRONELOG_VERSION=4.1.0\n", env_file.read_text(encoding="utf-8")
        )
        # Marker records the normalized installed version.
        self.assertEqual(marker.read_text(encoding="utf-8").strip(), "4.1.0")

    def test_unconfirmed_start_restores_env_and_skips_marker(self):
        # Type=simple: systemctl start returns before docker compose up
        # proves the container runs. If it never reaches running, the
        # previous .env must be restored and no marker recorded.
        rc, calls, env_file, marker = self._run_update(pull_rc=0, running=False)
        self.assertNotEqual(rc, 0)
        joined = "\n".join(calls)
        self.assertIn("docker inspect", joined)
        self.assertIn("systemctl restart open-dronelog", joined)
        self.assertEqual(
            env_file.read_text(encoding="utf-8"),
            "OPEN_DRONELOG_VERSION=4.0.0\nOPEN_DRONELOG_PORT=8080\n",
        )
        self.assertFalse(marker.exists())


class OpenDroneLogContractTests(unittest.TestCase):
    def test_update_uses_selected_release_not_missing_helper(self):
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("get_gh_release_from_repo", ct_text)
        self.assertIn("CHECK_UPDATE_RELEASE", ct_text)
        # Sonar S7684: update locals use lower_case naming.
        self.assertIn('local new_version="${CHECK_UPDATE_RELEASE#v}"', ct_text)
        self.assertIn("local env_bak", ct_text)
        self.assertNotIn("NEW_VERSION", ct_text)
        self.assertNotIn("ENV_BAK", ct_text)

    def test_installer_records_version_marker(self):
        install_text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn(".open-dronelog", install_text)
        self.assertIn("OPEN_DRONELOG_VERSION", install_text)

    def test_marker_written_only_after_running_confirmation(self):
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertLess(
            ct_text.index("docker inspect"),
            ct_text.index('/.open-dronelog"'),
        )
        install_text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertLess(
            install_text.index("docker inspect"),
            install_text.index('/.open-dronelog"'),
        )

    def test_installer_header_keeps_guest_contract(self):
        install_text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        header = install_text.split("source /dev/stdin", 1)[0]
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            header,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', install_text)
        # Host-side build.func loads dispatch container creation; they
        # belong in ct/open-dronelog.sh, not in the guest-side installer.
        self.assertNotIn("_cs_boot", install_text)

    def test_completion_message_uses_configured_port(self):
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        lines = [
            line
            for line in ct_text.splitlines()
            if "Access it using" in line or "${IP}:" in line
        ]
        joined = "\n".join(lines)
        self.assertIn("var_open_dronelog_port", joined)
        self.assertNotIn("${IP}:8080", ct_text)
        # Sonar S5332: scheme-less host:port banner.
        self.assertNotIn("http://${IP}:", ct_text)

    def test_json_backup_and_dji_guidance(self):
        data = json.loads(CATALOG_JSON.read_text(encoding="utf-8"))
        notes = "\n".join(note.get("text", "") for note in data.get("notes", []))
        # The in-app export must not be described as the full backup.
        self.assertNotIn("(e.g. with the in-app Backup Database export)", notes)
        self.assertIn("profile-level database backup", notes)
        self.assertIn("open-dronelog_drone-data", notes)
        self.assertIn("systemctl stop open-dronelog", notes)
        # DJI_API_KEY must be passed through the compose environment.
        self.assertIn("uncomment", notes)
        self.assertIn("DJI_API_KEY=${DJI_API_KEY}", notes)
        self.assertIn("systemctl restart open-dronelog", notes)

    def test_scripts_parse(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
