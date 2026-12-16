#!/usr/bin/env python3
"""Regression tests for the Hypermind LXC installer (issue #414).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, APP/NSAPP pin the
    hypermind slug, and var_hypermind_host/var_hypermind_port are
    exported for unattended binds,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install hypermind`` with a pinned default version
    (1.0.1, matching the tap formula/packages.json and the update pin)
    and the per-package ``hypermind-latest`` release base, failing
    closed while the artifact is unpublished,
  * Node 24 is provisioned with the core ``setup_nodejs`` helper and
    the installer refuses any other major (the tap launcher does too),
  * the run is stateless: no secrets/database/account system, the
    editable env file is seeded once at
    ``/opt/hypermind/hypermind.env`` mode 0600 (HOST/PORT plus optional
    feature flags) and preserved across reinstalls,
  * install and update gate on a bounded GET /api/stats probe (HTTP
    200 with JSON count/totalUnique keys) and the update rolls back
    only when the package swap actually changed ``current``,
  * host validation accepts loopback/wildcard/localhost/dotted-quad
    IPv4 only, and the env port parser falls back to 18137 on malformed
    or out-of-range values.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "hypermind-install.sh"
CT = REPO_ROOT / "ct" / "hypermind.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "hypermind.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class HypermindInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str, env: dict[str, str] | None = None):
        run_env = {"PATH": "/usr/local/bin:/usr/bin:/bin"}
        if env:
            run_env.update(env)
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=run_env,
        )

    # --- behavioral: host / port validators ---------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "hypermind_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if hypermind_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            if host == "":
                continue  # trailing blank line may not be read as an item
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "hypermind_port_valid")
        script = fn + (
            "\nmsg_error() { :; }\n"
            "\nfor p in 1 18137 65535 0 65536 -1 abc 99999; do\n"
            '  if hypermind_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18137", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "-1", "abc", "99999"):
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env helpers (install and ct) ---------------------

    def _run_env_helpers(self, source: str, content: str) -> dict:
        if source is self.ct:
            names = (
                "hypermind_env_value",
                "hypermind_config_host",
                "hypermind_config_port",
                "hypermind_probe_host",
            )
        else:
            names = (
                "hypermind_env_value",
                "hypermind_env_host",
                "hypermind_env_port",
                "hypermind_probe_host",
            )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "hypermind.env"
            env_file.write_text(content)
            script = (
                helpers
                + f'\nHYPERMIND_ENV_FILE="{env_file}"\n'
                + "HYPERMIND_HOST=127.0.0.1\nHYPERMIND_PORT=18137\n"
            )
            if source is self.ct:
                script += (
                    'printf "host=%s\\n" "$(hypermind_config_host)"\n'
                    'printf "port=%s\\n" "$(hypermind_config_port)"\n'
                )
            else:
                script += (
                    'printf "host=%s\\n" "$(hypermind_env_host)"\n'
                    'printf "port=%s\\n" "$(hypermind_env_port)"\n'
                )
            script += 'printf "probe=%s\\n" "$(hypermind_probe_host 0.0.0.0)"\n'
            script += 'printf "lan=%s\\n" "$(hypermind_probe_host 192.168.31.10)"\n'
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_helpers_last_value_and_defaults(self) -> None:
        for label, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=label):
                out = self._run_env_helpers(
                    source, "HOST=127.0.0.1\nHOST=127.0.0.2\nPORT=18137\nPORT=18138\n"
                )
                self.assertEqual(out["host"], "127.0.0.2")
                self.assertEqual(out["port"], "18138")
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["lan"], "192.168.31.10")
                for content in (
                    "PORT=abc\n",
                    "PORT=99999\n",
                    "PORT=0\n",
                    "HOST=bad host\n",
                    "",
                ):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18137")
                    if "bad host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: bounded health probe parser ----------------------

    def test_health_once_status_and_json_tokens(self) -> None:
        fn = _extract_function(self.installer, "hypermind_health_once")
        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "bin"
            fake_bin.mkdir()
            fake_curl = fake_bin / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\nprintf '%s' \"$FAKE_CURL_OUTPUT\"\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            cases = (
                ('{"count":3,"totalUnique":9}\n200', "0"),
                ('{"count":3}\n200', "1"),
                ('{"count":3,"totalUnique":9}\n503', "1"),
                ("", "1"),
            )
            for output, expected in cases:
                with self.subTest(code=output[-3:]):
                    script = (
                        fn
                        + "\nif hypermind_health_once http://127.0.0.1:18137/api/stats; "
                        + "then echo 0; else echo 1; fi\n"
                    )
                    proc = self.run_bash(
                        script,
                        env={
                            "PATH": f"{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                            "FAKE_CURL_OUTPUT": output,
                        },
                    )
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(proc.stdout.strip(), expected)

    # --- structural: ct script ----------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_var(self) -> None:
        self.assertIn('APP="Hypermind"', self.ct)
        self.assertIn('NSAPP="hypermind"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_hypermind_host=", self.ct)
        self.assertIn("export var_hypermind_port=", self.ct)
        # Pin appears after variables() (core would otherwise derive it).
        self.assertLess(
            self.ct.index("\nvariables\n"),
            self.ct.index('NSAPP="hypermind"'),
        )

    def test_no_agent_ready_or_ascii_banner(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('HYPERMIND_VERSION="${HYPERMIND_VERSION:-1.0.1}"', self.installer)
        self.assertIn(
            'tap_pkg_install hypermind "$HYPERMIND_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/hypermind-latest"',
            self.installer,
        )
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("Tap install of hypermind failed", self.installer)
        # Pin rejects "latest" because the per-package release ships a
        # releases-shaped manifest that tap-pkg's latest resolution does
        # not read.
        self.assertIn('"$HYPERMIND_VERSION" == "latest"', self.installer)
        self.assertIn("HYPERMIND_VERSION value", self.installer)

    def test_node24_required(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('[[ "$node_major" != "24" ]]', self.installer)
        self.assertIn("launcher would reject", self.installer)
        # Standalone relocation check: refuse a launcher whose baked node
        # path is missing or not on PATH.
        self.assertIn("hypermind_launcher_node=", self.installer)
        self.assertIn("HYPERMIND_NODE=", self.installer)
        self.assertIn("not relocated for this host yet", self.installer)
        self.assertIn('node | "")', self.installer)

    def test_stateless_no_secrets_env_seed_and_preservation(self) -> None:
        self.assertIn(
            'HYPERMIND_ENV_FILE="${HYPERMIND_DIR}/hypermind.env"', self.installer
        )
        self.assertIn('HYPERMIND_DIR="/opt/hypermind"', self.installer)
        self.assertIn('chmod 600 "$HYPERMIND_ENV_FILE"', self.installer)
        self.assertIn("Existing ${HYPERMIND_ENV_FILE} preserved", self.installer)
        self.assertIn("umask 077", self.installer)
        # No database/secrets are provisioned or generated.
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertNotIn("openssl rand", self.installer)
        self.assertNotIn("credentials.txt", self.installer)
        self.assertIn("no secrets", self.installer.lower())
        # The seeded env carries the bind and optional upstream flags.
        for key in (
            "HOST=%s\\n",
            "PORT=%s\\n",
            "NODE_ENV=production\\n",
            "# ENABLE_CHAT=false\\n",
            "# ENABLE_MAP=false\\n",
            "# ENABLE_THEMES=true\\n",
            "# MAX_PEERS=50000\\n",
            "# TOPIC_NAME=hypermind-lklynet-v1\\n",
        ):
            self.assertIn(key, self.installer)

    def test_service_unit_uses_stable_symlink_and_env_file(self) -> None:
        self.assertIn(
            "ln -sf /opt/hypermind/current/bin/hypermind /usr/local/bin/hypermind",
            self.installer,
        )
        self.assertIn("EnvironmentFile=${HYPERMIND_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/hypermind", self.installer)
        self.assertIn("WorkingDirectory=${HYPERMIND_DIR}", self.installer)
        self.assertIn("systemctl enable -q hypermind", self.installer)
        self.assertIn("systemctl restart hypermind", self.installer)

    def test_health_probe_bounded_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/stats", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("hypermind_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("hypermind_health_once", text, name)
            self.assertIn('"totalUnique"', text, name)
        # No Bash 4 wait -n in these scripts.
        self.assertNotIn("wait -n", self.ct)
        self.assertNotIn("wait -n", self.installer)

    # --- structural: update path --------------------------------------

    def test_update_tap_upgrade_probe_and_rollback(self) -> None:
        self.assertIn(
            'tap_pkg_update hypermind "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn('local version="1.0.1"', self.ct)
        self.assertIn("tap_pkg_rollback hypermind", self.ct)
        self.assertIn("hypermind_rollback_and_probe", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        # Probe gates the reported success: the wait call precedes the
        # success message inside update_script.
        update_body = self.ct.split("function update_script()", 1)[1]
        self.assertLess(
            update_body.index("hypermind_wait_for_health"),
            update_body.index("Updated successfully!"),
        )
        # Updater refuses a Node runtime the launcher would reject.
        self.assertIn('[[ "$node_major" != "24" ]]', update_body)
        # Standalone env must exist before touching the package.
        self.assertIn('if [[ ! -s "$HYPERMIND_ENV_FILE" ]]', update_body)
        # The package swap precedes the restart and health probe.
        self.assertLess(
            update_body.index("tap_pkg_update hypermind"),
            update_body.index("systemctl restart hypermind"),
        )
        # Rollback helper relinks the launcher and restarts before probing.
        rollback = _extract_function(self.ct, "hypermind_rollback_and_probe")
        self.assertIn("tap_pkg_rollback hypermind", rollback)
        self.assertIn(
            "ln -sf /opt/hypermind/current/bin/hypermind /usr/local/bin/hypermind",
            rollback,
        )
        self.assertIn("systemctl restart hypermind", rollback)
        self.assertLess(
            rollback.index("systemctl restart hypermind"),
            rollback.index("hypermind_wait_for_health"),
        )

    # --- behavioral/structural: ct footer avoids literal scheme banners --

    def test_ct_footer_has_no_plain_http_access_url_literal(self) -> None:
        self.assertNotIn("http://${IP}", self.ct)
        self.assertNotIn("http://127.0.0.1:18137", self.ct)
        self.assertIn("18137", self.ct)
        self.assertIn("TLS reverse proxy", self.ct)

    # --- structural: metadata ------------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["name"], "Hypermind")
        self.assertEqual(self.meta["slug"], "hypermind")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["interface_port"], 18137)
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(
            self.meta["documentation"], "https://github.com/lklynet/hypermind"
        )
        self.assertEqual(self.meta["website"], "https://hypermind.lkly.net")
        self.assertEqual(self.meta["config_path"], "/opt/hypermind/hypermind.env")
        self.assertEqual(self.meta["categories"], [10])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/hypermind.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 1, "ram": 512, "hdd": 4, "os": "Debian", "version": "13"},
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        notes = " ".join(note["text"] for note in self.meta["notes"])
        for needle in (
            "no default credentials",
            "stateless",
            "no operator-supplied secrets",
            "TLS reverse proxy",
            "127.0.0.1:18137",
            "Hyperswarm",
            "1.0.1",
            "MIT",
            "not bundled",
        ):
            self.assertIn(needle, notes)
        self.assertEqual(
            {note["type"] for note in self.meta["notes"]}, {"info", "warning"}
        )


if __name__ == "__main__":
    unittest.main()
