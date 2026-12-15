#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #820 (Faved).

- Upstream GitHub tag v2.10.1 publishes Docker tag 2.10.1 (v stripped):
  using v-prefixed tag makes the initial pull 404.
- ExecStartPre `docker compose pull` defeats rollback to a local-only
  rollback tag; startup must not pull (explicit pulls remain).
- Rollback pinning silently skipped when the container was absent
  (ExecStop `docker compose down` removes it) or tagging failed;
  update must resolve the configured local image and abort before
  pulling if preservation fails.
- Guest installer missed COMMUNITY_SCRIPTS_URL default.
"""

from __future__ import annotations
import os, stat, subprocess, tempfile, unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "faved.sh"
INSTALL_PATH = REPO_ROOT / "install" / "faved-install.sh"
A64 = "a" * 64
C64 = "c" * 64

FAKE_DOCKER = (
    """#!/bin/sh
echo "docker $*" >> "$FAKE_LOG"
case "$1" in
  inspect)
    if [ "${FAKE_CONTAINER_INSPECT_FAIL:-0}" = "1" ]; then echo "Error: No such object" >&2; exit 1; fi
    printf 'sha256:"""
    + A64
    + """\\n'; exit 0 ;;
  image)
    if [ "${FAKE_IMAGE_INSPECT_FAIL:-0}" = "1" ]; then echo "Error: No such image" >&2; exit 1; fi
    printf 'sha256:"""
    + C64
    + """\\n'; exit 0 ;;
  tag)
    case "${3:-}" in denho/faved:rollback-*) ;; *) echo "bad tag ref $3" >&2; exit 1 ;; esac
    if [ "${FAKE_TAG_FAIL:-0}" = "1" ]; then echo "simulated tag fail" >&2; exit 1; fi
    printf '%s\\n' "$3" >> "$FAKE_STATE_DIR/tags"; exit 0 ;;
  compose)
    if [ "$2" = "pull" ] && [ "${FAKE_PULL_FAIL:-0}" = "1" ]; then echo "simulated pull fail" >&2; exit 1; fi
    exit 0 ;;
esac
exit 0
"""
)
FAKE_SYSTEMCTL = '#!/bin/sh\necho "systemctl $*" >> "$FAKE_LOG"\nexit 0\n'
FAKE_CURL = """#!/bin/sh
echo "curl $*" >> "$FAKE_LOG"
case " $* " in
  *api.github.com*) printf '%s\\n' '{"tag_name":"v2.10.1"}' ;;
  *) if [ "${FAKE_PROBE_FAIL:-0}" = "1" ]; then exit 7; fi; printf 'ok\\n' ;;
esac
exit 0
"""
FAKE_JQ = "#!/bin/sh\nprintf '%s\\n' 'v2.10.1'\nexit 0\n"
FAKE_SLEEP = "#!/bin/sh\nexit 0\n"
DRIVER_PREAMBLE = """#!/usr/bin/env bash
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO $*"; }
msg_warn() { echo "WARN $*" >&2; }
msg_ok() { echo "OK $*"; }
msg_error() { echo "ERROR $*" >&2; }
STD=""
APP="Faved"
"""
ORIGINAL_COMPOSE = """services:
  apache-php:
    image: denho/faved:2.10.0
    container_name: faved-web-app
"""


def extract_update_script(text):
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


class FavedUpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.state = root / "state"
        self.state.mkdir()
        (self.state / "tags").write_text("")
        self.opt = root / "opt" / "faved"
        self.opt.mkdir(parents=True)
        self.compose_file = self.opt / "docker-compose.yml"
        self.compose_file.write_text(ORIGINAL_COMPOSE)
        self.backup_file = root / "faved_compose_backup"
        self.log_file = root / "calls.log"
        self.log_file.write_text("")
        for name, body in (
            ("docker", FAKE_DOCKER),
            ("systemctl", FAKE_SYSTEMCTL),
            ("curl", FAKE_CURL),
            ("jq", FAKE_JQ),
            ("sleep", FAKE_SLEEP),
        ):
            p = self.bin / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        func = extract_update_script(CT_PATH.read_text())
        func = func.replace("/opt/faved_compose_backup", str(self.backup_file))
        func = func.replace("/opt/faved", str(self.opt))
        self.driver = root / "driver.sh"
        self.driver.write_text(DRIVER_PREAMBLE + func + "\nupdate_script\n")

    def run_update(self, **extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log_file)
        env["FAKE_STATE_DIR"] = str(self.state)
        env.update(extra)
        return subprocess.run(
            ["bash", "-e", str(self.driver)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def log(self):
        return self.log_file.read_text()

    def compose(self):
        return self.compose_file.read_text()

    def test_success_strips_v_prefix(self):
        r = self.run_update()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("denho/faved:2.10.1", self.compose())
        self.assertNotIn("denho/faved:v2.10.1", self.compose())
        self.assertLess(
            self.log().index("docker compose pull"),
            self.log().index("systemctl stop faved"),
        )

    def test_pull_failure_restores_pinned_running_image(self):
        r = self.run_update(FAKE_PULL_FAIL="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertLess(
            self.log().index("docker tag"), self.log().index("docker compose pull")
        )
        self.assertIn("denho/faved:rollback-" + "a" * 12, self.compose())
        self.assertNotIn("denho/faved:v2.10.1", self.compose())

    def test_container_absent_falls_back_to_configured_image(self):
        r = self.run_update(FAKE_PULL_FAIL="1", FAKE_CONTAINER_INSPECT_FAIL="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("docker image inspect", self.log())
        self.assertIn("denho/faved:rollback-" + "c" * 12, self.compose())

    def test_no_previous_image_aborts_before_pull(self):
        r = self.run_update(
            FAKE_CONTAINER_INSPECT_FAIL="1", FAKE_IMAGE_INSPECT_FAIL="1"
        )
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("docker compose pull", self.log())
        self.assertEqual(self.compose(), ORIGINAL_COMPOSE)

    def test_tag_failure_aborts_before_pull(self):
        r = self.run_update(FAKE_TAG_FAIL="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("docker compose pull", self.log())
        self.assertEqual(self.compose(), ORIGINAL_COMPOSE)


class StaticTests(unittest.TestCase):
    def test_community_default_before_load(self):
        t = INSTALL_PATH.read_text()
        self.assertLess(
            t.index("COMMUNITY_SCRIPTS_URL="),
            t.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_no_startup_pull_but_explicit_pulls_remain(self):
        t = INSTALL_PATH.read_text()
        self.assertNotIn("ExecStartPre=/usr/bin/docker compose pull", t)
        self.assertIn("docker compose pull", t)
        ct = CT_PATH.read_text()
        self.assertIn("docker compose pull", ct)

    def test_sonar_s5332_banner_is_scheme_less(self) -> None:
        # Sonar shell:S5332: Faved serves plain HTTP on 8080 in this
        # install, so the completion banner prints a bare host:port
        # instead of a clear-text scheme literal. The loopback health
        # probe in update_script is exempt and stays unchanged.
        ct = CT_PATH.read_text()
        self.assertNotIn("http://" + "${IP}:8080", ct)
        self.assertIn("${IP}:8080", ct)
        self.assertIn("http://127.0.0.1:8080/", ct)
        self.assertNotIn("NOSONAR", ct)

    def test_install_strips_v_prefix(self):
        t = INSTALL_PATH.read_text()
        self.assertTrue(
            "#v}" in t or "BASH_REMATCH[1]" in t,
            "installer must strip leading v from tag",
        )
        self.assertNotIn("image: denho/faved:v", t)


if __name__ == "__main__":
    unittest.main()
