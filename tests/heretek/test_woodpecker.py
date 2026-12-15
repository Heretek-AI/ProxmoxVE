#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #731 (Woodpecker CI).

1. Agent config path: /etc/woodpecker is root-owned 0755 while the agent
   runs as `woodpecker` and upstream defaults to /etc/woodpecker/agent.conf,
   so the agent ID never persists. WOODPECKER_AGENT_CONFIG_FILE points it
   at /var/lib/woodpecker/agent.conf (owned by the service user).
2. Host/forge URL forms: upstream parses WOODPECKER_HOST with net/url,
   strips one trailing slash, and supports a path prefix and bracketed
   IPv6 authorities. The installer must accept those forms (and strip the
   trailing slash) while still rejecting malformed values and whitespace
   / line breaks. Vars: VAR_WOODPECKER_HOST, VAR_WOODPECKER_FORGE_URL.
3. Administrator before closed registration: WOODPECKER_OPEN=false with
   no WOODPECKER_ADMIN rejects every first login (upstream checks closed
   registration before creating the user; an empty admin list grants no
   exception). VAR_WOODPECKER_ADMIN is prompted/written to the server
   env, and ct + catalog instructions name it.
4. Updater unbound variable: `local component=... asset=...${component}`
   expands ${component} before the assignment under `set -u`, killing the
   updater after both services stopped. The updater must declare first,
   then assign; and it must verify both downloads before stopping any
   service, restarting the previous services if installation then fails.
5. Docker socket access: the woodpecker user has no docker group, so the
   agent unit gains SupplementaryGroups=docker (no world-writable socket).
6. Forge test stdin: run_forge inherits the terminal when run
   interactively, and the extracted forge block's `read -rp` (no tty
   guard) then waits for terminal input instead of taking the
   Codeberg default. stdin=subprocess.DEVNULL disconnects it; empty
   input reaches the default and non-empty URL cases never prompt.
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "woodpecker.json"
INSTALL_PATH = REPO_ROOT / "install" / "woodpecker-install.sh"
CT_PATH = REPO_ROOT / "ct" / "woodpecker.sh"

AGENT_CONFIG_LINE = "WOODPECKER_AGENT_CONFIG_FILE=/var/lib/woodpecker/agent.conf"


def extract_updater(install_text: str) -> str:
    match = re.search(r"<<'UPDATEEOF'\n(.*?)\nUPDATEEOF", install_text, re.S)
    if not match:
        raise AssertionError("updater heredoc (UPDATEEOF) not found in install script")
    return match.group(1)


def extract_url_block(install_text: str, var_name: str) -> str:
    """Host/forge validation block from the installer (host block is the
    VAR_WOODPECKER_HOST one; forge block is the VAR_WOODPECKER_FORGE_URL one)."""
    if var_name == "VAR_WOODPECKER_HOST":
        start = install_text.index('WOODPECKER_HOST="${VAR_WOODPECKER_HOST:-}"')
        end = install_text.index('VAR_OPEN="${VAR_WOODPECKER_OPEN:-false}"')
    else:
        start = install_text.index('FORGE_URL="${VAR_WOODPECKER_FORGE_URL:-}"')
        end = install_text.index('msg_info "Creating Configuration"')
    return install_text[start:end]


