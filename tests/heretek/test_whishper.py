#!/usr/bin/env python3
"""Regression tests for the Whishper LXC installer (issue #654).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned after
    ``variables()`` so the slug matches the install script, and the
    optional bind overrides are exported for the guest install,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install whishper`` with the exact 4.4.0 pin (the
    per-package whishper-latest release ships a releases-shaped manifest
    so latest resolution fails closed) and the per-package release base,
    failing closed when the artifact is missing; updates use
    ``tap_pkg_update`` with the same pin, never resolve latest, and
    preserve/roll back current conditionally,
  * the required host tools from the formula caveats are provisioned:
    CPython 3.12 via uv symlinked as python3.12 (world-traversable for
    the service user), Node.js 24 via setup_nodejs, and ffmpeg via apt,
  * the runtime env file lives outside the versioned tap keg at the
    stable path /opt/whishper/whishper.env, is mode 0600, is seeded
    once with WHISHPER_VAR/WHISHPER_HOST/WHISHPER_PORT/ANYSUB_DEVICE,
    and never overwrites operator edits; WHISHPER_VAR pins the runtime
    tree to /opt/whishper/var/whishper outside the versioned keg,
  * host validation accepts loopback/wildcard/localhost/dotted-quad
    IPv4 literals (and refuses IPv6/paths/names that would break the
    launcher's BETTER_AUTH_URL construction), port validation is range
    checked, and env parsing falls back to 127.0.0.1:18016,
  * the non-root whishper system user owns the runtime tree and runs
    first-run ``whishper-setup`` via runuser as that user (never root),
    and the systemd unit runs the packaged supervisor as User=whishper,
  * install and update gate on a bounded GET /api/health probe checking
    HTTP 200 and the status/ok tokens, and the update refreshes the
    runtime and rolls back (with a fresh setup, restart, and probe)
    when setup, restart, or the probe fails after a swap,
  * catalog metadata matches the script defaults, interface port 18016,
    and records the first-run PyTorch runtime/model download, the
    setup-code flow, secrets/config persistence, loopback/TLS warning,
    releases-shaped manifest pin limitation, license AGPL-3.0-only, and
    resource/system requirements.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "whishper-install.sh"
CT = REPO_ROOT / "ct" / "whishper.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "whishper.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` or ``function name() { ... }`` block.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template or case arms contain braces intact.
    """
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class WhishperInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host / port validators --------------------------

    def _validator_results(self, function: str, values: list[str]) -> list[str]:
        fn = _extract_function(self.installer, function)
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            f'  if {function} "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(values) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.splitlines()

    def test_host_validation(self) -> None:
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.255",
            "255.255.255.255",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "127.0.0.1:18016",
            "example.com",
            "host name",
            "::1",
            "[::1]",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        lines = self._validator_results("whishper_host_valid", valid + invalid)
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "whishper_port_valid")
        valid = ["1", "18016", "65535"]
        invalid = ["0", "65536", "99999", "", "abc", "-1", "18016x", "5173.0"]
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$1\" >&2; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if whishper_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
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
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env parsing + probe host (installer & ct) --------

    def _run_env_helpers(self, source: str, env_content: str | None) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "whishper_env_value",
                "whishper_env_host",
                "whishper_env_port",
                "whishper_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whishper.env"
            if env_content is not None:
                env_file.write_text(env_content)
            script = (
                helpers
                + f'\nWHISHPER_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(whishper_env_host)"\n'
                + 'printf "port=%s\\n" "$(whishper_env_port)"\n'
                + 'printf "probe=%s\\n" "$(whishper_probe_host "$(whishper_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "WHISHPER_HOST=127.0.0.1\nWHISHPER_PORT=18016\nANYSUB_DEVICE=cpu\n",
                None,
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(
                        out,
                        {"host": "127.0.0.1", "port": "18016", "probe": "127.0.0.1"},
                    )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "WHISHPER_HOST=0.0.0.0\nWHISHPER_PORT=5173\n"
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "5173")
                out = self._run_env_helpers(
                    source, "WHISHPER_HOST=192.168.31.10\nWHISHPER_PORT=18016\n"
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_env_helpers(
                    source, "WHISHPER_HOST=localhost\nWHISHPER_PORT=18016\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")

    def test_env_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "WHISHPER_HOST=not a host\nWHISHPER_PORT=18016\n",
                "WHISHPER_HOST=127.0.0.1\nWHISHPER_PORT=abc\n",
                "WHISHPER_HOST=127.0.0.1\nWHISHPER_PORT=99999\n",
                "WHISHPER_HOST=127.0.0.1\nWHISHPER_PORT=0\n",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18016")
                    if "not a host" in content:
                        self.assertEqual(out["host"], "127.0.0.1")

    def test_ct_and_install_share_runtime_helpers(self) -> None:
        for fn in (
            "whishper_env_value",
            "whishper_env_host",
            "whishper_env_port",
            "whishper_probe_host",
            "whishper_health_once",
            "whishper_wait_for_health",
            "whishper_link_bins",
            "whishper_run_setup",
        ):
            with self.subTest(fn=fn):
                self.assertEqual(
                    _extract_function(self.installer, fn),
                    _extract_function(self.ct, fn),
                )

    # --- behavioral: health probe -------------------------------------

    def test_health_once_requires_200_and_ok_body(self) -> None:
        fn = _extract_function(self.installer, "whishper_health_once")
        cases = [
            ('{"status":"ok"}', "200", 0),
            ('{"status": "ok"}', "200", 0),
            ('{"status":"unavailable"}', "503", 1),
            ('{"status":"ok"}', "503", 1),
            ('{"status":"degraded"}', "200", 1),
            ("", "000", 1),
        ]
        for body, code, expected_rc in cases:
            with (
                self.subTest(body=body, code=code),
                tempfile.TemporaryDirectory() as tmp,
            ):
                args_file = Path(tmp) / "curl_args"
                script = (
                    fn
                    + f'\nargs_file="{args_file}"\n'
                    + 'curl() { printf \'%s\\n\' "$@" > "$args_file";'
                    + f" printf '%s\\n%s' '{body}' '{code}'; }}\n"
                    + "whishper_health_once http://127.0.0.1:18016/api/health\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, expected_rc, proc.stderr)
                args = args_file.read_text().splitlines()
                self.assertIn("--connect-timeout", args)
                self.assertIn("--max-time", args)
                self.assertIn("2", args)
                self.assertIn("5", args)
                self.assertIn("--proto", args)
                self.assertIn("=http", args)
                self.assertIn("--proto-redir", args)

    def test_wait_for_health_probes_configured_host(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "whishper_env_value",
                    "whishper_env_host",
                    "whishper_env_port",
                    "whishper_probe_host",
                    "whishper_wait_for_health",
                )
            )
            for bind, expected in (
                ("127.0.0.1", "http://127.0.0.1:18016/api/health"),
                ("0.0.0.0", "http://127.0.0.1:18016/api/health"),
                (
                    "192.168.31.10",
                    "http://192.168.31.10:18016/api/health",
                ),
            ):
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "whishper.env"
                        env_file.write_text(
                            f"WHISHPER_HOST={bind}\nWHISHPER_PORT=18016\n"
                        )
                        calls = Path(tmp) / "calls"
                        script = (
                            helpers
                            + f'\nWHISHPER_ENV_FILE="{env_file}"\n'
                            + f'calls="{calls}"\n'
                            + "sleep() { :; }\n"
                            + 'whishper_health_once() { printf "%s\\n" "$1" >> "$calls"; return 0; }\n'
                            + "whishper_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(calls.read_text().splitlines(), [expected])

    def test_health_wait_is_bounded_by_deadline(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                fn = _extract_function(source, "whishper_wait_for_health")
                self.assertIn("SECONDS + 180", fn)
                script = (
                    "whishper_env_host() { echo 127.0.0.1; }\n"
                    "whishper_env_port() { echo 18016; }\n"
                    "whishper_probe_host() { echo 127.0.0.1; }\n"
                    "whishper_health_once() { return 1; }\n"
                    "SECONDS=0\n"
                    "sleep() { SECONDS=$((SECONDS + 60)); }\n"
                    + fn
                    + "\nwhishper_wait_for_health\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 1, proc.stderr)

    # --- behavioral: runtime setup invocation -------------------------

    def _run_setup_capture(self, source: str, host: str, port: str) -> list[str]:
        helpers = "\n".join(
            _extract_function(source, fn)
            for fn in (
                "whishper_env_value",
                "whishper_env_host",
                "whishper_env_port",
                "whishper_run_setup",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whishper.env"
            env_file.write_text(
                f"WHISHPER_VAR=/opt/whishper/var/whishper\n"
                f"WHISHPER_HOST={host}\nWHISHPER_PORT={port}\nANYSUB_DEVICE=cpu\n"
            )
            args_file = Path(tmp) / "runuser_args"
            script = (
                'runuser() { printf \'%s\\n\' "$@" > "$args_file"; return 0; }\n'
                + helpers
                + f'\nWHISHPER_USER="whishper"\nWHISHPER_ENV_FILE="{env_file}"\nargs_file="{args_file}"\n'
                + "whishper_run_setup\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            return args_file.read_text().splitlines()

    def test_run_setup_uses_non_root_user_and_pinned_var(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                args = self._run_setup_capture(source, "0.0.0.0", "5173")
                self.assertEqual(args[:4], ["-u", "whishper", "--", "env"])
                self.assertIn("HOME=/opt/whishper/var/whishper", args)
                self.assertIn("WHISHPER_VAR=/opt/whishper/var/whishper", args)
                self.assertIn("WHISHPER_HOST=0.0.0.0", args)
                self.assertIn("WHISHPER_PORT=5173", args)
                self.assertIn("ANYSUB_DEVICE=cpu", args)
                self.assertEqual(args[-1], "/opt/whishper/current/bin/whishper-setup")

    def test_run_setup_propagates_failure(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in (
                        "whishper_env_value",
                        "whishper_env_host",
                        "whishper_env_port",
                        "whishper_run_setup",
                    )
                )
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "whishper.env"
                    env_file.write_text(
                        "WHISHPER_HOST=127.0.0.1\nWHISHPER_PORT=18016\n"
                    )
                    script = (
                        "runuser() { return 7; }\n"
                        + helpers
                        + f'\nWHISHPER_USER="whishper"\nWHISHPER_ENV_FILE="{env_file}"\n'
                        + "whishper_run_setup\n"
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 7, proc.stderr)

    # --- behavioral: env seeding --------------------------------------

    def test_seed_env_writes_mode600_file(self) -> None:
        fn = _extract_function(self.installer, "whishper_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whishper.env"
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$1\" >&2; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$1\" >&2; }\n"
                + fn
                + f'\nWHISHPER_ENV_FILE="{env_file}"\n'
                + 'WHISHPER_VAR_DIR="/opt/whishper/var/whishper"\n'
                + 'WHISHPER_HOST="127.0.0.1"\n'
                + 'WHISHPER_PORT="18016"\n'
                + "whishper_seed_env\n"
                + 'cat "$WHISHPER_ENV_FILE"\n'
                + 'stat -c %a "$WHISHPER_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            mode = int(lines[-1], 8)
            content = "\n".join(lines[:-1])
            self.assertEqual(mode, 0o600)
            self.assertIn("WHISHPER_VAR=/opt/whishper/var/whishper", content)
            self.assertIn("WHISHPER_HOST=127.0.0.1", content)
            self.assertIn("WHISHPER_PORT=18016", content)
            self.assertIn("ANYSUB_DEVICE=cpu", content)

    def test_seed_env_preserves_existing_file_and_tightens_mode(self) -> None:
        fn = _extract_function(self.installer, "whishper_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "whishper.env"
            existing = (
                "# operator edit\nWHISHPER_HOST=192.168.31.10\nWHISHPER_PORT=5173\n"
            )
            env_file.write_text(existing)
            env_file.chmod(0o644)
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$1\" >&2; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$1\" >&2; }\n"
                + fn
                + f'\nWHISHPER_ENV_FILE="{env_file}"\n'
                + 'WHISHPER_VAR_DIR="/opt/whishper/var/whishper"\n'
                + 'WHISHPER_HOST="127.0.0.1"\n'
                + 'WHISHPER_PORT="18016"\n'
                + "whishper_seed_env\n"
                + 'stat -c %a "$WHISHPER_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Existing", result.stderr)
            self.assertEqual(int(result.stdout.strip(), 8), 0o600)
            self.assertEqual(env_file.read_text(), existing)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_bind_vars(self) -> None:
        self.assertIn('APP="Whishper"', self.ct)
        self.assertIn('NSAPP="whishper"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_whishper_host=", self.ct)
        self.assertIn("export var_whishper_port=", self.ct)
        self.assertLess(self.ct.index("variables\n"), self.ct.index('NSAPP="whishper"'))

    def test_install_first_lines_and_functions_idiom(self) -> None:
        lines = self.installer.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(lines[1], "")
        self.assertEqual(lines[2], "# Author: BillyOutlast")
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_exact_pin_and_release_base(self) -> None:
        self.assertIn('WHISHPER_VERSION="${WHISHPER_VERSION:-4.4.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install whishper "$WHISHPER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("whishper-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("failed (nothing was activated)", self.installer)
        self.assertIn("package=whishper", self.installer)
        self.assertIn("must be published", self.installer)
        self.assertIn('"$WHISHPER_VERSION" == "latest"', self.installer)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("releases-shaped", self.ct)
        self.assertIn("TAP_ARCH", self.installer)
        self.assertIn("linux-x86_64", self.installer)

    def test_ct_update_uses_per_package_base_and_pin(self) -> None:
        self.assertIn("whishper-latest", self.ct)
        self.assertIn('local version="4.4.0"', self.ct)
        self.assertIn(
            'tap_pkg_update whishper "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertNotIn("tap_pkg_update whishper latest", self.ct)
        self.assertIn("releases-shaped", self.ct)
        self.assertIn("package=whishper", self.installer)

    def test_host_tools_provisioned_and_verified(self) -> None:
        # CPython 3.12 via uv, kept out of /root for the service user.
        self.assertIn('WHISHPER_UV_PYTHON_DIR="/opt/uv-python"', self.installer)
        self.assertIn(
            'export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-${WHISHPER_UV_PYTHON_DIR}}"',
            self.installer,
        )
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("uv python find 3.12", self.installer)
        self.assertIn(
            'ln -sf "$whishper_python_bin" /usr/local/bin/python3.12', self.installer
        )
        self.assertIn('runuser -u "$WHISHPER_USER"', self.installer)
        # Node 24 via setup_nodejs, checked against the packaged build.
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('"$whishper_node_major" != "24"', self.installer)
        # ffmpeg from apt for media decoding.
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        self.assertIn("ffmpeg", deps)
        self.assertIn("libgomp1", deps)
        self.assertIn("command -v ffmpeg", self.installer)
        self.assertIn("command -v uv", self.ct)
        self.assertIn("command -v ffmpeg", self.ct)
        self.assertIn("python3.12", self.ct)
        self.assertIn('node_major" != "24"', self.ct)

    def test_runtime_env_path_stable_outside_keg_and_mode600(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            self.assertIn('WHISHPER_ENV_FILE="/opt/whishper/whishper.env"', text, name)
            self.assertIn('WHISHPER_VAR_DIR="/opt/whishper/var/whishper"', text, name)
            self.assertIn('WHISHPER_USER="whishper"', text, name)
        self.assertIn('chmod 600 "$WHISHPER_ENV_FILE"', self.installer)
        self.assertIn("Existing ${WHISHPER_ENV_FILE} preserved", self.installer)
        self.assertIn("WHISHPER_VAR=%s", self.installer)
        self.assertIn("ANYSUB_DEVICE=cpu", self.installer)
        self.assertIn("WHISHPER_VAR=/opt/whishper/var/whishper", self.installer)
        self.assertIn("WHISHPER_VAR=/opt/whishper/var/whishper", self.ct)

    def test_service_user_ownership_and_unit(self) -> None:
        self.assertIn("useradd --system --user-group", self.installer)
        self.assertIn('--shell /usr/sbin/nologin "$WHISHPER_USER"', self.installer)
        self.assertIn(
            'chown -R "${WHISHPER_USER}:${WHISHPER_USER}" "$WHISHPER_VAR_DIR"',
            self.installer,
        )
        self.assertIn('install -d -m 0750 "$WHISHPER_VAR_DIR"', self.installer)
        self.assertIn("User=${WHISHPER_USER}", self.installer)
        self.assertIn("Group=${WHISHPER_USER}", self.installer)
        self.assertIn("EnvironmentFile=${WHISHPER_ENV_FILE}", self.installer)
        self.assertIn(
            "Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/whishper", self.installer)
        self.assertIn("WorkingDirectory=${WHISHPER_VAR_DIR}", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("systemctl enable -q whishper", self.installer)
        self.assertIn("systemctl restart whishper", self.installer)
        self.assertIn(
            'ln -sf "/opt/whishper/current/bin/${name}" "/usr/local/bin/${name}"',
            self.installer,
        )
        self.assertIn(
            "for name in whishper whishper-serve whishper-worker whishper-setup; do",
            self.installer,
        )
        self.assertIn("package=whishper", self.installer)

    def test_first_run_setup_runs_as_service_user_before_enable(self) -> None:
        # Setup must happen after the env/user exist and before the
        # service is enabled, with honest download/network messaging.
        setup_call = self.installer.index("if ! whishper_run_setup; then")
        enable = self.installer.index("systemctl enable -q whishper")
        self.assertLess(setup_call, enable)
        self.assertLess(
            self.installer.index(
                'chown -R "${WHISHPER_USER}:${WHISHPER_USER}" "$WHISHPER_VAR_DIR"'
            ),
            setup_call,
        )
        self.assertIn("Provisioning first-run Python/PyTorch runtime", self.installer)
        self.assertIn("about 2 GiB", self.installer)
        self.assertIn("outbound network required once", self.installer)
        self.assertIn("${WHISHPER_VAR_DIR}/cpu/setup.log", self.installer)
        self.assertIn('runuser -u "$WHISHPER_USER"', self.installer)
        self.assertIn("ANYSUB_DEVICE=cpu", self.installer)
        self.assertIn("Administration > Transcription", self.installer)
        # Install script must not run the first-run setup as root.
        main_setup = self.installer[
            self.installer.index("if ! whishper_run_setup; then") - 200 :
        ]
        self.assertNotIn("runuser -u root", main_setup)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("whishper_wait_for_health", text, name)
            self.assertIn("whishper_health_once", text, name)
            self.assertIn("--connect-timeout 2 --max-time 5", text, name)
            self.assertIn('"$code" == "200"', text, name)
            self.assertIn("'\"status\"'", text, name)
            self.assertIn("'\"ok\"'", text, name)

    def test_update_download_before_stop_and_runtime_refresh(self) -> None:
        update = _extract_function(self.ct, "update_script")
        update_call = update.index(
            'tap_pkg_update whishper "$version" "${TAP_ARCH:-linux-x86_64}"'
        )
        stop = update.index("systemctl stop whishper")
        refresh = update.index('msg_info "Refreshing ${APP} Python/PyTorch runtime')
        setup_call = update.index("if ! whishper_run_setup; then")
        self.assertLess(update_call, stop)
        self.assertLess(stop, refresh)
        self.assertLess(refresh, setup_call)
        self.assertIn("outbound network required once", update)
        self.assertIn("var/cpu/cache/uv", update)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        for needle in (
            "current_before",
            "current_after",
            "Tap update failed before activation",
            "tap_pkg_rollback whishper",
            "whishper_rollback_and_probe",
        ):
            self.assertIn(needle, self.ct)
        self.assertGreaterEqual(self.ct.count("whishper_wait_for_health"), 3)
        rollback = _extract_function(self.ct, "whishper_rollback_and_probe")
        self.assertIn("systemctl stop whishper || true", rollback)
        self.assertIn("tap_pkg_rollback whishper", rollback)
        self.assertIn("whishper_link_bins", rollback)
        self.assertIn("whishper_run_setup", rollback)
        self.assertIn("systemctl restart whishper || true", rollback)
        self.assertIn("whishper_wait_for_health", rollback)
        self.assertIn("Rollback runtime setup failed", rollback)
        # Setup, restart, and probe failures all roll back and exit 1.
        update = _extract_function(self.ct, "update_script")
        self.assertGreaterEqual(update.count("whishper_rollback_and_probe"), 4)
        self.assertNotIn("tap_pkg_update whishper latest", self.ct)

    def test_update_prechecks_runtime_and_service_user(self) -> None:
        update = _extract_function(self.ct, "update_script")
        self.assertIn('if ! id -u "$WHISHPER_USER"', update)
        self.assertIn("requires Node 24.x", update)
        self.assertIn("requires CPython 3.12", update)
        self.assertIn("uv not found on PATH", update)
        self.assertIn("ffmpeg not found on PATH", update)
        self.assertIn('if [[ ! -s "$WHISHPER_ENV_FILE" ]]', update)
        self.assertIn("tap-pkg helper not found", update)

    def test_no_cuda_packaging_claim(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("nvidia-cuda-toolkit", text, name)
            self.assertNotIn("pip install torch", text, name)
        self.assertIn("upstream CUDA", self.ct)
        self.assertIn("CPU transcription only", self.installer)
        self.assertIn("upstream ships CUDA", self.installer)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "whishper")
        self.assertEqual(self.meta["name"], "Whishper")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18016)
        self.assertEqual(self.meta["config_path"], "/opt/whishper/whishper.env")
        self.assertEqual(self.meta["documentation"], "https://github.com/pluja/anysub")
        self.assertEqual(self.meta["website"], "https://github.com/pluja/anysub")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/whishper.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 32)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertEqual(self.meta["categories"], [13, 20])
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        description = self.meta["description"]
        combined = notes + "\n" + description
        self.assertIn("loopback 127.0.0.1:18016", combined)
        self.assertIn("plain HTTP", combined)
        self.assertIn("TLS reverse proxy", combined)
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("4.4.0", combined)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("AGPL-3.0-only", combined)
        self.assertIn("whishper-setup", combined)
        self.assertIn("PyTorch", combined)
        self.assertIn("2 GiB", combined)
        self.assertIn("outbound", combined)
        self.assertIn("Administration > Transcription", combined)
        self.assertIn("/opt/whishper/var/whishper", combined)
        self.assertIn("/opt/whishper/whishper.env", combined)
        self.assertIn("journalctl -u whishper", combined)
        self.assertIn("/setup", combined)
        self.assertIn("CUDA", combined)
        self.assertIn("ANYSUB_DEVICE=cuda", combined)
        self.assertIn("systemctl restart whishper", combined)
        self.assertIn("non-root whishper service user", combined)
        self.assertIn("4 CPU", notes)
        self.assertIn("4096 MB RAM", notes)
        self.assertIn("32 GB disk", notes)
        # Update pin limitation must be explicit in metadata notes.
        update_note = [
            n["text"]
            for n in self.meta["notes"]
            if "Configuration and updates" in n["text"]
        ]
        self.assertEqual(len(update_note), 1)
        self.assertIn("tap_pkg_update", update_note[0])
        self.assertIn("exact pinned version 4.4.0", update_note[0])
        self.assertIn("fails closed", update_note[0])


if __name__ == "__main__":
    unittest.main()
