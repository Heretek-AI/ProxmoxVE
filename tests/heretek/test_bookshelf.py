#!/usr/bin/env python3
"""Regression tests for the Bookshelf LXC installer (issue #339).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    variables() cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install bookshelf`` with a pin variable (default
    0.4.21.20260911032746-git3ac41f7, the formula/registry version) and
    the per-package release base, failing closed until the artifact is
    published,
  * runtime dependencies for the .NET 6 publish (libsqlite3-0 and ICU via
    libicu-dev) are installed and checked, the launcher is verified to be
    relocated away from a Homebrew prefix, and a stale/unrelocated
    launcher is refused,
  * the stable env file /opt/bookshelf/bookshelf.env is seeded once with
    mode 0600 and preserved verbatim across reinstalls, and the stable
    data directory /opt/bookshelf/var/bookshelf is created mode 0700 and
    survives updates,
  * bind host/port/version validation rejects invalid values, env parsing
    falls back to loopback 127.0.0.1:18153, the bounded GET /ping probe
    checks HTTP 200 plus the status/OK tokens, and the updater pins the
    exact version, rolls back conditionally, and probes after restart,
  * metadata fields and honest notes for the catalog.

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
INSTALLER = REPO_ROOT / "install" / "bookshelf-install.sh"
CT = REPO_ROOT / "ct" / "bookshelf.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "bookshelf.json"
VERSION = "0.4.21.20260911032746-git3ac41f7"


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


class BookshelfInstallerTests(unittest.TestCase):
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

    # --- behavioral: validators ---------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "bookshelf_host_valid")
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
            '  if bookshelf_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "bookshelf_port_valid")
        cases = {
            "1": True,
            "18153": True,
            "65535": True,
            "0": False,
            "65536": False,
            "abc": False,
            "": False,
            "18055.5": False,
            "-1": False,
        }
        script = fn + (
            "\nwhile IFS=: read -r p expected; do\n"
            '  if bookshelf_port_valid "$p"; then got=OK; else got=BAD; fi\n'
            '  echo "$p:$got:$expected"\n'
            "done\n"
        )
        payload = "\n".join(
            f"{port}:{'OK' if ok else 'BAD'}" for port, ok in cases.items()
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input=payload + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for line in proc.stdout.splitlines():
            port, got, expected = line.split(":")
            self.assertEqual(got, expected, port)

    def test_version_validation(self) -> None:
        fn = _extract_function(self.installer, "bookshelf_version_valid")
        valid = [VERSION, "2.30.0", "1.0.0-rc1"]
        invalid = ["latest", "", "..", "a..b", "bad/version", "bad version", "x" * 65]
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if bookshelf_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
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

    # --- behavioral: env parsing + probe host -------------------------

    def _run_env_helpers(self, source: str, content: str) -> dict:
        names = (
            "bookshelf_env_value",
            "bookshelf_env_host",
            "bookshelf_env_port",
            "bookshelf_probe_host",
        )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "bookshelf.env"
            if content is not None:
                env_file.write_text(content, encoding="utf-8")
            script = (
                helpers
                + f'\nBOOKSHELF_ENV_FILE="{env_file}"\n'
                + 'BOOKSHELF_DEFAULT_PORT="18153"\n'
                + 'BOOKSHELF_HOST="127.0.0.1"\n'
                + 'BOOKSHELF_PORT="18153"\n'
                + 'printf "host=%s\\n" "$(bookshelf_env_host)"\n'
                + 'printf "port=%s\\n" "$(bookshelf_env_port)"\n'
                + 'printf "probe=%s\\n" "$(bookshelf_probe_host "$(bookshelf_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_valid_and_loopback_defaults(self) -> None:
        content = (
            "Readarr__Server__BindAddress=127.0.0.1\nReadarr__Server__Port=18153\n"
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content)
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18153", "probe": "127.0.0.1"}
                )

    def test_env_parse_malformed_falls_back(self) -> None:
        content = "Readarr__Server__BindAddress=bad host\nReadarr__Server__Port=99999\n"
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content)
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18153")
        out = self._run_env_helpers(self.installer, "")
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["port"], "18153")

    def test_env_probe_host_wildcard_and_lan(self) -> None:
        for bind, probe in (
            ("0.0.0.0", "127.0.0.1"),
            ("127.0.0.10", "127.0.0.1"),
            ("localhost", "127.0.0.1"),
            ("192.168.31.10", "192.168.31.10"),
        ):
            with self.subTest(bind=bind):
                out = self._run_env_helpers(
                    self.installer,
                    f"Readarr__Server__BindAddress={bind}\nReadarr__Server__Port=18153\n",
                )
                self.assertEqual(out["host"], bind)
                self.assertEqual(out["probe"], probe)

    # --- behavioral: env seeding + data dir perms ---------------------

    def test_seed_env_mode600_and_preserve_existing(self) -> None:
        fn = "\n".join(
            _extract_function(self.installer, name)
            for name in ("bookshelf_seed_env", "bookshelf_prepare_dirs")
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "opt" / "bookshelf" / "bookshelf.env"
            data_dir = root / "opt" / "bookshelf" / "var" / "bookshelf"
            script = (
                "msg_info() { :; }\nmsg_ok() { :; }\n"
                'msg_error() { printf "%s\\n" "$*" >&2; }\n'
                + fn
                + f'\nBOOKSHELF_ENV_FILE="{env_file}"\n'
                + f'BOOKSHELF_DATA_DIR="{data_dir}"\n'
                + 'BOOKSHELF_HOST="127.0.0.1"\n'
                + 'BOOKSHELF_PORT="18153"\n'
                + "bookshelf_prepare_dirs\n"
                + "bookshelf_seed_env\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(data_dir.is_dir())
            self.assertEqual(stat.S_IMODE(data_dir.stat().st_mode), 0o700)
            content = env_file.read_text(encoding="utf-8")
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            self.assertIn("Readarr__Server__BindAddress=127.0.0.1", content)
            self.assertIn("Readarr__Server__Port=18153", content)
            self.assertIn(f"BOOKSHELF_DATA_DIR={data_dir}", content)
            self.assertIn("METADATA_URL=https://hardcover.bookinfo.pro", content)
            self.assertIn("HARDCOVER=true", content)
            self.assertIn("#Readarr__Postgres__Host=127.0.0.1", content)
            # Operator edits are preserved verbatim on reinstall; mode is re-enforced.
            env_file.write_text("# operator\nHARDCOVER=false\n", encoding="utf-8")
            env_file.chmod(0o644)
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                env_file.read_text(encoding="utf-8"), "# operator\nHARDCOVER=false\n"
            )
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            # Even an existing empty file is preserved (never regenerated).
            env_file.write_text("", encoding="utf-8")
            env_file.chmod(0o644)
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(encoding="utf-8"), "")
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

    def test_seed_env_rejects_symlink(self) -> None:
        fn = _extract_function(self.installer, "bookshelf_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            external = root / "external.env"
            external.write_text("ORIGINAL=1\n", encoding="utf-8")
            env_file = root / "bookshelf.env"
            env_file.symlink_to(external)
            script = (
                "msg_info() { :; }\nmsg_ok() { :; }\n"
                'msg_error() { printf "%s\\n" "$*" >&2; }\n'
                + fn
                + f'\nBOOKSHELF_ENV_FILE="{env_file}"\n'
                + f'BOOKSHELF_DATA_DIR="{root / "var"}"\n'
                + 'BOOKSHELF_HOST="127.0.0.1"\nBOOKSHELF_PORT="18153"\n'
                + "bookshelf_seed_env\n"
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must not be a symlink", result.stderr)
            self.assertEqual(external.read_text(encoding="utf-8"), "ORIGINAL=1\n")

    # --- behavioral: probe parsing and runtime libs -------------------

    def test_health_once_parses_status_and_code(self) -> None:
        fn = _extract_function(self.installer, "bookshelf_health_once")
        cases = (
            ('{"status":"OK"}', "200", 0),
            ('{"status":"Error"}', "500", 1),
            ('{"status":"OK"}', "500", 1),
            ('{"status":"Error"}', "200", 1),
            ("not-json", "200", 1),
        )
        for body, code, expected in cases:
            with self.subTest(body=body, code=code):
                script = (
                    fn
                    + '\ncurl() { printf \'%s\\n%s\\n\' "$PROBE_BODY" "$PROBE_CODE"; }\n'
                    + f"PROBE_BODY='{body}'\nPROBE_CODE=\"{code}\"\n"
                    + "bookshelf_health_once http://127.0.0.1:18153/ping\n"
                )
                result = self.run_bash(script)
                self.assertEqual(result.returncode == 0, expected == 0, result.stderr)

    def test_runtime_ready_requires_sqlite_and_icu(self) -> None:
        fn = _extract_function(self.installer, "bookshelf_runtime_ready")
        cases = (
            (
                "libsqlite3.so.0 (libc6,x86-64) => /usr/lib/libsqlite3.so.0\nlibicuuc.so.76\n",
                0,
            ),
            ("libsqlite3.so.0 (libc6,x86-64) => /usr/lib/libsqlite3.so.0\n", 1),
            ("libicuuc.so.76\n", 1),
            ("", 1),
        )
        for libs, expected in cases:
            with self.subTest(libs=libs):
                script = (
                    fn
                    + '\nldconfig() { printf "%s\\n" "$LDCONFIG_OUT"; }\n'
                    + f"LDCONFIG_OUT='{libs}'\n"
                    + "bookshelf_runtime_ready\n"
                )
                result = self.run_bash(script)
                self.assertEqual(result.returncode == 0, expected == 0, result.stderr)

    # --- structural: ct script ----------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="Bookshelf"', self.ct)
        self.assertIn('NSAPP="bookshelf"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_bookshelf_host=", self.ct)
        self.assertIn("export var_bookshelf_port=", self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_ct_update_pins_exact_version_and_rolls_back(self) -> None:
        self.assertIn("bookshelf-latest", self.ct)
        self.assertIn(f'BOOKSHELF_PINNED_VERSION="{VERSION}"', self.ct)
        self.assertIn('tap_pkg_update bookshelf "$BOOKSHELF_PINNED_VERSION"', self.ct)
        self.assertNotIn("tap_pkg_update bookshelf latest", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback bookshelf", self.ct)
        self.assertIn("bookshelf_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("bookshelf_wait_for_health"), 3)
        # Sonar S5332: no public clear-text URL in the probe; probe URL is
        # built from the validated host/port variables.
        self.assertNotIn('"http://${host', self.ct)
        self.assertIn('probe_url="http://${probe_host}:${port}/ping"', self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("wait -n", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_install_source_idiom_and_tap_pin(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertIn(
            f'BOOKSHELF_VERSION="${{BOOKSHELF_VERSION:-{VERSION}}}"', self.installer
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            'tap_pkg_install bookshelf "$BOOKSHELF_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("bookshelf-latest", self.installer)
        self.assertIn("package=bookshelf", self.installer)
        self.assertIn("must be published first", self.installer)
        # Helper fetch is HTTPS-restricted.
        self.assertIn(
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
            self.installer,
        )

    def test_install_dependencies_and_runtime_check(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "ca-certificates",
            "curl",
            "jq",
            "libicu-dev",
            "libsqlite3-0",
            "zstd",
        ):
            self.assertIn(pkg, deps)
        self.assertNotIn("postgresql", deps.lower())
        self.assertIn("bookshelf_runtime_ready", self.installer)
        self.assertIn("libsqlite3.so.0", self.installer)
        self.assertIn("libicu", self.installer)

    def test_stable_env_and_data_outside_versioned_keg(self) -> None:
        self.assertIn(
            'BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"', self.installer
        )
        self.assertIn('BOOKSHELF_ENV_FILE="/opt/bookshelf/bookshelf.env"', self.ct)
        self.assertIn(
            'BOOKSHELF_DATA_DIR="/opt/bookshelf/var/bookshelf"', self.installer
        )
        self.assertIn('chmod 700 "$BOOKSHELF_DATA_DIR"', self.installer)
        self.assertIn('chmod 600 "$BOOKSHELF_ENV_FILE"', self.installer)
        self.assertIn("Existing ${BOOKSHELF_ENV_FILE} preserved", self.installer)
        self.assertIn("no secrets generated", self.installer)

    def test_launcher_relocation_guard(self) -> None:
        self.assertIn("/opt/bookshelf/current/libexec/bookshelf", self.installer)
        self.assertIn("/home/linuxbrew|/opt/brew", self.installer)
        self.assertIn("not relocated for this host", self.installer)
        self.assertIn(
            "ln -sf /opt/bookshelf/current/bin/bookshelf /usr/local/bin/bookshelf",
            self.installer,
        )

    def test_service_unit_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${BOOKSHELF_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/bookshelf", self.installer)
        self.assertIn("WorkingDirectory=/opt/bookshelf", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("systemctl enable -q bookshelf", self.installer)
        self.assertIn("systemctl restart bookshelf", self.installer)
        unit = self.installer.split("cat <<EOF >/etc/systemd/system/bookshelf.service")[
            1
        ].split("\nEOF", 1)[0]
        # Secrets live only in the mode-0600 env file; never inline in the unit.
        for forbidden in (
            "Readarr__Postgres__Password",
            "Password=",
            "DATABASE_URL",
            "SECRET",
        ):
            self.assertNotIn(forbidden, unit)

    def test_bounded_ping_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/ping", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("bookshelf_wait_for_health", text, name)
            self.assertNotIn("http://${IP}", text, name)

    def test_postgres_optional_not_provisioned(self) -> None:
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertIn("#Readarr__Postgres__Host=127.0.0.1", self.installer)
        self.assertIn("Optional external PostgreSQL", self.installer)
        notes = "\n".join(note["text"] for note in self.meta["notes"])
        self.assertIn("Readarr__Postgres__Host", notes)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "bookshelf")
        self.assertEqual(self.meta["name"], "Bookshelf")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18153)
        self.assertEqual(self.meta["config_path"], "/opt/bookshelf/bookshelf.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/bookshelf.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(note["text"] for note in self.meta["notes"])
        self.assertIn("no default application credentials", notes.lower())
        self.assertIn("first-run wizard", notes)
        self.assertIn("18153", notes)
        self.assertIn("TLS", notes)
        self.assertIn("Hardcover", notes)
        self.assertIn("softcover", notes)
        self.assertIn("goodreads", notes.lower())
        self.assertIn("PostgreSQL", notes)
        self.assertIn("SQLite", notes)
        self.assertIn(VERSION, notes)
        self.assertIn("fail closed", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("libsqlite3", notes)
        self.assertIn("icu", notes.lower())
        self.assertIn("/ping", self.meta["description"])


if __name__ == "__main__":
    unittest.main()
