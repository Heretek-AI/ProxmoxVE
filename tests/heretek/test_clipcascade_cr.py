#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #725 (ClipCascade).

1. The installer apt-installed `temurin-21-jre`, but that package lives in
   the Adoptium repository which only `setup_java` configures (checked:
   misc/tools.func setup_java adds adoptium.sources and installs
   temurin-<ver>-jdk). On a clean container apt could not find the package.
   Fix: call `JAVA_VERSION="21" setup_java` and drop temurin-21-jre.
2. `chown -R clipcascade:clipcascade /opt/clipcascade` gave the service
   account ownership of clipcascade-update.sh and its parent directory, so
   it could replace the updater that ct/clipcascade.sh runs as root.
   Fix: service ownership only for database/ and logs/; /opt/clipcascade,
   the JAR and the updater stay root-owned.
3. Upstream v3.5.1 seeds admin/admin123 with no environment override
   (ServerConstants.DEFAULT_ADMIN_PASSWORD; FacadeUserService.
   insertDefaultAdminUserIfEmpty) and the installer left it active on
   port 8080. Fix: after first start, log in over loopback with the
   SHA3-512 digest of admin123 and PUT the digest of a generated password
   to /update-password (the endpoint BCrypt-stores the submitted digest,
   matching the seeded double-hash); save it to /root/clipcascade.creds
   (mode 600). On any rotation failure, stop the service and fail.
4. `systemctl enable --now` failure was consumed by msg_warn and the
   install reported success. Fix: exit 1 after the warning.

The behavioral tests extract the service-start/rotation block from
install/clipcascade-install.sh and run it against fake systemctl/curl/
openssl/jq stubs in a temp sandbox. No network, root or Proxmox host is
required; the stubs assert the exact login/update-password exchange.
"""

from __future__ import annotations

import hashlib
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "clipcascade-install.sh"
CT_PATH = REPO_ROOT / "ct" / "clipcascade.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "clipcascade.json"


def extract_start_block(install_text: str) -> str:
    start = install_text.index("systemctl daemon-reload")
    end = install_text.index('msg_ok "Rotated default admin password')
    end = install_text.index("\n", end) + 1
    return install_text[start:end]


class ClipCascadeMetadataTests(unittest.TestCase):
    def setUp(self):
        self.install_text = INSTALL_PATH.read_text(encoding="utf-8")

    def test_setup_java_provides_java_not_apt_temurin_jre(self):
        self.assertNotIn("temurin-21-jre", self.install_text)
        self.assertIn('JAVA_VERSION="21" setup_java', self.install_text)

    def test_service_start_failure_propagates(self):
        block = extract_start_block(self.install_text)
        self.assertIn("if ! systemctl enable -q --now clipcascade; then", block)
        self.assertIn("exit 1", block)

    def test_no_recursive_chown_of_opt_clipcascade(self):
        self.assertNotIn(
            "chown -R clipcascade:clipcascade /opt/clipcascade\n",
            self.install_text,
        )
        self.assertIn(
            "chown -R clipcascade:clipcascade /opt/clipcascade/database /opt/clipcascade/logs",
            self.install_text,
        )
        self.assertIn("chown root:root /opt/clipcascade", self.install_text)

    def test_updater_keeps_root_ownership_through_parent(self):
        self.assertIn(
            'chown root:root /opt/clipcascade /opt/clipcascade/clipcascade-update.sh "/opt/clipcascade/${CLIPCASCADE_JAR}"',
            self.install_text,
        )

    def test_latest_json_no_published_admin_password(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertIsNone(data["default_credentials"]["password"])
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("/root/clipcascade.creds", notes)
        self.assertIn("temurin-21-jdk", notes)

    def test_ct_banner_points_at_generated_creds(self):
        ct_text = CT_PATH.read_text(encoding="utf-8")
        self.assertNotIn("admin / admin123", ct_text)
        self.assertIn("/root/clipcascade.creds", ct_text)


FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  daemon-reload) exit 0 ;;
  enable)
    if [ "${FAKE_ENABLE_FAIL:-0}" = "1" ]; then
      echo "Failed to enable unit: simulated failure" >&2
      exit 1
    fi
    printf '1\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
  stop)
    printf '0\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
esac
exit 0
"""