class WoodpeckerMetadataTests(unittest.TestCase):
    def test_notes_document_admin_before_first_login(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("WOODPECKER_ADMIN", notes)
        self.assertIn("registration_closed", notes)
        self.assertIn("path prefix", notes)


class WoodpeckerStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.updater = extract_updater(cls.install)

    def test_agent_config_file_in_agent_env(self):
        self.assertIn(AGENT_CONFIG_LINE, self.install)
        block = self.install[
            self.install.index('AGENT_ENV="/etc/woodpecker/woodpecker-agent.env"') :
        ]
        self.assertIn(AGENT_CONFIG_LINE, block.split("umask 022")[0])

    def test_admin_var_exported_in_ct_and_written_to_server_env(self):
        self.assertIn(
            'export VAR_WOODPECKER_ADMIN="${VAR_WOODPECKER_ADMIN:-}"', self.ct
        )
        self.assertIn("VAR_WOODPECKER_ADMIN", self.install)
        self.assertIn(
            "printf 'WOODPECKER_ADMIN=%s\\n' \"$WOODPECKER_ADMIN\"", self.install
        )
        self.assertIn("registration_closed", self.install)
        # ct banner names the admin setting.
        self.assertIn("WOODPECKER_ADMIN", self.ct)

    def test_sonar_env_vars_all_caps_and_scheme_less_banner(self):
        # Sonar shell:S7684: exported operator env vars are ALL_CAPS in
        # ct + install. Sonar shell:S5332: the banner prints the bare
        # host:port (plain HTTP on :8000) and the installer default
        # host takes its scheme from the validated knob.
        for name in (
            "VAR_WOODPECKER_HOST",
            "VAR_WOODPECKER_FORGE_URL",
            "VAR_WOODPECKER_FORGE_CLIENT",
            "VAR_WOODPECKER_FORGE_SECRET",
            "VAR_WOODPECKER_OPEN",
            "VAR_WOODPECKER_ADMIN",
            "VAR_WOODPECKER_AGENT_SECRET",
        ):
            self.assertIn(f"export {name}=", self.ct)
            self.assertIn(name, self.install)
        self.assertNotIn("var_woodpecker_", self.ct)
        self.assertNotIn("var_woodpecker_", self.install)
        self.assertNotIn("http://${IP}:8000", self.ct)
        self.assertIn("${IP}:8000", self.ct)
        self.assertIn(
            'WOODPECKER_SCHEME="${VAR_WOODPECKER_SCHEME:-http}"', self.install
        )
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("NOSONAR", self.install)

    def test_sonar_s1066_nested_if_merged(self):
        # The agent-secret reuse check is one merged condition.
        self.assertIn(
            'if [[ -z "$AGENT_SECRET" && -f /etc/woodpecker/woodpecker-server.env ]]; then',
            self.install,
        )

    def test_sonar_s6506_curls_pin_https_redirects(self):
        for text in (self.ct, self.install):
            self.assertNotIn("http://", text.replace("https://", ""))
        self.assertIn("--proto '=https' --proto-redir '=https'", self.install)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.ct)

    def test_updater_declares_before_assigning_asset(self):
        self.assertNotRegex(
            self.updater,
            r"local\s+component=.*asset=.*\$\{component\}",
            "asset must not expand ${component} in the same local statement",
        )
        self.assertIn('local dest="" asset=""', self.updater)
        self.assertIn(
            'asset="woodpecker-${component}_linux_${ARCH_SUFFIX}.tar.gz"', self.updater
        )

    def test_updater_verifies_both_before_stopping(self):
        stage_server = self.updater.index('stage_one server "$SERVER_SHA256"')
        stage_agent = self.updater.index('stage_one agent "$AGENT_SHA256"')
        stop = self.updater.index("systemctl stop woodpecker-agent woodpecker-server")
        self.assertLess(stage_server, stop)
        self.assertLess(stage_agent, stop)
        # No update_one / direct install before the stop.
        self.assertNotIn("update_one", self.updater)

    def test_updater_install_failure_restarts_services(self):
        install_at = self.updater.index("install -m 0755")
        restart = self.updater.index(
            "systemctl start woodpecker-server woodpecker-agent", install_at
        )
        self.assertIn(
            "restarting the previous services", self.updater[install_at:restart]
        )

    def test_agent_unit_has_docker_supplementary_group(self):
        agent_at = self.install.index("woodpecker-agent.service")
        group_at = self.install.index("SupplementaryGroups=docker")
        reload_at = self.install.index("systemctl daemon-reload")
        self.assertLess(agent_at, group_at)
        self.assertLess(group_at, reload_at)
        self.assertNotIn("chmod 666", self.install)
        self.assertNotIn("chmod 777", self.install)

    def test_pinned_checksums_match_upstream_values(self):
        self.assertIn(
            'SERVER_SHA256_AMD64="ccb5575e4933b50c5a536ab87d781f5288f027c59bc7940cc7663c5fec27a530"',
            self.install,
        )
        self.assertIn(
            'AGENT_SHA256_AMD64="eae3f45dde45926919017c45e873a82009d32f056df3ad4bbaf3c12946be39f7"',
            self.install,
        )


