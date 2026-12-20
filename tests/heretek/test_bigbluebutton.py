#!/usr/bin/env python3
"""Regression tests for the BigBlueButton LXC installer (issue #520).

Covers the contract the native installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned to the
    bigbluebutton slug, with resource defaults matching the catalog entry,
  * installation fetches bigbluebutton/docker directly from GitHub
    (no tap-pkg.func / homebrew-tap) and installs /usr/local/bin/bigbluebutton,
  * Docker Engine (Compose v2) is provisioned via the core setup_docker
    helper and systemd runs the launcher in the foreground with the stable
    env file and var directory,
  * the stable env file /opt/bigbluebutton/bigbluebutton.env is seeded once
    from sample.env with generated secrets (mode 0600, never printed)
    and preserved across reinstalls; the runtime .env is a symlink to it,
  * the seeded env defaults DOMAIN=localhost, EXTERNAL_IPv4=127.0.0.1 and
    disables ENABLE_HTTPS_PROXY/ENABLE_COTURN for the loopback seed,
  * host/port/domain/IPv4/version validation rejects malformed values,
  * install and update gate on a bounded /bigbluebutton/api probe through
    the nginx mapping and the update backs up and rolls back on failure,
  * catalog metadata fields and resources are consistent with the scripts.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "bigbluebutton-install.sh"
CT = REPO_ROOT / "ct" / "bigbluebutton.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "bigbluebutton.json"
FALLBACK_COMMIT = "94534da7abf67bd47835d21e154e45ad56be60a8"

SAMPLE_ENV = """\
# fixture sample.env
ENABLE_HTTPS_PROXY=true
ENABLE_GREENLIGHT=true
ENABLE_COLLABORA=true
ENABLE_COTURN=true
#ENABLE_WEBHOOKS=true
#ENABLE_RECORDING=true
SHARED_SECRET=SuperSecret
RAILS_SECRET=SuperRailsSecret_SuperRailsSecret
POSTGRESQL_SECRET=SuperPostgresSecret
LIVEKIT_SECRET=SuperLivekitSecret
TURN_SECRET=SuperTurnSecret
PAGE_TOKEN_SECRET=SuperPageTokenSecret
DOMAIN=bbb.example.com
EXTERNAL_IPv4=144.76.97.10
EXTERNAL_IPv6=
STUN_IP=216.93.246.18
STUN_PORT=3478
DEFAULT_PRESENTATION=./mod/nginx/default.pdf
ENABLE_LEARNING_DASHBOARD=true
"""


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


class BigBlueButtonInstallerTests(unittest.TestCase):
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

    def _run_bool_validator(
        self, source: str, fn_name: str, valid: list[str], invalid: list[str]
    ) -> None:
        fn = _extract_function(source, fn_name)
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            f'  if {fn_name} "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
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
        for value in valid:
            self.assertIn(f"OK {value}", lines)
        for value in invalid:
            self.assertIn(f"BAD {value}", lines)

    # --- behavioral: validators ----------------------------------------

    def test_host_validation(self) -> None:
        self._run_bool_validator(
            self.installer,
            "bigbluebutton_host_valid",
            ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"],
            [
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
            ],
        )

    def test_port_validation(self) -> None:
        self._run_bool_validator(
            self.installer,
            "bigbluebutton_port_valid",
            ["1", "18112", "65535"],
            ["0", "65536", "abc", "18 12", "-1", ""],
        )

    def test_domain_validation(self) -> None:
        self._run_bool_validator(
            self.installer,
            "bigbluebutton_domain_valid",
            ["localhost", "bbb.example.com", "a.b", "class.example.edu", "a"],
            [
                "-bad.com",
                "bad-.com",
                "bad..com",
                "bad_host",
                "bad domain",
                "https://bbb.example.com",
                "bbb.example.com/path",
                "",
            ],
        )

    def test_ipv4_validation(self) -> None:
        self._run_bool_validator(
            self.installer,
            "bigbluebutton_ipv4_valid",
            ["127.0.0.1", "0.0.0.0", "203.0.113.7", "255.255.255.255"],
            ["1.2.3", "1.2.3.4.5", "1.2.3.999", "256.0.0.1", "abc", "", "1.2.3.-1"],
        )

    def test_version_validation(self) -> None:
        self._run_bool_validator(
            self.installer,
            "bigbluebutton_version_valid",
            ["latest", FALLBACK_COMMIT, "bbb-4.0.3", "1.2.3-rc.1"],
            ["", "../4.0.3", "4..0", "bad version", "x" * 65],
        )

    # --- behavioral: env seeding ---------------------------------------

    def _run_seed(
        self, installer: str, sample_content: str | None
    ) -> tuple[subprocess.CompletedProcess, Path, str, int]:
        helpers = "\n".join(
            _extract_function(installer, name)
            for name in ("bigbluebutton_set_env_line", "bigbluebutton_seed_env")
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            dest = tmp / "bigbluebutton.env"
            sample = tmp / "sample.env"
            if sample_content is not None:
                sample.write_text(sample_content, encoding="utf-8")
            script = (
                helpers
                + f'\nbigbluebutton_seed_env "{sample}" "{dest}" '
                '"class.example.edu" "203.0.113.7" "127.0.0.1" "18112" '
                '"/opt/bigbluebutton/var/bigbluebutton"\n'
            )
            proc = self.run_bash(script)
            content = dest.read_text() if dest.exists() else ""
            mode = stat.S_IMODE(dest.stat().st_mode) if dest.exists() else 0
            return proc, tmp, content, mode

    def test_seed_env_generates_secrets_mode600_and_defaults(self) -> None:
        proc, _tmp, content, mode = self._run_seed(self.installer, SAMPLE_ENV)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(mode, 0o600)
        self.assertIn("DOMAIN=class.example.edu", content)
        self.assertIn("EXTERNAL_IPv4=203.0.113.7", content)
        self.assertIn("EXTERNAL_IPv6=", content)
        self.assertIn("ENABLE_HTTPS_PROXY=false", content)
        self.assertIn("ENABLE_COTURN=false", content)
        self.assertIn("BIGBLUEBUTTON_HOST=127.0.0.1", content)
        self.assertIn("BIGBLUEBUTTON_PORT=18112", content)
        self.assertIn(
            "BIGBLUEBUTTON_VAR=/opt/bigbluebutton/var/bigbluebutton", content
        )
        for key, placeholder in (
            ("SHARED_SECRET", "SuperSecret"),
            ("RAILS_SECRET", "SuperRailsSecret_SuperRailsSecret"),
            ("POSTGRESQL_SECRET", "SuperPostgresSecret"),
            ("LIVEKIT_SECRET", "SuperLivekitSecret"),
            ("TURN_SECRET", "SuperTurnSecret"),
            ("PAGE_TOKEN_SECRET", "SuperPageTokenSecret"),
        ):
            self.assertNotIn(f"{key}={placeholder}", content)
            match = re.search(rf"^{key}=(.+)$", content, re.MULTILINE)
            self.assertIsNotNone(match, key)
            self.assertRegex(match.group(1), r"^[0-9a-f]{32,128}$", key)
            self.assertNotIn(match.group(1), proc.stdout + proc.stderr)
        self.assertNotIn("SuperSecret", proc.stdout + proc.stderr)

        proc2, _tmp2, content2, _mode2 = self._run_seed(self.installer, SAMPLE_ENV)
        self.assertEqual(proc2.returncode, 0, proc2.stderr)
        secret1 = re.search(r"^SHARED_SECRET=(.+)$", content, re.MULTILINE).group(1)
        secret2 = re.search(r"^SHARED_SECRET=(.+)$", content2, re.MULTILINE).group(1)
        self.assertNotEqual(secret1, secret2)

    def test_seed_env_missing_sample_fails_closed(self) -> None:
        proc, _tmp, content, _mode = self._run_seed(self.installer, None)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("sample.env not readable", proc.stderr)
        self.assertEqual(content, "")

    # --- behavioral: config parsing + probe ----------------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "bigbluebutton_env_value",
                "bigbluebutton_config_host",
                "bigbluebutton_config_port",
                "bigbluebutton_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "bigbluebutton.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nBIGBLUEBUTTON_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(bigbluebutton_config_host)"\n'
                + 'printf "port=%s\\n" "$(bigbluebutton_config_port)"\n'
                + 'printf "probe=%s\\n" "$(bigbluebutton_probe_host "$(bigbluebutton_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_loopback_defaults_and_custom(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "BIGBLUEBUTTON_HOST=127.0.0.1\nBIGBLUEBUTTON_PORT=18112\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18112", "probe": "127.0.0.1"}
                )
                out = self._run_config_helpers(
                    source,
                    "BIGBLUEBUTTON_HOST=0.0.0.0\nBIGBLUEBUTTON_PORT=19000\n",
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "19000")
                out = self._run_config_helpers(
                    source,
                    "BIGBLUEBUTTON_HOST=192.168.31.10\nBIGBLUEBUTTON_PORT=18112\n",
                )
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "BIGBLUEBUTTON_PORT=abc\n",
            "BIGBLUEBUTTON_PORT=99999\n",
            "BIGBLUEBUTTON_PORT=0\n",
            'BIGBLUEBUTTON_HOST="not a host"\nBIGBLUEBUTTON_PORT=18112\n',
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18112")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    def _probe_script(
        self, source: str, env_file: Path, args_file: Path, scheme: str | None = None
    ) -> str:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "bigbluebutton_env_value",
                "bigbluebutton_config_host",
                "bigbluebutton_config_port",
                "bigbluebutton_probe_host",
                "bigbluebutton_wait_for_health",
            )
        )
        return (
            helpers
            + '\nmsg_error() { printf "error: %s\\n" "$*" >&2; }\n'
            + f'\nBIGBLUEBUTTON_ENV_FILE="{env_file}"\n'
            + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "200"; }}\n'
            + (f"BIGBLUEBUTTON_PROBE_SCHEME={scheme} " if scheme else "")
            + "bigbluebutton_wait_for_health\n"
        )

    def test_health_probe_uses_bounded_loopback_bigbluebutton_api(self) -> None:
        cases = (
            ("127.0.0.1", "18112", "http://127.0.0.1:18112/bigbluebutton/api"),
            ("0.0.0.0", "18112", "http://127.0.0.1:18112/bigbluebutton/api"),
            ("192.168.31.10", "18112", "http://192.168.31.10:18112/bigbluebutton/api"),
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for host, port, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "bigbluebutton.env"
                        env_file.write_text(
                            f"BIGBLUEBUTTON_HOST={host}\nBIGBLUEBUTTON_PORT={port}\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        result = self.run_bash(
                            self._probe_script(source, env_file, args_file)
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--proto", args)
                    self.assertIn("http", args)
                    self.assertIn("--proto-redir", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("2", args)
                    self.assertIn("--max-time", args)
                    self.assertIn("5", args)

    def test_health_probe_rejects_invalid_scheme_without_curl(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "bigbluebutton.env"
                    env_file.write_text(
                        "BIGBLUEBUTTON_HOST=127.0.0.1\nBIGBLUEBUTTON_PORT=18112\n"
                    )
                    args_file = Path(tmp) / "curl_args"
                    script = self._probe_script(
                        source, env_file, args_file, scheme="ftp"
                    )
                    result = self.run_bash(script)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Invalid BIGBLUEBUTTON_PROBE_SCHEME", result.stderr)
                    self.assertFalse(args_file.exists())

    # --- behavioral: rollback helper ----------------------------------

    def test_rollback_restores_upstream_and_version(self) -> None:
        fn = _extract_function(self.ct, "bigbluebutton_rollback_and_probe")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            upstream_dir = tmp / "upstream"
            version_file = tmp / ".version"
            backup = tmp / "backup"
            (backup / "upstream").mkdir(parents=True)
            (backup / "upstream" / "sample.env").write_text("old-sample")
            (backup / "version").write_text("old-sha\n")
            upstream_dir.mkdir()
            (upstream_dir / "sample.env").write_text("new-sample")
            version_file.write_text("new-sha\n")
            fake_bin = tmp / "bin"
            fake_bin.mkdir()
            fake_bbb = fake_bin / "bigbluebutton"
            fake_bbb.write_text("#!/bin/sh\nexit 0\n")
            fake_bbb.chmod(0o755)
            script = (
                f'BIGBLUEBUTTON_UPSTREAM_DIR="{upstream_dir}"\n'
                f'BIGBLUEBUTTON_VERSION_FILE="{version_file}"\n'
                'APP="BigBlueButton"\n'
                'systemctl() { echo "systemctl:$*"; return 0; }\n'
                'bigbluebutton_wait_for_health() { return 0; }\n'
                'msg_error() { echo "error:$*"; }\n'
                + fn.replace("/usr/local/bin/bigbluebutton", str(fake_bbb))
                + f'\nbigbluebutton_rollback_and_probe "{backup}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual((upstream_dir / "sample.env").read_text(), "old-sample")
            self.assertEqual(version_file.read_text(), "old-sha\n")
            self.assertIn("Rolled back to the previous", proc.stdout)

    def test_rollback_failure_keeps_backup_and_returns_nonzero(self) -> None:
        fn = _extract_function(self.ct, "bigbluebutton_rollback_and_probe")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            upstream_dir = tmp / "upstream"
            version_file = tmp / ".version"
            backup = tmp / "backup"
            (backup / "upstream").mkdir(parents=True)
            (backup / "version").write_text("old-sha\n")
            script = (
                f'BIGBLUEBUTTON_UPSTREAM_DIR="{upstream_dir}"\n'
                f'BIGBLUEBUTTON_VERSION_FILE="{version_file}"\n'
                'APP="BigBlueButton"\n'
                'cp() { return 1; }\n'
                'systemctl() { return 0; }\n'
                'bigbluebutton_wait_for_health() { return 0; }\n'
                'msg_error() { echo "error:$*"; }\n'
                + fn
                + f'\nbigbluebutton_rollback_and_probe "{backup}"\n'
            )
            proc = self.run_bash(script)
            self.assertNotEqual(proc.returncode, 0)
            self.assertTrue((backup / "upstream").exists())
            self.assertIn("backup retained", proc.stdout)

    # --- structural: ct script ----------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="bigbluebutton"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        for var in (
            "var_bigbluebutton_domain",
            "var_bigbluebutton_external_ipv4",
            "var_bigbluebutton_host",
            "var_bigbluebutton_port",
            "var_bigbluebutton_version",
        ):
            self.assertIn(f"export {var}=", self.ct)

    def test_ct_resource_defaults(self) -> None:
        self.assertIn('APP="BigBlueButton"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-4}"', self.ct)
        self.assertIn('var_ram="${var_ram:-8192}"', self.ct)
        self.assertIn('var_disk="${var_disk:-32}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_ct_update_uses_native_github_and_rollback(self) -> None:
        self.assertIn(
            "https://api.github.com/repos/bigbluebutton/docker/commits/${BIGBLUEBUTTON_BRANCH}",
            self.ct,
        )
        self.assertIn("bigbluebutton_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("bigbluebutton_wait_for_health"), 3)
        self.assertIn("systemctl restart bigbluebutton", self.ct)

    def test_no_tap_pkg_references(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg.func", text, name)
            self.assertNotIn("tap_pkg_install", text, name)
            self.assertNotIn("tap_pkg_update", text, name)
            self.assertNotIn("tap_pkg_rollback", text, name)
            self.assertNotIn("homebrew-tap", text, name)

    # --- structural: installer + metadata -----------------------------

    def test_no_agent_ready_or_banner_or_machine_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    def test_native_github_install(self) -> None:
        self.assertIn(
            'BIGBLUEBUTTON_VERSION="${BIGBLUEBUTTON_VERSION:-${var_bigbluebutton_version:-latest}}"',
            self.installer,
        )
        self.assertIn("https://github.com/bigbluebutton/docker/archive/", self.installer)
        self.assertIn('[[ ! "$bbb_ref" =~ ^[0-9a-fA-F]{40}$ ]]', self.installer)
        self.assertIn("commits/${bbb_branch_ref}", self.installer)
        self.assertIn("cat <<'LAUNCHER' >/usr/local/bin/bigbluebutton", self.installer)

    def test_docker_setup_and_systemd_wiring(self) -> None:
        self.assertIn("setup_docker", self.installer)
        self.assertIn("docker compose version", self.installer)
        self.assertIn("EnvironmentFile=${BIGBLUEBUTTON_ENV_FILE}", self.installer)
        self.assertIn(
            "Environment=BIGBLUEBUTTON_VAR=${BIGBLUEBUTTON_VAR_DIR}", self.installer
        )
        self.assertIn(
            "ExecStart=/usr/local/bin/bigbluebutton up --foreground", self.installer
        )
        self.assertIn("WorkingDirectory=${BIGBLUEBUTTON_VAR_DIR}", self.installer)
        self.assertIn("After=network-online.target docker.service", self.installer)
        self.assertIn("systemctl enable -q bigbluebutton", self.installer)
        self.assertIn("systemctl restart bigbluebutton", self.installer)

    def test_env_file_stable_mode600_preserved(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            self.assertIn(
                'BIGBLUEBUTTON_ENV_FILE="/opt/bigbluebutton/bigbluebutton.env"',
                text,
                name,
            )
            self.assertIn(
                'BIGBLUEBUTTON_VAR_DIR="/opt/bigbluebutton/var/bigbluebutton"',
                text,
                name,
            )
        self.assertIn("openssl rand -hex 20", self.installer)
        self.assertIn("openssl rand -hex 64", self.installer)
        self.assertIn("openssl rand -hex 16", self.installer)
        self.assertIn('chmod 600 "$BIGBLUEBUTTON_ENV_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn(
            "Existing ${BIGBLUEBUTTON_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        self.assertIn(
            'ln -sfn "$BIGBLUEBUTTON_ENV_FILE" "${BIGBLUEBUTTON_VAR_DIR}/.env"',
            self.installer,
        )
        self.assertIn(
            'BIGBLUEBUTTON_SAMPLE_ENV="/opt/bigbluebutton/upstream/sample.env"',
            self.installer,
        )
        secret_vars = (
            "shared_secret",
            "rails_secret",
            "postgresql_secret",
            "livekit_secret",
            "turn_secret",
            "page_token_secret",
            '"$shared"',
            '"$rails"',
            '"$pg"',
            '"$livekit"',
            '"$turn"',
            '"$page"',
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_bounded_probe_and_rollback(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/bigbluebutton/api", text, name)
            self.assertIn("SECONDS + 600", text, name)
            self.assertIn("bigbluebutton_wait_for_health", text, name)
            self.assertIn("BIGBLUEBUTTON_PROBE_SCHEME", text, name)
            self.assertIn("--connect-timeout 2 --max-time 5", text, name)
        self.assertIn("bigbluebutton_rollback_and_probe", self.ct)
        self.assertIn("Rolled back to the previous ${APP} version", self.ct)
        self.assertIn(
            "Rollback version also failed the /bigbluebutton/api probe", self.ct
        )

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "bigbluebutton")
        self.assertEqual(self.meta["name"], "BigBlueButton")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18112)
        self.assertEqual(
            self.meta["config_path"], "/opt/bigbluebutton/bigbluebutton.env"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/bigbluebutton.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 8192)
        self.assertEqual(resources["hdd"], 32)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("Greenlight", notes)
        self.assertIn("admin:create", notes)
        self.assertIn("Secrets warning", notes)
        self.assertIn("TLS and public networking warning", notes)
        self.assertIn("48087", notes)
        self.assertIn("18112", notes)
        self.assertIn("Docker", notes)
        self.assertIn("setup_docker", self.meta["description"])
        self.assertIn("bbb-4.0.3", self.meta["description"])


if __name__ == "__main__":
    unittest.main()