FAKE_CURL = r"""#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_LOG"
url=""
method="GET"
data=""
for arg in "$@"; do
  case "$arg" in
    http://*|https://*) url="$arg" ;;
    POST) method="POST" ;;
    PUT) method="PUT" ;;
    password=*) data="${data} ${arg}" ;;
    *newPassword*) data="${data} ${arg}" ;;
  esac
done
case "$url" in
  */health)
    if [ "${FAKE_HEALTH_FAIL:-0}" = "1" ]; then exit 7; fi
    printf 'OK\n'
    ;;
  */login)
    if [ "$method" = "POST" ]; then
      case "$data" in
        *password=5ec73815fe122068a506d57c351bdae988495237ba77b483e2ae01c3df3e78999e9870990b7d99a86906b6cbe2080b1ca5487646bdc70bba185e069f87260dea*)
          printf '302'
          ;;
        *)
          printf '403'
          ;;
      esac
    else
      printf '<input type="hidden" name="_csrf" value="test-csrf-token" />\n'
    fi
    ;;
  */csrf-token)
    printf '{"headerName":"X-CSRF-TOKEN","token":"test-api-token"}\n'
    ;;
  */update-password)
    if [ "${FAKE_UPDATE_FAIL:-0}" = "1" ]; then
      echo "simulated update-password failure" >&2
      exit 22
    fi
    printf '%s\n' "$data" >> "$FAKE_STATE_DIR/update-data.log"
    printf 'OK\n'
    ;;
  *)
    echo "unexpected url: $url" >&2
    exit 99
    ;;
esac
exit 0
"""

FAKE_OPENSSL = """#!/bin/sh
echo "openssl $*" >> "$FAKE_LOG"
case "$1" in
  rand) printf '0123456789abcdef0123456789abcdef0123456789abcdef\\n'; exit 0 ;;
  dgst)
    printf 'SHA3-512(stdin)= '
    python3 -c 'import hashlib,sys; sys.stdout.write(hashlib.sha3_512(sys.stdin.buffer.read()).hexdigest() + "\\n")'
    exit 0
    ;;
esac
exit 0
"""

FAKE_SLEEP = """#!/bin/sh
exit 0
"""

FAKE_JQ = """#!/bin/sh
cat >/dev/null
printf 'test-api-token\\n'
exit 0
"""

DRIVER_PREAMBLE = """#!/usr/bin/env bash
msg_info() { echo "INFO $*"; }
msg_ok() { echo "OK $*"; }
msg_warn() { echo "WARN $*" >&2; }
msg_error() { echo "ERROR $*" >&2; }
"""


class ClipCascadeStartBehaviorTests(unittest.TestCase):
    """Run the extracted start+rotate block against fake stubs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.state_dir = root / "state"
        self.state_dir.mkdir()
        (self.state_dir / "active").write_text("0\n", encoding="utf-8")
        self.log = root / "calls.log"
        self.log.write_text("", encoding="utf-8")
        self.creds = root / "clipcascade.creds"

        for name, body in (
            ("systemctl", FAKE_SYSTEMCTL),
            ("curl", FAKE_CURL),
            ("openssl", FAKE_OPENSSL),
            ("jq", FAKE_JQ),
            ("sleep", FAKE_SLEEP),
        ):
            stub = self.bin_dir / name
            stub.write_text(body, encoding="utf-8")
            stub.chmod(stub.stat().st_mode | stat.S_IEXEC)

        block = extract_start_block(INSTALL_PATH.read_text(encoding="utf-8"))
        block = block.replace("/root/clipcascade.creds", str(self.creds))
        self.driver = root / "driver.sh"
        self.driver.write_text(DRIVER_PREAMBLE + block, encoding="utf-8")

    def run_block(self, **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_STATE_DIR"] = str(self.state_dir)
        for key, value in env_extra.items():
            env[key] = value
        return subprocess.run(
            ["bash", "-e", str(self.driver)],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def is_active(self):
        return (self.state_dir / "active").read_text(encoding="utf-8").strip() == "1"

    def calls_log(self):
        return self.log.read_text(encoding="utf-8")

    def test_enable_failure_exits_nonzero_without_rotation(self):
        result = self.run_block(FAKE_ENABLE_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.is_active())
        self.assertNotIn("/update-password", self.calls_log())

    def test_rotation_logs_in_with_digest_and_updates_password(self):
        result = self.run_block()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.is_active())
        log = self.calls_log()
        self.assertIn("password=5ec73815", log)  # SHA3-512(digest) of admin123
        self.assertIn("/update-password", log)
        update_data = (self.state_dir / "update-data.log").read_text(encoding="utf-8")
        self.assertIn(
            hashlib.sha3_512(
                b"0123456789abcdef0123456789abcdef0123456789abcdef"
            ).hexdigest(),
            update_data,
        )
        self.assertTrue(self.creds.exists())
        self.assertEqual(stat.S_IMODE(self.creds.stat().st_mode), 0o600)
        self.assertIn(
            "0123456789abcdef0123456789abcdef0123456789abcdef",
            self.creds.read_text(encoding="utf-8"),
        )

    def test_rotation_failure_stops_service_and_fails(self):
        result = self.run_block(FAKE_UPDATE_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(
            self.is_active(),
            "published admin123 must not be left active on rotation failure",
        )
        self.assertIn("systemctl stop clipcascade", self.calls_log())
        self.assertFalse(self.creds.exists())


if __name__ == "__main__":
    unittest.main()
