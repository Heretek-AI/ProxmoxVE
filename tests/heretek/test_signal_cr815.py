#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #815 (signal-cli-rest-api).

- Rollback backup preserved only the tag text: after a :latest fallback
  update, restoring the tag reselects the candidate image. Fix captures
  the running/configured image ID and pins a local rollback tag into
  the backup BEFORE pulling; if that cannot be done the update aborts
  before the pull instead of proceeding without a rollback image.
- Catalog told operators AUTO_RECEIVE_SCHEDULE could simply be added
  while MODE=json-rpc is installed; upstream 0.102 fatals in that mode.
- Guest installer missed the COMMUNITY_SCRIPTS_URL default.
"""

from __future__ import annotations
import json, os, stat, subprocess, tempfile, unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "signal-cli-rest-api.sh"
INSTALL_PATH = REPO_ROOT / "install" / "signal-cli-rest-api-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "signal-cli-rest-api.json"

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
    case "${3:-}" in bbernhard/signal-cli-rest-api:rollback-*) ;; *) echo "bad tag ref $3" >&2; exit 1 ;; esac
    if [ "${FAKE_TAG_FAIL:-0}" = "1" ]; then echo "simulated tag fail" >&2; exit 1; fi
    printf '%s\\n' "$3" >> "$FAKE_STATE_DIR/tags"; exit 0 ;;
  compose)
    if [ "$2" = "pull" ] && [ "${FAKE_PULL_FAIL:-0}" = "1" ]; then echo "simulated pull fail" >&2; exit 1; fi
    exit 0 ;;
esac
exit 0
"""
)

FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
exit 0
"""
FAKE_CURL = """#!/bin/sh
echo "curl $*" >> "$FAKE_LOG"
case " $* " in
  *api.github.com*) printf '%s\\n' '{"tag_name":"0.103"}' ;;
  *) if [ "${FAKE_PROBE_FAIL:-0}" = "1" ]; then exit 7; fi; printf 'ok\\n' ;;
esac
exit 0
"""
FAKE_JQ = """#!/bin/sh
printf '%s\\n' '0.103'
exit 0
"""
FAKE_SLEEP = "#!/bin/sh\nexit 0\n"

DRIVER_PREAMBLE = """#!/usr/bin/env bash
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO $*"; }
msg_ok() { echo "OK $*"; }
msg_error() { echo "ERROR $*" >&2; }
STD=""
APP="Signal CLI REST API"
"""

ORIGINAL_COMPOSE = """services:
  signal-cli-rest-api:
    image: bbernhard/signal-cli-rest-api:0.102
    container_name: signal-cli-rest-api
"""


def extract_update_script(text):
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


class SignalUpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.state = root / "state"
        self.state.mkdir()
        (self.state / "tags").write_text("")
        self.opt = root / "opt" / "signal-cli-rest-api"
        self.opt.mkdir(parents=True)
        self.compose_file = self.opt / "docker-compose.yml"
        self.compose_file.write_text(ORIGINAL_COMPOSE)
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
        func = func.replace("/opt/signal-cli-rest-api", str(self.opt))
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

    def test_pull_failure_restores_pinned_running_image(self):
        r = self.run_update(FAKE_PULL_FAIL="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("docker tag sha256:" + A64, self.log())
        self.assertLess(
            self.log().index("docker tag"), self.log().index("docker compose pull")
        )
        self.assertIn(
            "bbernhard/signal-cli-rest-api:rollback-" + "a" * 12, self.compose()
        )
        self.assertNotIn("bbernhard/signal-cli-rest-api:0.103", self.compose())

    def test_container_absent_falls_back_to_configured_image(self):
        r = self.run_update(FAKE_PULL_FAIL="1", FAKE_CONTAINER_INSPECT_FAIL="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("docker image inspect", self.log())
        self.assertIn(
            "bbernhard/signal-cli-rest-api:rollback-" + "c" * 12, self.compose()
        )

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

    def test_successful_update(self):
        r = self.run_update()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("bbernhard/signal-cli-rest-api:0.103", self.compose())


class StaticTests(unittest.TestCase):
    def test_sonar_backticks_and_scheme_less_banners(self):
        # Sonar shell:S7689: no backticks in the shell scripts (the
        # hit was backtick-quoted words in a comment). Sonar
        # shell:S5332: the completion addresses are display-only
        # (the API serves plain HTTP on a trusted network), so they
        # are printed scheme-less; the functional health probes keep
        # their exempt loopback http://127.0.0.1 form.
        ct = CT_PATH.read_text(encoding="utf-8")
        install = INSTALL_PATH.read_text(encoding="utf-8")
        self.assertNotIn("`", ct)
        self.assertNotIn("`", install)
        self.assertNotIn("http://${IP}:8080", ct)
        self.assertIn("${IP}:8080/v1/qrcodelink?device_name=signal-cli-rest-api", ct)
        self.assertIn("http://127.0.0.1:8080/v1/health", ct)
        self.assertIn("http://127.0.0.1:8080/v1/health", install)
        self.assertNotIn("NOSONAR", ct)
        self.assertNotIn("NOSONAR", install)
        doc = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = "\n".join(n.get("text", "") for n in doc.get("notes", []))
        self.assertNotIn("http://<IP>:8080", notes)

    def test_community_default_before_load(self):
        t = INSTALL_PATH.read_text()
        self.assertLess(
            t.index("COMMUNITY_SCRIPTS_URL="),
            t.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_auto_receive_mode_guidance(self):
        doc = json.loads(JSON_PATH.read_text())
        notes = [
            n.get("text", "")
            for n in doc.get("notes", [])
            if "AUTO_RECEIVE_SCHEDULE" in n.get("text", "")
        ]
        self.assertTrue(notes, "AUTO_RECEIVE note not found")
        text = notes[0]
        self.assertIn("MODE=normal", text)
        self.assertIn("MODE=native", text)
        self.assertIn("json-rpc", text)
        self.assertNotRegex(
            text,
            r"AUTO_RECEIVE_SCHEDULE and the other upstream env vars[^.]*can be added",
        )


if __name__ == "__main__":
    unittest.main()
