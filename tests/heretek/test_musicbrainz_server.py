#!/usr/bin/env python3
"""Regression tests for the MusicBrainz Server LXC installer (issue #442).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    after variables() so ``variables()`` cannot derive a slug that misses
    the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install musicbrainz-server`` with the exact pin 2026-12-03.0
    and the per-package release base, failing closed until the artifact is
    published,
  * Docker Engine with Compose v2 is provisioned through the core
    ``setup_docker`` helper (the ct script requests nesting and keyctl for
    an unprivileged LXC) and the packaged launcher bootstrap/seed-sample
    commands are wired in,
  * the mode-0600 env file under /opt/musicbrainz-server holds the
    generated PostgreSQL password once, never prints it, preserves an
    existing env file and is seeded from the validated host/port settings,
  * bind and public-host validation reject malformed values; config
    parsing falls back to loopback 127.0.0.1:18125 when the env file is
    missing, malformed or out of range,
  * install and update gate on a bounded HTTP 200 root page probe carrying
    the MusicBrainz token, and the update rolls back (once) when the swap,
    image rebuild or probe fails,
  * the metadata JSON matches the ct script resources and honest notes.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "musicbrainz-server-install.sh"
CT = REPO_ROOT / "ct" / "musicbrainz-server.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "musicbrainz-server.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
    """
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


class MusicbrainzServerInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host/public host/port validators ----------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "musicbrainz_server_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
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
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if musicbrainz_server_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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

    def test_public_host_and_port_validation(self) -> None:
        host_fn = _extract_function(self.installer, "musicbrainz_server_host_valid")
        pub_fn = _extract_function(
            self.installer, "musicbrainz_server_public_host_valid"
        )
        port_fn = _extract_function(self.installer, "musicbrainz_server_port_valid")
        script = (
            host_fn
            + "\n"
            + pub_fn
            + "\n"
            + port_fn
            + "\nmsg_error() { :; }\n"
            + 'for h in musicbrainz.example.com 127.0.0.1 localhost a.b.example "https://x" "x.com/p" "bad host" ""; do\n'
            + '  if musicbrainz_server_public_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            + "done\n"
            + 'for p in 18125 1 65535 0 65536 abc ""; do\n'
            + '  if musicbrainz_server_port_valid MUSICBRAINZ_PORT "$p" 2>/dev/null; then echo "POK $p"; else echo "PBAD $p"; fi\n'
            + "done\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in (
            "musicbrainz.example.com",
            "127.0.0.1",
            "localhost",
            "a.b.example",
        ):
            self.assertIn(f"OK {host}", lines)
        for host in ("https://x", "x.com/p", "bad host", ""):
            self.assertIn(f"BAD {host}", lines)
        for port in ("18125", "1", "65535"):
            self.assertIn(f"POK {port}", lines)
        for port in ("0", "65536", "abc", ""):
            self.assertIn(f"PBAD {port}", lines)

    # --- behavioral: env parsing + probe host ------------------------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "musicbrainz_server_env_value",
                "musicbrainz_server_config_host",
                "musicbrainz_server_config_port",
                "musicbrainz_server_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "musicbrainz-server.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nMUSICBRAINZ_SERVER_ENV_FILE="{env_file}"\n'
                + 'MUSICBRAINZ_SERVER_HOST="127.0.0.1"\n'
                + 'MUSICBRAINZ_SERVER_PORT="18125"\n'
                + 'printf "host=%s\\n" "$(musicbrainz_server_config_host)"\n'
                + 'printf "port=%s\\n" "$(musicbrainz_server_config_port)"\n'
                + 'printf "probe=%s\\n" "$(musicbrainz_server_probe_host "$(musicbrainz_server_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "MUSICBRAINZ_BIND_HOST=127.0.0.1\nMUSICBRAINZ_PORT=18125\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18125", "probe": "127.0.0.1"}
                )

    def test_config_parse_wildcard_lan_and_malformed(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "MUSICBRAINZ_BIND_HOST=0.0.0.0\nMUSICBRAINZ_PORT=18125\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_config_helpers(
                    source,
                    "MUSICBRAINZ_BIND_HOST=192.168.31.10\nMUSICBRAINZ_PORT=19000\n",
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["port"], "19000")
                self.assertEqual(out["probe"], "192.168.31.10")
                for bad in (
                    "MUSICBRAINZ_BIND_HOST=bad host\nMUSICBRAINZ_PORT=99999\n",
                    "MUSICBRAINZ_PORT=abc\n",
                    "",
                ):
                    out = self._run_config_helpers(source, bad)
                    self.assertEqual(out["port"], "18125")
                    if "bad host" in bad or bad == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: bounded root page probe --------------------------

    def test_health_probe_uses_bounded_loopback_or_schemeless_url(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18125/"),
            ("0.0.0.0", "http://127.0.0.1:18125/"),
            ("localhost", "http://127.0.0.1:18125/"),
            ("192.168.31.10", "192.168.31.10:18125/"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("http://${host}", source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "musicbrainz_server_env_value",
                    "musicbrainz_server_config_host",
                    "musicbrainz_server_config_port",
                    "musicbrainz_server_probe_host",
                    "musicbrainz_server_health_once",
                    "musicbrainz_server_wait_for_health",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "musicbrainz-server.env"
                        env_file.write_text(
                            f"MUSICBRAINZ_BIND_HOST={bind}\nMUSICBRAINZ_PORT=18125\n",
                            encoding="utf-8",
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nMUSICBRAINZ_SERVER_ENV_FILE="{env_file}"\n'
                            + 'MUSICBRAINZ_SERVER_HOST="127.0.0.1"\n'
                            + 'MUSICBRAINZ_SERVER_PORT="18125"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '<title>MusicBrainz</title>\\n200'; }\n"
                            + "sleep() { :; }\n"
                            + "musicbrainz_server_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text(encoding="utf-8").splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: env file seeding --------------------------------

    def test_seed_env_file_mode_and_values(self) -> None:
        seed_fn = _extract_function(self.installer, "musicbrainz_server_seed_env")
        password = "a1" * 32
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env_file = tmp_path / "opt" / "musicbrainz-server.env"
            var_dir = tmp_path / "opt" / "var"
            script = (
                seed_fn
                + f'\nMUSICBRAINZ_SERVER_ENV_FILE="{env_file}"\n'
                + f'MUSICBRAINZ_SERVER_VAR_DIR="{var_dir}"\n'
                + 'MUSICBRAINZ_SERVER_HOST="127.0.0.1"\n'
                + 'MUSICBRAINZ_SERVER_PORT="18125"\n'
                + 'MUSICBRAINZ_SERVER_PUBLIC_HOST="127.0.0.1"\n'
                + f'musicbrainz_server_seed_env "{password}"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "")
            content = env_file.read_text(encoding="utf-8")
            self.assertIn("MUSICBRAINZ_BIND_HOST=127.0.0.1\n", content)
            self.assertIn("MUSICBRAINZ_PORT=18125\n", content)
            self.assertIn("MUSICBRAINZ_PUBLIC_HOST=127.0.0.1\n", content)
            self.assertIn("MUSICBRAINZ_STANDALONE_SERVER=1\n", content)
            self.assertIn("POSTGRES_USER=musicbrainz\n", content)
            self.assertIn(f"POSTGRES_PASSWORD={password}\n", content)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(var_dir.stat().st_mode & 0o777, 0o700)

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
        self.assertIn('APP="MusicBrainz Server"', self.ct)
        self.assertIn('NSAPP="musicbrainz-server"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_musicbrainz_server_host=", self.ct)
        self.assertIn("export var_musicbrainz_server_port=", self.ct)
        self.assertIn("export var_musicbrainz_server_public_host=", self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)
        # NSAPP/var_install pin must follow variables(), not precede it.
        self.assertLess(
            self.ct.index("\nvariables\n"),
            self.ct.index('\nNSAPP="musicbrainz-server"'),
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
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_pin_and_release_base(self) -> None:
        self.assertIn(
            'MUSICBRAINZ_SERVER_VERSION="${MUSICBRAINZ_SERVER_VERSION:-2026-12-03.0}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install musicbrainz-server "$MUSICBRAINZ_SERVER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("musicbrainz-server-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=musicbrainz-server", self.installer)
        self.assertIn(
            "ln -sf /opt/musicbrainz-server/current/bin/musicbrainz-server /usr/local/bin/musicbrainz-server",
            self.installer,
        )

    def test_docker_and_launcher_bootstrap_seed(self) -> None:
        self.assertIn("setup_docker", self.installer)
        self.assertIn("docker compose version", self.installer)
        self.assertIn("docker --version", self.installer)
        self.assertIn("/usr/local/bin/musicbrainz-server bootstrap", self.installer)
        self.assertIn("/usr/local/bin/musicbrainz-server seed-sample", self.installer)
        self.assertIn(
            'MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE"', self.installer
        )
        self.assertIn(
            'MUSICBRAINZ_SERVER_VAR="$MUSICBRAINZ_SERVER_VAR_DIR"', self.installer
        )
        # No bundled Python/Node/Perl runtime is installed for this wrapper.
        deps = self.installer.split("$STD apt install -y")[1].split("msg_ok")[0]
        for forbidden in ("nodejs", "python3", "perl", "postgresql"):
            self.assertNotIn(forbidden, deps)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$MUSICBRAINZ_SERVER_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        self.assertIn("never printed", self.installer)
        # No msg_* line may interpolate the generated password variables.
        secret_vars = (
            "musicbrainz_server_db_password",
            "ops_db_password",
            "POSTGRES_PASSWORD=",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_env_file_path_stable_outside_keg(self) -> None:
        self.assertIn(
            'MUSICBRAINZ_SERVER_ENV_FILE="/opt/musicbrainz-server/musicbrainz-server.env"',
            self.installer,
        )
        self.assertIn(
            'MUSICBRAINZ_SERVER_ENV_FILE="/opt/musicbrainz-server/musicbrainz-server.env"',
            self.ct,
        )
        self.assertIn(
            'MUSICBRAINZ_SERVER_VAR_DIR="/opt/musicbrainz-server/var"',
            self.installer,
        )
        self.assertIn(
            'MUSICBRAINZ_SERVER_CREDS_FILE="/root/musicbrainz-server-credentials.txt"',
            self.installer,
        )

    def test_service_wiring(self) -> None:
        self.assertIn(
            "Environment=MUSICBRAINZ_SERVER_ENV_FILE=${MUSICBRAINZ_SERVER_ENV_FILE}",
            self.installer,
        )
        self.assertIn(
            "Environment=MUSICBRAINZ_SERVER_VAR=${MUSICBRAINZ_SERVER_VAR_DIR}",
            self.installer,
        )
        self.assertIn(
            "ExecStart=/usr/local/bin/musicbrainz-server serve", self.installer
        )
        self.assertIn("ExecStop=/usr/local/bin/musicbrainz-server down", self.installer)
        self.assertIn("Requires=docker.service", self.installer)
        self.assertIn("After=network-online.target docker.service", self.installer)
        self.assertIn("systemctl enable -q musicbrainz-server", self.installer)
        self.assertIn("systemctl restart musicbrainz-server", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_root_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("SECONDS + 300", text, name)
            self.assertIn("--max-time 10", text, name)
            self.assertIn("MusicBrainz", text, name)
            self.assertIn("musicbrainz_server_wait_for_health", text, name)
            self.assertIn("--proto '=http'", text, name)

    def test_ct_update_uses_per_package_latest_base_and_exact_pin(self) -> None:
        self.assertIn("musicbrainz-server-latest", self.ct)
        self.assertIn('local version="2026-12-03.0"', self.ct)
        self.assertIn(
            'tap_pkg_update musicbrainz-server "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("releases-shaped", self.ct)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback musicbrainz-server", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("musicbrainz_server_wait_for_health"), 3)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "musicbrainz-server")
        self.assertEqual(self.meta["name"], "MusicBrainz Server")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18125)
        self.assertEqual(
            self.meta["config_path"],
            "/opt/musicbrainz-server/musicbrainz-server.env",
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/musicbrainz-server.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 8192)
        self.assertEqual(resources["hdd"], 50)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("sample database", notes)
        self.assertIn("POSTGRES_PASSWORD", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("18125", notes)
        self.assertIn("350 GB", notes)
        self.assertIn("2026-12-03.0", notes)
        self.assertIn("GPL-2.0-or-later", notes)
        self.assertIn("fail closed", notes)


if __name__ == "__main__":
    unittest.main()
