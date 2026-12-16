#!/usr/bin/env python3
"""Regression tests for the tldraw LXC installer (issue #507).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install tldraw with the exact pin variable (default 5.7.0,
    matching the formula and pkg/packages.json) and the per-package
    tldraw-latest release base, failing closed until published,
  * Node 24 is provisioned through setup_nodejs and both install/update
    refuse another major (the packaged launcher targets Node 24),
  * there is no secret generation: the env file holds only bind/state
    configuration, is seeded once with mode 0600, preserved across
    reinstalls, and state lives at /opt/tldraw/var/tldraw (rooms/ and
    assets/, mode 0700) outside the versioned tap keg,
  * host/port validation rejects malformed values and the env parsers
    fall back to the registry defaults 127.0.0.1/18113,
  * install and update gate on a bounded GET / probe (HTTP 200 + root
    mount marker) and the update rolls back only when current changed,
    then restarts and probes the previous version,
  * catalog metadata matches the ct resources, port, honest example
    limits (no auth, single test-room, SSRF unfurl, tldraw license)
    and the pinned-version manifest limitation.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "tldraw-install.sh"
CT = REPO_ROOT / "ct" / "tldraw.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "tldraw.json"


def _extract_function(text: str, name: str) -> str:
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


class TldrawInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(
        self, script: str, *, env: dict | None = None
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    # --- structural: headers / ct script -----------------------------

    def test_ct_first_three_lines_fixed_and_nsapp_pinned(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="tldraw"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_tldraw_host=", self.ct)
        self.assertIn("export var_tldraw_port=", self.ct)
        # NSAPP pin must sit after variables(), per the space-APP contract.
        self.assertLess(self.ct.index("variables()"), self.ct.index('NSAPP="tldraw"'))

    def test_install_source_contract(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertNotIn("source <(curl", self.installer)
        self.assertNotIn("build.func", self.installer)
        self.assertLess(
            self.installer.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_no_agent_ready_or_ascii_banner(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertIsNone(re.search(r"[█╔╗╚╝║═]{3,}", text), name)

    def test_no_backticks_in_shell_comments(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            for lineno, line in enumerate(text.splitlines(), 1):
                stripped = line.lstrip()
                if stripped.startswith("#"):
                    self.assertNotIn(
                        "`", line, f"{name}:{lineno} comment contains backtick"
                    )

    # --- structural: tap install pin + fail closed --------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('TLDRAW_VERSION="${TLDRAW_VERSION:-5.7.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install tldraw "$TLDRAW_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("tldraw-latest", self.installer)
        self.assertIn("tldraw-latest", self.ct)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("nothing was activated", self.installer)
        # Tap helper fetch is HTTPS-only with protocol restrictions.
        fetch = [
            line
            for line in self.installer.splitlines()
            if "heretek/lib/tap-pkg.func" in line
        ]
        self.assertTrue(fetch)
        joined = "\n".join(self.installer.splitlines())
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func",
            joined,
        )

    def test_version_validation_rejects_latest_and_malformed(self) -> None:
        self.assertIn('"$TLDRAW_VERSION" == "latest"', self.installer)
        self.assertIn("expected an exact version such as 5.7.0", self.installer)

    def test_node24_required(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('[[ "$node_major" != "24" ]]', self.installer)
        self.assertIn('[[ "$node_major" != "24" ]]', self.ct)

    # --- structural: updater pin + rollback/probe ---------------------

    def test_updater_pins_exact_version_and_release_base(self) -> None:
        body = self.ct.split("function update_script()", 1)[1]
        self.assertIn('local version="5.7.0"', body)
        self.assertIn(
            'tap_pkg_update tldraw "$version" "${TAP_ARCH:-linux-x86_64}"', body
        )
        self.assertIn("tldraw-latest", body)
        self.assertIn(
            "ln -sf /opt/tldraw/current/bin/tldraw /usr/local/bin/tldraw", body
        )
        self.assertIn("releases-shaped manifest", body)

    def test_updater_rolls_back_only_after_swap_and_probes(self) -> None:
        body = self.ct.split("function update_script()", 1)[1]
        self.assertIn("current_before=$(readlink /opt/tldraw/current", body)
        self.assertIn("current_after=$(readlink /opt/tldraw/current", body)
        self.assertIn('if [[ "$current_after" != "$current_before" ]]', body)
        self.assertIn(
            "Tap update failed before activation; current version unchanged", body
        )
        self.assertIn("tldraw_rollback_and_probe", body)
        helper = _extract_function(self.ct, "tldraw_rollback_and_probe")
        self.assertIn("tap_pkg_rollback tldraw", helper)
        self.assertIn(
            "ln -sf /opt/tldraw/current/bin/tldraw /usr/local/bin/tldraw", helper
        )
        self.assertIn("systemctl restart tldraw", helper)
        self.assertIn("tldraw_wait_for_health", helper)
        # The update path must restart and gate on the probe before success.
        self.assertIn("systemctl restart tldraw", body)
        self.assertIn("if tldraw_wait_for_health; then", body)
        self.assertIn("Updated successfully!", body)

    def test_health_probe_bounded_and_marker_based(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            fn = _extract_function(text, "tldraw_health_once")
            self.assertIn("--proto '=http'", fn)
            self.assertIn("--proto-redir '=http'", fn)
            self.assertIn("--connect-timeout 2", fn)
            self.assertIn("--max-time 5", fn)
            self.assertIn('id="root"', fn)
            self.assertIn('"$code" == "200"', fn)
            wait = _extract_function(text, "tldraw_wait_for_health")
            self.assertIn("SECONDS + 120", wait)
            self.assertIn("tldraw_health_once", wait)

    def test_health_once_behavior(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                fn = _extract_function(source, "tldraw_health_once")
                cases = [
                    ('<html><div id="root"></div></html>\n200', 0),
                    ('<html><div id="root"></div></html>\n503', 1),
                    ("Not Found\n200", 1),
                    ("\n", 1),
                ]
                for out, expected in cases:
                    body, _, code = out.rpartition("\n")
                    script = (
                        'curl() { printf \'%s\\n%s\' "$PROBE_BODY" "$PROBE_CODE"; }\n'
                        + fn
                        + "\ntldraw_health_once http://127.0.0.1:18113/\nexit $?\n"
                    )
                    env = os.environ.copy()
                    env["PROBE_BODY"] = body
                    env["PROBE_CODE"] = code
                    proc = self.run_bash(script, env=env)
                    self.assertEqual(proc.returncode, expected, (out, proc.stderr))

    # --- behavioral: host/port validation and env parsing -------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "tldraw_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if tldraw_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "tldraw_port_valid")
        script = (
            "msg_error() { printf 'ERR:%s\\n' \"$*\" >&2; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if tldraw_port_valid PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        valid = ["1", "18113", "65535"]
        invalid = ["", "0", "65536", "-1", "abc", "18113x"]
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        names = (
            "tldraw_env_value",
            "tldraw_env_host",
            "tldraw_env_port",
            "tldraw_probe_host",
        )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "tldraw.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nTLDRAW_ENV_FILE="{env_file}"\n'
                + "TLDRAW_HOST=127.0.0.1\nTLDRAW_PORT=18113\n"
                + 'printf "host=%s\\n" "$(tldraw_env_host)"\n'
                + 'printf "port=%s\\n" "$(tldraw_env_port)"\n'
                + 'printf "probe=%s\\n" "$(tldraw_probe_host "$(tldraw_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_defaults_overrides_and_malformed(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            if name == "ct":
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in (
                        "tldraw_env_value",
                        "tldraw_config_host",
                        "tldraw_config_port",
                        "tldraw_probe_host",
                    )
                )
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "tldraw.env"
                    env_file.write_text(
                        "TLDRAW_HOST=0.0.0.0\nTLDRAW_PORT=18114\n", encoding="utf-8"
                    )
                    script = (
                        helpers
                        + f'\nTLDRAW_ENV_FILE="{env_file}"\n'
                        + "TLDRAW_DEFAULT_HOST=127.0.0.1\nTLDRAW_DEFAULT_PORT=18113\n"
                        + 'printf "host=%s\\n" "$(tldraw_config_host)"\n'
                        + 'printf "port=%s\\n" "$(tldraw_config_port)"\n'
                        + 'printf "probe=%s\\n" "$(tldraw_probe_host "$(tldraw_config_host)")"\n'
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    out = dict(
                        line.split("=", 1)
                        for line in proc.stdout.splitlines()
                        if "=" in line
                    )
                self.assertEqual(
                    out, {"host": "0.0.0.0", "port": "18114", "probe": "127.0.0.1"}
                )
                continue
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "TLDRAW_HOST=127.0.0.1\nTLDRAW_PORT=18113\n",
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18113", "probe": "127.0.0.1"},
                )
                out = self._run_env_helpers(
                    source,
                    "TLDRAW_HOST=192.168.31.10\nTLDRAW_PORT=28113\nTLDRAW_PORT=18114\n",
                )
                self.assertEqual(
                    out,
                    {
                        "host": "192.168.31.10",
                        "port": "18114",
                        "probe": "192.168.31.10",
                    },
                )
                for content in (
                    "TLDRAW_HOST=not a host\nTLDRAW_PORT=abc\n",
                    "TLDRAW_HOST=127.0.0.1\nTLDRAW_PORT=99999\n",
                    "TLDRAW_HOST=127.0.0.1\nTLDRAW_PORT=0\n",
                    "",
                ):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["port"], "18113")
                    self.assertEqual(out["probe"], "127.0.0.1")

    # --- structural: env/config seeding, preservation, permissions -----

    def test_env_and_state_seeding_preserved_with_permissions(self) -> None:
        self.assertIn('TLDRAW_ENV_FILE="/opt/tldraw/tldraw.env"', self.installer)
        self.assertIn('TLDRAW_VAR_DIR="/opt/tldraw/var/tldraw"', self.installer)
        self.assertIn(
            'mkdir -p "$TLDRAW_VAR_DIR/rooms" "$TLDRAW_VAR_DIR/assets"', self.installer
        )
        self.assertIn(
            'chmod 700 "$TLDRAW_VAR_DIR" "$TLDRAW_VAR_DIR/rooms" "$TLDRAW_VAR_DIR/assets"',
            self.installer,
        )
        self.assertIn('if [[ -s "$TLDRAW_ENV_FILE" ]]; then', self.installer)
        self.assertIn("preserved", self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$TLDRAW_ENV_FILE"', self.installer)
        self.assertIn("printf 'TLDRAW_HOST=%s\\n' \"$TLDRAW_HOST\"", self.installer)
        self.assertIn("printf 'TLDRAW_PORT=%s\\n' \"$TLDRAW_PORT\"", self.installer)
        self.assertIn("printf 'TLDRAW_VAR=%s\\n' \"$TLDRAW_VAR_DIR\"", self.installer)
        self.assertIn(
            "printf 'TLDRAW_ROOMS_DIR=%s\\n' \"$TLDRAW_VAR_DIR/rooms\"",
            self.installer,
        )
        self.assertIn(
            "printf 'TLDRAW_ASSETS_DIR=%s\\n' \"$TLDRAW_VAR_DIR/assets\"",
            self.installer,
        )
        # The env file intentionally holds no secret and the installer
        # generates none (no openssl rand, no credentials file).
        self.assertNotIn("openssl rand", self.installer)
        self.assertNotIn("credentials.txt", self.installer)
        self.assertNotIn("SECRET", self.installer)

    def test_service_unit_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${TLDRAW_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/tldraw", self.installer)
        self.assertIn("WorkingDirectory=/opt/tldraw", self.installer)
        self.assertIn("systemctl enable -q tldraw", self.installer)
        self.assertIn("systemctl restart tldraw", self.installer)

    # --- metadata -----------------------------------------------------

    def test_catalog_metadata_matches_contract(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "tldraw")
        self.assertEqual(meta["slug"], "tldraw")
        self.assertEqual(meta["categories"], [12])
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18113)
        self.assertEqual(meta["documentation"], "https://github.com/tldraw/tldraw")
        self.assertEqual(meta["website"], "https://tldraw.dev")
        self.assertIsNone(meta["logo"])
        self.assertEqual(meta["config_path"], "/opt/tldraw/tldraw.env")
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertTrue(meta["install_methods"])
        method = meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/tldraw.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 1, "ram": 1024, "hdd": 8, "os": "Debian", "version": "13"},
        )
        # Resources must match the ct script var_* defaults.
        for var, value in (
            ("cpu", "1"),
            ("ram", "1024"),
            ("disk", "8"),
            ("os", "debian"),
            ("version", "13"),
        ):
            self.assertIn(f'var_{var}="${{var_{var}:-{value}}}"', self.ct)
        description = meta["description"]
        for token in (
            "5.7.0",
            "simple-server-example",
            "homebrew-tap",
            "18113",
            "Node 24",
            "/opt/tldraw/tldraw.env",
            "/opt/tldraw/var/tldraw",
            "node:sqlite",
            "test-room",
            "tldraw SDK",
        ):
            self.assertIn(token, description)
        notes = meta["notes"]
        self.assertTrue(notes)
        for note in notes:
            self.assertIn(note["type"], {"warning", "info", "success", "danger"})
            self.assertIsInstance(note["text"], str)
            self.assertTrue(note["text"].strip())
        combined = "\n".join(note["text"] for note in notes)
        for token in (
            "no account system",
            "no authentication",
            "test-room",
            "127.0.0.1:18113",
            "TLS",
            "tldraw license",
            "licence key",
            "/unfurl",
            "SSRF",
            "/opt/tldraw/tldraw.env",
            "/opt/tldraw/var/tldraw",
            "5.7.0",
            "releases-shaped manifest",
            "fails closed",
        ):
            self.assertIn(token, combined)
        self.assertTrue(any(n["type"] == "warning" for n in notes))


if __name__ == "__main__":
    unittest.main(verbosity=2)