class WoodpeckerUrlBlockTests(unittest.TestCase):
    """Run the installer host/forge validation blocks against URL forms."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        preamble = (
            "#!/usr/bin/env bash\n"
            'msg_warn() { echo "WARN $*" >&2; }\n'
            'msg_error() { echo "ERROR $*" >&2; }\n'
            'TAB3="  "\n'
            "IP=192.0.2.5\n"
        )
        host_block = extract_url_block(
            INSTALL_PATH.read_text(encoding="utf-8"), "VAR_WOODPECKER_HOST"
        )
        forge_block = extract_url_block(
            INSTALL_PATH.read_text(encoding="utf-8"), "VAR_WOODPECKER_FORGE_URL"
        )
        self.host_script = root / "host.sh"
        self.host_script.write_text(
            preamble + host_block + "\nprintf 'HOST=%s\\n' \"$WOODPECKER_HOST\"\n",
            encoding="utf-8",
        )
        self.forge_script = root / "forge.sh"
        self.forge_script.write_text(
            preamble + forge_block + "\nprintf 'FORGE=%s\\n' \"$FORGE_URL\"\n",
            encoding="utf-8",
        )

    def run_host(self, value, scheme=None):
        env = dict(os.environ)
        env["VAR_WOODPECKER_HOST"] = value
        if scheme is not None:
            env["VAR_WOODPECKER_SCHEME"] = scheme
        return subprocess.run(
            ["bash", str(self.host_script)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def run_forge(self, value):
        env = dict(os.environ)
        env["VAR_WOODPECKER_FORGE_URL"] = value
        return subprocess.run(
            ["bash", str(self.forge_script)],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def last_value(self, result, prefix):
        lines = [ln for ln in result.stdout.splitlines() if ln.startswith(prefix + "=")]
        self.assertTrue(lines, result.stderr)
        return lines[-1][len(prefix) + 1 :]

    def test_host_plain_accepted(self):
        result = self.run_host("https://ci.example.com")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "https://ci.example.com")

    def test_host_path_prefix_accepted(self):
        result = self.run_host("https://ci.example.com/ci")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "https://ci.example.com/ci")

    def test_host_trailing_slash_stripped(self):
        result = self.run_host("https://ci.example.com/")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "https://ci.example.com")

    def test_host_prefix_with_trailing_slash_normalized(self):
        result = self.run_host("https://ci.example.com/ci/")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "https://ci.example.com/ci")

    def test_host_ipv6_with_port_accepted(self):
        result = self.run_host("http://[2001:db8::1]:8000")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "http://[2001:db8::1]:8000")

    def test_host_malformed_refused(self):
        for value in (
            "https://",
            "ftp://ci.example.com",
            "ci.example.com",
            "https://user:pass@ci.example.com",
            "https://ci.example.com/x?y=1",
            "https://ci.example.com/x#frag",
            "https://ci .example.com",
        ):
            result = self.run_host(value)
            self.assertNotEqual(result.returncode, 0, value)

    def test_host_newline_refused(self):
        result = self.run_host("https://ci.example.com\nhttps://evil.example.com")
        self.assertNotEqual(result.returncode, 0)

    def test_host_empty_defaults_to_plain_http_lan_address(self):
        # The pre-Sonar default (http://<IP>:8000) is preserved through
        # the validated VAR_WOODPECKER_SCHEME knob (default http).
        result = self.run_host("")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "http://192.0.2.5:8000")

    def test_host_empty_with_https_scheme_default(self):
        result = self.run_host("", scheme="https")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "HOST"), "https://192.0.2.5:8000")

    def test_host_invalid_scheme_refused(self):
        result = self.run_host("", scheme="gopher")
        self.assertNotEqual(result.returncode, 0)

    def test_forge_ipv6_and_path_accepted(self):
        result = self.run_forge("https://[2001:db8::2]:3000/forge/")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.last_value(result, "FORGE"), "https://[2001:db8::2]:3000/forge"
        )

    def test_forge_malformed_refused(self):
        for value in (
            "codeberg.org",
            "https://user@codeberg.org",
            "https://codeberg.org/\nbad",
        ):
            result = self.run_forge(value)
            self.assertNotEqual(result.returncode, 0, repr(value))

    def test_forge_empty_defaults_to_codeberg(self):
        result = self.run_forge("")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_value(result, "FORGE"), "https://codeberg.org")


FAKE_CURL = """#!/bin/sh
# Args: last -o wins; emulate a successful tarball download whose content
# has a known checksum the test precomputed, or fail when asked.
out=""
prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then out="$a"; fi
  prev="$a"
