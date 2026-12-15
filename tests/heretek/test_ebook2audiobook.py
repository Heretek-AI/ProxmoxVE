"""Tests for the ebook2audiobook LXC installer (issue #136).

The app deploys upstream's published CPU Docker image
(athomasson2/ebook2audiobook), digest-pinned, via Docker Compose in an
unprivileged LXC. The updater helper must resolve the newest
v<version>-cpu tag, pull before restarting anything, refuse a
downgrade-via-latest, leave the running deployment untouched on a
failed pull, and keep a deliberately stopped service stopped.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "ebook2audiobook.sh"
INSTALL_PATH = REPO_ROOT / "install" / "ebook2audiobook-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "ebook2audiobook.json"

PINNED_TAG = "v26.12.1-cpu"
PINNED_DIGEST = (
    "sha256:9e7818033369115de72ead019181e92e72ca07d59121254a6f2c1e4a4339cf15"
)
OLD_DIGEST = "sha256:" + "1" * 64
NEW_DIGEST = "sha256:" + "2" * 64

HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
curl() {
  echo "curl $*" >>"$CALL_LOG"
  case " $* " in
    *page_size=100*) cat "$FAKE_TAGS_FILE" ;;
    *hub.docker.com*) cat "$FAKE_SINGLE_FILE" ;;
    *127.0.0.1:7860*) return "${FAKE_READY_RC:-0}" ;;
  esac
  return 0
}
docker() {
  echo "docker $*" >>"$CALL_LOG"
  if [[ " $* " == *" pull "* && "${FAKE_PULL_RC:-0}" != "0" ]]; then
    return "$FAKE_PULL_RC"
  fi
  return 0
}
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  case "${1:-}" in
    is-active) return "${FAKE_ACTIVE_RC:-0}" ;;
    restart) return "${FAKE_RESTART_RC:-0}" ;;
  esac
  return 0
}
sleep() { return 0; }
"""


def extract_helper(install_text: str, app_dir: Path, lock_file: Path) -> str:
    start = install_text.index("cat <<'EOF' >/usr/local/bin/ebook2audiobook-update")
    end = install_text.index("\nEOF\n", start)
    body = install_text[start:end]
    # Strip the heredoc opener line; keep the helper body verbatim.
    body = body.split("\n", 1)[1]
    body = body.replace("/opt/ebook2audiobook", str(app_dir))
    body = body.replace("/var/lock/ebook2audiobook-update.lock", str(lock_file))
    return body


class StaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_ct_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertEqual(
            lines[2],
            '_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"',
        )
        self.assertEqual(lines[3], "# shellcheck source=/dev/null")
        self.assertIn(
            'source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")',
            lines[4],
        )

    def test_no_banner_or_agent_ready(self):
        for text in (self.ct, self.install):
            self.assertNotIn("agent:ready", text)
        self.assertNotIn("figlet", self.ct)
        self.assertNotIn("ASCII", self.ct.split('msg_ok "Completed')[0])

    def test_install_guest_contract_and_pin(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn(
            "core/build.func",
            self.install.split("update_os")[0].split("source /dev/stdin")[1],
        )
        self.assertIn(f'PINNED_TAG="{PINNED_TAG}"', self.install)
        self.assertIn(f'PINNED_DIGEST="{PINNED_DIGEST}"', self.install)
        self.assertIn("setup_docker", self.install)
        self.assertIn("CPU-only", self.install)

    def test_install_compose_mounts_and_service(self):
        for mount in (
            "/opt/ebook2audiobook/ebooks:/app/ebooks",
            "/opt/ebook2audiobook/audiobooks:/app/audiobooks",
            "/opt/ebook2audiobook/models:/app/models",
            "/opt/ebook2audiobook/voices:/app/voices",
            "e2a_venvs:/app/lib/classes/tts_engines/venvs",
            '"7860:7860"',
            "name: e2a_venvs",
        ):
            self.assertIn(mount, self.install)
        self.assertIn("Type=oneshot", self.install)
        self.assertIn("docker compose up -d --remove-orphans", self.install)

    def test_json_resources_match_ct_and_pin(self):
        resources = self.data["install_methods"][0]["resources"]
        for var, key in (
            ("var_cpu", "cpu"),
            ("var_ram", "ram"),
            ("var_disk", "hdd"),
        ):
            match = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(int(match.group(1)), resources[key])
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(self.data["interface_port"], 7860)
        self.assertIn(PINNED_TAG, self.data["description"])
        self.assertIn(PINNED_DIGEST, self.data["description"])

    def test_json_notes_honest_cpu_models_and_waiver(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("E2E waiver", notes)
        self.assertIn("1 GB RAM / 8 GB disk", notes)
        self.assertIn("CPU-only", notes)
        self.assertIn("very slow on CPU", notes)
        self.assertIn("download on first conversion", notes)
        self.assertIn("without authentication", notes)
        self.assertIn("e2a_venvs", notes)


class UpdaterHarnessTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.app_dir = base / "app"
        self.app_dir.mkdir()
        self.env_file = self.app_dir / ".env"
        self.env_file.write_text(
            f"E2A_TAG={PINNED_TAG}\nE2A_DIGEST={OLD_DIGEST}\n", encoding="utf-8"
        )
        (self.app_dir / "docker-compose.yml").write_text(
            "services: {}\n", encoding="utf-8"
        )
        self.call_log = base / "calls.log"
        self.call_log.touch()
        self.tags_file = base / "tags.json"
        self.single_file = base / "single.json"
        install = INSTALL_PATH.read_text(encoding="utf-8")
        body = extract_helper(install, self.app_dir, base / "update.lock")
        harness = HARNESS.replace("__CALL_LOG__", str(self.call_log))
        script = base / "run-update.sh"
        script.write_text(harness + "\n" + body + "\n", encoding="utf-8")
        self.script = script

    def run_update(self, arg, tags=None, single_digest=OLD_DIGEST, extra=None):
        results = []
        for name, digest in tags or []:
            results.append({"name": name, "digest": digest})
        self.tags_file.write_text(json.dumps({"results": results}), encoding="utf-8")
        self.single_file.write_text(
            json.dumps({"digest": single_digest}), encoding="utf-8"
        )
        env = dict(os.environ)
        env["FAKE_TAGS_FILE"] = str(self.tags_file)
        env["FAKE_SINGLE_FILE"] = str(self.single_file)
        for key in (
            "FAKE_READY_RC",
            "FAKE_PULL_RC",
            "FAKE_ACTIVE_RC",
            "FAKE_RESTART_RC",
        ):
            env.pop(key, None)
        if extra:
            env.update(extra)
        return subprocess.run(
            ["/bin/bash", str(self.script), arg],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def env_text(self):
        return self.env_file.read_text(encoding="utf-8")

    def test_latest_newer_pulls_then_restarts_and_repins(self):
        result = self.run_update(
            "latest",
            tags=[
                ("cpu", NEW_DIGEST),
                (PINNED_TAG, OLD_DIGEST),
                ("v26.12.9-cpu", NEW_DIGEST),
                ("v26.12.9-cu135", "sha256:" + "3" * 64),
            ],
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("E2A_TAG=v26.12.9-cpu", self.env_text())
        self.assertIn(f"E2A_DIGEST={NEW_DIGEST}", self.env_text())
        calls = self.calls()
        self.assertLess(
            calls.index("docker compose pull"),
            calls.index("systemctl restart ebook2audiobook"),
        )

    def test_latest_older_than_installed_refused(self):
        result = self.run_update(
            "latest",
            tags=[("v26.12.0-cpu", "sha256:" + "4" * 64)],
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("refusing to downgrade", result.stderr)
        self.assertIn(f"E2A_TAG={PINNED_TAG}", self.env_text())
        self.assertNotIn("docker compose pull", self.calls())

    def test_failed_pull_restores_pin_and_never_restarts(self):
        result = self.run_update(
            "latest",
            tags=[("v26.12.9-cpu", NEW_DIGEST)],
            extra={"FAKE_PULL_RC": "1"},
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("restored", result.stderr)
        self.assertEqual(
            self.env_text(), f"E2A_TAG={PINNED_TAG}\nE2A_DIGEST={OLD_DIGEST}\n"
        )
        self.assertNotIn("systemctl restart", self.calls())

    def test_same_pin_stopped_service_stays_stopped(self):
        result = self.run_update(
            PINNED_TAG,
            single_digest=OLD_DIGEST,
            extra={"FAKE_ACTIVE_RC": "1"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("intentionally stopped", result.stdout)
        self.assertNotIn("docker compose pull", self.calls())
        self.assertNotIn("systemctl restart", self.calls())


if __name__ == "__main__":
    unittest.main()
