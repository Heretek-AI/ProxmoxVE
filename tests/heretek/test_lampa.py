#!/usr/bin/env python3
"""Regression tests for the Lampa LXC installer (issue #310).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned to
    ``lampa`` so ``variables()`` cannot derive a slug that misses the
    install script, and host/port overrides are exported,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install lampa`` with a pin variable (default
    3.5.3.20261213070401-gita299315, the formula-pinned version) and the
    per-package release base, failing closed until the artifact is
    published,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    and a 1-65535 port; exact versions are enforced and ``latest`` is
    rejected,
  * the editable env file lives at ``/opt/lampa/lampa.env`` outside the
    tap keg, is seeded once with LAMPA_HOST/LAMPA_PORT/LAMPA_VAR mode
    0600, preserves operator edits on reinstall, and the state dir is
    stable outside the versioned keg,
  * install and update gate on a bounded ``GET /`` probe checking HTTP
    200 and the ``Lampa`` title token; the update pins the exact version
    and rolls back when restart or probe fails,
  * the launcher's relocated ``LAMPA_NGINX`` path is verified fail-closed,
  * nginx is provisioned via apt and the systemd unit supervises the
    launcher with the env file.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "lampa-install.sh"
CT = REPO_ROOT / "ct" / "lampa.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "lampa.json"
VERSION = "3.5.3.20261213070401-gita299315"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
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


class LampaInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "lampa_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "::1",
            "[::1]",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if lampa_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "lampa_port_valid")
        script = (
            "msg_error() { :; }\n"
            + fn
            + '\nfor p in 1 18064 65535 00080 00065535 0 00000 65536 0100000 abc "" -1 "18064 " 99999999999999999999; do\n'
            '  if lampa_port_valid TEST_PORT "$p"; then echo "OK [$p]";'
            ' else echo "BAD [$p]"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18064", "65535", "00080", "00065535"):
            self.assertIn(f"OK [{port}]", lines)
        for port in (
            "0",
            "00000",
            "65536",
            "0100000",
            "abc",
            "",
            "-1",
            "18064 ",
            "99999999999999999999",
        ):
            self.assertIn(f"BAD [{port}]", lines)

    # --- behavioral: env parsing (installer & ct) --------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        if source == self.installer:
            names = (
                "lampa_env_value",
                "lampa_env_host",
                "lampa_env_port",
                "lampa_probe_host",
            )
        else:
            names = (
                "lampa_env_value",
                "lampa_config_host",
                "lampa_config_port",
                "lampa_probe_host",
            )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "lampa.env"
            env_file.write_text(env_content)
            if source == self.installer:
                host_fn, port_fn = "lampa_env_host", "lampa_env_port"
            else:
                host_fn, port_fn = "lampa_config_host", "lampa_config_port"
            script = (
                helpers
                + f'\nLAMPA_ENV_FILE="{env_file}"\n'
                + 'LAMPA_HOST="127.0.0.1"\n'
                + 'LAMPA_PORT="18064"\n'
                + f'printf "host=%s\\n" "$({host_fn})"\n'
                + f'printf "port=%s\\n" "$({port_fn})"\n'
                + f'printf "probe=%s\\n" "$(lampa_probe_host "$({host_fn})")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "LAMPA_HOST=127.0.0.1\nLAMPA_PORT=18064\nLAMPA_VAR=/opt/lampa/var/lampa\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18064", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(
            self.installer, "LAMPA_HOST=0.0.0.0\nLAMPA_PORT=8536\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "8536")
        out = self._run_config_helpers(
            self.installer, "LAMPA_HOST=192.168.31.10\nLAMPA_PORT=18064\n"
        )
        self.assertEqual(out["probe"], "192.168.31.10")
        out = self._run_config_helpers(
            self.installer, "LAMPA_HOST=localhost\nLAMPA_PORT=18065\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "18065")

    def test_env_parse_quoted_values(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                for content in (
                    'LAMPA_HOST="192.168.31.10"\nLAMPA_PORT="8536"\n',
                    "LAMPA_HOST='192.168.31.10'\nLAMPA_PORT='8536'\n",
                ):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(
                        out,
                        {
                            "host": "192.168.31.10",
                            "port": "8536",
                            "probe": "192.168.31.10",
                        },
                    )

    def test_env_parse_quoted_values_do_not_eval_shell(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                with tempfile.TemporaryDirectory() as tmp:
                    marker = Path(tmp) / "pwned"
                    content = (
                        f'LAMPA_HOST="$(touch {marker})"\nLAMPA_PORT=`touch {marker}`\n'
                    )
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["port"], "18064")
                    self.assertFalse(marker.exists())

    def test_env_parse_port_decimal_and_overflow(self) -> None:
        cases = (
            ("LAMPA_PORT=18064\n", "18064"),
            ("LAMPA_PORT=08536\n", "8536"),
            ("LAMPA_PORT=00000\n", "18064"),
            ("LAMPA_PORT=0100000\n", "18064"),
            ("LAMPA_PORT=99999999999999999999\n", "18064"),
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content, expected in cases:
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["port"], expected)

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "LAMPA_PORT=abc\n",
            "LAMPA_PORT=99999\n",
            "LAMPA_PORT=0\n",
            "LAMPA_HOST=not a host\nLAMPA_PORT=18064\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18064")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: env seeding and preservation ---------------------

    def _run_seed(self, existing: str | None) -> tuple[str, int]:
        fn = _extract_function(self.installer, "lampa_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opt" / "lampa" / "lampa.env"
            if existing is not None:
                env_file.parent.mkdir(parents=True, exist_ok=True)
                env_file.write_text(existing)
                env_file.chmod(0o644)
            script = (
                "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
                "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
                + fn
                + f'\nLAMPA_ENV_FILE="{env_file}"\n'
                + 'LAMPA_HOST="127.0.0.1"\n'
                + 'LAMPA_PORT="18064"\n'
                + 'LAMPA_VAR_DIR="/opt/lampa/var/lampa"\n'
                + "lampa_seed_env\n"
                + 'printf "MODE=%s\\n" "$(stat -c %a "$LAMPA_ENV_FILE")"\n'
                + "printf 'CONTENT-BEGIN\\n'\n"
                + 'cat "$LAMPA_ENV_FILE"\n'
                + "printf 'CONTENT-END\\n'\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            mode_line = next(
                line for line in result.stdout.splitlines() if line.startswith("MODE=")
            )
            mode = int(mode_line.split("=", 1)[1], 8)
            between = result.stdout.split("CONTENT-BEGIN\n", 1)[1]
            content = between.split("CONTENT-END", 1)[0].rstrip("\n")
            return content, mode

    def test_seed_env_creates_mode_600_file(self) -> None:
        content, mode = self._run_seed(None)
        self.assertIn("LAMPA_HOST=127.0.0.1", content)
        self.assertIn("LAMPA_PORT=18064", content)
        self.assertIn("LAMPA_VAR=/opt/lampa/var/lampa", content)
        self.assertNotIn("http://", content)
        self.assertEqual(mode, 0o600)

    def test_seed_env_preserves_existing_edits_and_tightens_mode(self) -> None:
        existing = "LAMPA_HOST=192.168.31.10\nLAMPA_PORT=8536\n# operator edit\n"
        content, mode = self._run_seed(existing)
        self.assertEqual(content, existing.rstrip("\n"))
        self.assertEqual(mode, 0o600)

    # --- behavioral: bounded health probe ----------------------------

    def test_health_once_requires_200_and_title_token(self) -> None:
        fn = _extract_function(self.installer, "lampa_health_once")
        cases = (
            ("200", "<html><title>Lampa</title></html>", 0),
            ("200", "<html><title>Other</title></html>", 1),
            ("503", "<html>Lampa</html>", 1),
            ("000", "", 1),
        )
        for code, body, expected in cases:
            with self.subTest(code=code, body=body):
                script = (
                    "curl() { printf '%s\\n%s' "
                    + f"'{body}' '{code}'; }}\n"
                    + fn
                    + '\nif lampa_health_once "http://127.0.0.1:18064/"; '
                    + "then exit 0; else exit 1; fi\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, expected, proc.stdout + proc.stderr)

    def test_wait_for_health_probe_urls_are_bounded(self) -> None:
        cases = (
            ("127.0.0.1", 18064, "http://127.0.0.1:18064/"),
            ("0.0.0.0", 18064, "http://127.0.0.1:18064/"),
            ("192.168.31.10", 18064, "192.168.31.10:18064/"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            if name == "install":
                names = (
                    "lampa_env_value",
                    "lampa_env_host",
                    "lampa_env_port",
                    "lampa_probe_host",
                    "lampa_health_once",
                    "lampa_wait_for_health",
                )
            else:
                names = (
                    "lampa_env_value",
                    "lampa_config_host",
                    "lampa_config_port",
                    "lampa_probe_host",
                    "lampa_health_once",
                    "lampa_wait_for_health",
                )
            helpers = "\n".join(_extract_function(source, fn) for fn in names)
            for host, port, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "lampa.env"
                        env_file.write_text(f"LAMPA_HOST={host}\nLAMPA_PORT={port}\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nLAMPA_ENV_FILE="{env_file}"\n'
                            + 'LAMPA_HOST="127.0.0.1"\n'
                            + 'LAMPA_PORT="18064"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '<html>Lampa</html>\\n200'; }\n"
                            + "lampa_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--proto", args)
                    self.assertIn("=http", args)
                    self.assertIn("--max-time", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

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
        self.assertIn('APP="Lampa"', self.ct)
        self.assertIn('NSAPP="lampa"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_lampa_host=", self.ct)
        self.assertIn("export var_lampa_port=", self.ct)
        self.assertRegex(self.ct, r'var_cpu="\$\{var_cpu:-1\}"')
        self.assertRegex(self.ct, r'var_ram="\$\{var_ram:-512\}"')
        self.assertRegex(self.ct, r'var_disk="\$\{var_disk:-8\}"')
        self.assertRegex(self.ct, r'var_os="\$\{var_os:-debian\}"')
        self.assertRegex(self.ct, r'var_version="\$\{var_version:-13\}"')
        self.assertRegex(self.ct, r'var_unprivileged="\$\{var_unprivileged:-1\}"')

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
            self.assertNotRegex(text, r"/home/[A-Za-z0-9._-]+", name)
            self.assertNotRegex(text, r"/Users/[A-Za-z0-9._-]+", name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(f'LAMPA_VERSION="${{LAMPA_VERSION:-{VERSION}}}"', self.installer)
        self.assertIn(
            'tap_pkg_install lampa "$LAMPA_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("lampa-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        # Fail closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=lampa", self.installer)
        self.assertIn('== "latest"', self.installer)

    def test_install_fetches_tap_pkg_helper_tls_hardened(self) -> None:
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        self.assertIn(
            "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func",
            self.installer,
        )

    def test_nginx_provisioned_and_relocated_launcher_checked(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        self.assertIn("nginx", deps)
        self.assertIn("zstd", deps)
        self.assertIn("curl", deps)
        self.assertIn("ca-certificates", deps)
        self.assertIn("LAMPA_NGINX", self.installer)
        self.assertIn("not relocated for this host", self.installer)
        self.assertIn("command -v nginx", self.installer)

    def test_env_file_and_state_dir_stable_outside_keg(self) -> None:
        self.assertIn('LAMPA_ENV_FILE="/opt/lampa/lampa.env"', self.installer)
        self.assertIn('LAMPA_ENV_FILE="/opt/lampa/lampa.env"', self.ct)
        self.assertIn('LAMPA_VAR_DIR="/opt/lampa/var/lampa"', self.installer)
        self.assertIn("LAMPA_VAR=%s", self.installer)
        self.assertIn("chmod 600", self.installer)
        self.assertIn("chmod 700", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${LAMPA_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/lampa", self.installer)
        self.assertIn(
            "ln -sf /opt/lampa/current/bin/lampa /usr/local/bin/lampa", self.installer
        )
        self.assertIn("systemctl enable -q lampa", self.installer)
        self.assertIn("Type=simple", self.installer)
        self.assertIn("Restart=on-failure", self.installer)

    # --- structural: probe + update pin/rollback ---------------------

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("lampa_health_once", text, name)
            self.assertIn("lampa_wait_for_health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--max-time 5", text, name)

    def test_ct_update_pins_exact_version_and_release_base(self) -> None:
        self.assertIn(f'local version="{VERSION}"', self.ct)
        self.assertIn(
            'tap_pkg_update lampa "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("lampa-latest", self.ct)
        self.assertIn("releases-shaped", self.ct)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("lampa_rollback_and_probe", self.ct)
        self.assertIn("tap_pkg_rollback lampa", self.ct)
        self.assertIn("systemctl restart lampa || true", self.ct)
        self.assertGreaterEqual(self.ct.count("lampa_wait_for_health"), 3)

    def _run_update_script(
        self,
        *,
        version_before: str,
        version_after: str,
        update_ok: bool = True,
        restart_ok: bool = True,
        health_ok: bool = True,
    ) -> subprocess.CompletedProcess:
        fn = _extract_function(self.ct, "update_script")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "lampa"
            (root / "versions" / "old" / "bin").mkdir(parents=True)
            (root / "versions" / "new" / "bin").mkdir(parents=True)
            for version in ("old", "new"):
                launcher = root / "versions" / version / "bin" / "lampa"
                launcher.write_text("#!/bin/sh\n")
                launcher.chmod(0o755)
            (root / "current").symlink_to(root / "versions" / "old")
            env_file = Path(tmp) / "lampa.env"
            env_file.write_text("LAMPA_HOST=127.0.0.1\nLAMPA_PORT=18064\n")
            stub = Path(tmp) / "tap-pkg.func"
            stub.write_text(":\n")
            state = Path(tmp) / "current_state"
            state.write_text(version_before + "\n")
            fn = fn.replace("/usr/local/lib/heretek/tap-pkg.func", str(stub))
            fn = fn.replace("/opt/lampa/current", str(root / "current"))
            script = (
                f'STATE="{state}"\n'
                + f'LAMPA_ENV_FILE="{env_file}"\n'
                + "header_info() { :; }\n"
                + "check_container_storage() { :; }\n"
                + "check_container_resources() { :; }\n"
                + "msg_info() { :; }\n"
                + "msg_ok() { :; }\n"
                + "msg_error() { printf 'ERROR %s\\n' \"$*\"; }\n"
                + 'readlink() { cat "$STATE" 2>/dev/null || true; }\n'
                + "ln() { :; }\n"
                + "tap_pkg_update() {\n"
                + f'  printf \'%s\\n\' "{version_after}" > "$STATE"\n'
                + f"  {'return 0' if update_ok else 'return 1'}\n"
                + "}\n"
                + "lampa_rollback_and_probe() { printf 'ROLLBACK\\n'; }\n"
                + f"systemctl() {{ return {0 if restart_ok else 1}; }}\n"
                + f"lampa_wait_for_health() {{ return {0 if health_ok else 1}; }}\n"
                + fn
                + "\nupdate_script\n"
            )
            return self.run_bash(script)

    def test_update_rollback_requires_activation_on_restart_failure(self) -> None:
        # Same active version (tap_pkg_update succeeded without swapping):
        # a restart failure must not roll back to an older .previous.
        proc = self._run_update_script(
            version_before="old", version_after="old", restart_ok=False
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertNotIn("ROLLBACK", proc.stdout)
        self.assertIn("did not change the active version", proc.stdout)
        # An actual activation still rolls back on restart failure.
        proc = self._run_update_script(
            version_before="old", version_after="new", restart_ok=False
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("ROLLBACK", proc.stdout)

    def test_update_rollback_requires_activation_on_probe_failure(self) -> None:
        proc = self._run_update_script(
            version_before="old", version_after="old", health_ok=False
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertNotIn("ROLLBACK", proc.stdout)
        self.assertIn("did not change the active version", proc.stdout)
        proc = self._run_update_script(
            version_before="old", version_after="new", health_ok=False
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("ROLLBACK", proc.stdout)

    def test_update_failed_attempt_rolls_back_only_after_activation(self) -> None:
        for update_ok, after, expect_rollback in (
            (False, "old", False),
            (False, "new", True),
            (True, "new", False),
        ):
            with self.subTest(update_ok=update_ok, after=after):
                proc = self._run_update_script(
                    version_before="old",
                    version_after=after,
                    update_ok=update_ok,
                )
                expected_rc = 0 if update_ok else 1
                self.assertEqual(
                    proc.returncode, expected_rc, proc.stdout + proc.stderr
                )
                self.assertEqual(
                    "ROLLBACK" in proc.stdout, expect_rollback, proc.stdout
                )

    def test_footer_has_no_clear_text_public_banner(self) -> None:
        self.assertIn("http://127.0.0.1:18064/", self.ct)
        self.assertNotIn("http://${IP}", self.ct)
        self.assertNotIn("${IP}:18064", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "lampa")
        self.assertEqual(self.meta["name"], "Lampa")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18064)
        self.assertEqual(self.meta["config_path"], "/opt/lampa/lampa.env")
        self.assertEqual(self.meta["categories"], [13])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertIn("yumata/lampa", self.meta["documentation"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/lampa.sh")
        self.assertEqual(method["type"], "default")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 512)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("First run", notes)
        self.assertIn("no default credentials", notes)
        self.assertIn("localStorage", notes)
        self.assertIn("TLS", notes)
        self.assertIn("127.0.0.1:18064", notes)
        self.assertIn("18064", notes)
        self.assertIn("lampa.env", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn(VERSION, notes)
        self.assertIn("releases-shaped", notes)
        self.assertIn("fails closed", notes)
        self.assertIn("CUB API", notes)
        self.assertIn("Lampac", notes)
        self.assertIn("GPL-2.0-only", notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], ("info", "warning"))


if __name__ == "__main__":
    unittest.main()