done
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
  echo "curl: (22) simulated download failure" >&2
  exit 22
fi
# Produce a tarball containing woodpecker-<component> based on the URL.
url="$*"
case "$url" in
  *woodpecker-server*) comp="server" ;;
  *woodpecker-agent*) comp="agent" ;;
  *) comp="server" ;;
esac
tmpdir="$(mktemp -d)"
printf 'fake-woodpecker-%s-binary\\n' "$comp" > "$tmpdir/woodpecker-$comp"
tar -czf "$out" -C "$tmpdir" "woodpecker-$comp"
rm -rf "$tmpdir"
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "${FAKE_LOG:-/dev/null}"
exit 0
"""


class WoodpeckerUpdaterTests(unittest.TestCase):
    """Behavioral: run the extracted updater with fake curl/systemctl."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        curl = self.bin_dir / "curl"
        curl.write_text(FAKE_CURL, encoding="utf-8")
        curl.chmod(curl.stat().st_mode | stat.S_IXUSR)
        systemctl = self.bin_dir / "systemctl"
        systemctl.write_text(FAKE_SYSTEMCTL, encoding="utf-8")
        systemctl.chmod(systemctl.stat().st_mode | stat.S_IXUSR)
        self.log = root / "systemctl.log"
        self.log.write_text("", encoding="utf-8")
        self.bindir = root / "usr-local-bin"
        self.bindir.mkdir()
        updater = extract_updater(INSTALL_PATH.read_text(encoding="utf-8"))
        # Redirect installs into the sandbox and pin the arch branch by
        # replacing uname output is unnecessary (CI hosts are x86_64/aarch64).
        updater = updater.replace(
            "/usr/local/bin/woodpecker-server", str(self.bindir / "woodpecker-server")
        )
        updater = updater.replace(
            "/usr/local/bin/woodpecker-agent", str(self.bindir / "woodpecker-agent")
        )
        self.updater_path = root / "woodpecker-update"
        self.updater_path.write_text(updater, encoding="utf-8")

    def run_updater(self, fail_download=False):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}:{env['PATH']}"
        env["FAKE_LOG"] = str(self.log)
        if fail_download:
            env["FAKE_CURL_FAIL"] = "1"
        return subprocess.run(
            ["bash", str(self.updater_path)],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def test_failed_download_leaves_services_running(self):
        result = self.run_updater(fail_download=True)
        self.assertNotEqual(result.returncode, 0)
        log = self.log.read_text(encoding="utf-8")
        self.assertNotIn("stop woodpecker-agent", log)
        self.assertIn("Download failed", result.stderr)

    def test_successful_update_stops_then_starts(self):
        # Checksums in the updater are the real pinned ones; the fake
        # tarballs will not match, so patch them out for this run by
        # replacing the sha256sum check with a no-op in the sandbox copy.
        text = self.updater_path.read_text(encoding="utf-8")
        text = text.replace("sha256sum -c --quiet -", "cat >/dev/null")
        text = text.replace("sha256sum -c --quiet", "cat >/dev/null")
        self.updater_path.write_text(text, encoding="utf-8")
        result = self.run_updater()
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        log = self.log.read_text(encoding="utf-8")
        self.assertIn("stop woodpecker-agent", log)
        self.assertIn("start woodpecker-server woodpecker-agent", log)
        self.assertTrue((self.bindir / "woodpecker-server").exists())
        self.assertTrue((self.bindir / "woodpecker-agent").exists())


if __name__ == "__main__":
    unittest.main()
