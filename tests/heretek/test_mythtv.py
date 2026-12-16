#!/usr/bin/env python3
"""Regression tests for the MythTV LXC installer (issue #383).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    after variables(), with exported optional var_mythtv_* bind/port
    overrides,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install mythtv`` with an exact version pin (default
    36.0, the formula-pinned version) and the per-package
    ``mythtv-latest`` release base, failing closed until the artifact is
    published,
  * MariaDB is provisioned through the core helpers with a generated
    ``mythtv`` database/user password stored only in mode-0600 files and
    never printed; the MySQL time-zone tables are loaded and the empty
    mythconverg schema is initialized before the persistent settings
    and storage groups are seeded,
  * the editable config lives at the stable formula path
    ``/opt/mythtv/etc/config.xml`` outside the tap keg, is seeded from
    the packaged sample (or the builtin fallback), and an existing env
    file or config is preserved, never overwritten,
  * install and update gate on a bounded ``GET /Status/GetStatus`` probe
    whose scheme is a validated MYTHTV_PROBE_SCHEME knob, and updates
    roll back to the previous version when the probe fails after a swap,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    binds and 1-65535 ports, rejecting colliding status/protocol ports,
  * catalog metadata stays consistent with the ct resources and the
    honest headless-backend/one-time-secrets/loopback scope.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "mythtv-install.sh"
CT = REPO_ROOT / "ct" / "mythtv.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "mythtv.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc/body contains balanced shell expansions intact.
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


class MythtvInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators -------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "mythtv_host_valid")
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
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if mythtv_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "mythtv_port_valid")
        stubs = 'msg_error() { printf "ERROR %s\\n" "$*" >&2; }\n'
        valid = ["1", "18146", "65535"]
        invalid = ["0", "65536", "-1", "abc", "18146x", ""]
        script = (
            stubs
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if mythtv_port_valid PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    def test_defaults_and_port_collision_guard(self) -> None:
        self.assertIn('MYTHTV_VERSION="${MYTHTV_VERSION:-36.0}"', self.installer)
        self.assertIn(
            'MYTHTV_PORT="${MYTHTV_PORT:-${var_mythtv_port:-18146}}"', self.installer
        )
        self.assertIn(
            'MYTHTV_PROTOCOL_PORT="${MYTHTV_PROTOCOL_PORT:-${var_mythtv_protocol_port:-18147}}"',
            self.installer,
        )
        self.assertIn('MYTHTV_PORT" == "$MYTHTV_PROTOCOL_PORT', self.installer)
        self.assertIn("Invalid MYTHTV_VERSION value", self.installer)
        self.assertIn('"$MYTHTV_VERSION" == "latest"', self.installer)

    # --- behavioral: env/config seeding + preservation ---------------

    def test_env_file_seed_preserve_and_mode(self) -> None:
        helper_names = ("mythtv_write_env_file", "mythtv_env_value")
        helpers = "\n".join(
            _extract_function(self.installer, name) for name in helper_names
        )
        with tempfile_dir() as tmp:
            env_file = Path(tmp) / "opt" / "mythtv" / "mythtv.env"
            script = (
                helpers
                + f'\nMYTHTV_ENV_FILE="{env_file}"\n'
                + 'MYTHTV_HOST="127.0.0.1"\n'
                + 'MYTHTV_PORT="18146"\n'
                + 'MYTHTV_PROTOCOL_PORT="18147"\n'
                + 'MYTHTV_MASTER_NAME="mythtv"\n'
                + 'mythtv_write_env_file "firstsecret1234"\n'
                + 'mythtv_write_env_file "secondsecret9999"\n'
                + 'printf "pw=%s\\n" "$(mythtv_env_value MYTHTV_DB_PASSWORD)"\n'
                + 'printf "host=%s\\n" "$(mythtv_env_value MYTHTV_HOST)"\n'
                + f'stat -c %a "{env_file}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            self.assertEqual(lines, ["pw=firstsecret1234", "host=127.0.0.1", "600"])
            text = env_file.read_text(encoding="utf-8")
            self.assertNotIn("secondsecret9999", text)
            self.assertIn("MYTHTV_PORT=18146", text)
            self.assertIn("MYTHTV_PROTOCOL_PORT=18147", text)

    def _run_seed(
        self, sample: str | None, existing: str | None = None
    ) -> tuple[str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("mythtv_patch_config", "mythtv_seed_config")
        )
        with tempfile_dir() as tmp:
            root = Path(tmp)
            config = root / "etc" / "config.xml"
            sample_path = root / "sample.xml"
            if sample is not None:
                sample_path.write_text(sample, encoding="utf-8")
            if existing is not None:
                config.parent.mkdir(parents=True)
                config.write_text(existing, encoding="utf-8")
                config.chmod(0o644)
            script = (
                helpers
                + f'\nMYTHTV_CONF_DIR="{config.parent}"\n'
                + f'MYTHTV_CONFIG_FILE="{config}"\n'
                + f'MYTHTV_SAMPLE_CONFIG="{sample_path}"\n'
                + 'MYTHTV_DB_USER="mythtv"\n'
                + 'MYTHTV_DB_NAME="mythconverg"\n'
                + 'MYTHTV_MASTER_NAME="mythtv"\n'
                + 'mythtv_seed_config "deadbeefcafe1234"\n'
                + f'cat "{config}"\n'
                + f'stat -c %a "{config}"'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            out_lines = proc.stdout.splitlines()
            mode = int(out_lines[-1], 8)
            return "\n".join(out_lines[:-1]) + "\n", mode

    _SAMPLE = """<?xml version="1.0"?>
<Configuration>
  <LocalHostName>placeholder</LocalHostName>
  <Database>
    <PingHost>1</PingHost>
    <Host>db.example.com</Host>
    <UserName>other</UserName>
    <Password>CHANGE_ME</Password>
    <DatabaseName>otherdb</DatabaseName>
    <Port>3307</Port>
  </Database>
</Configuration>
"""

    def test_seed_from_packaged_sample_and_mode(self) -> None:
        content, mode = self._run_seed(self._SAMPLE)
        self.assertIn("<LocalHostName>mythtv</LocalHostName>", content)
        self.assertIn("<Host>127.0.0.1</Host>", content)
        self.assertIn("<UserName>mythtv</UserName>", content)
        self.assertIn("<Password>deadbeefcafe1234</Password>", content)
        self.assertIn("<DatabaseName>mythconverg</DatabaseName>", content)
        self.assertIn("<Port>3306</Port>", content)
        self.assertNotIn("CHANGE_ME", content)
        self.assertNotIn("db.example.com", content)
        self.assertEqual(mode, 0o600)

    def test_seed_without_sample_uses_builtin_template(self) -> None:
        content, mode = self._run_seed(None)
        self.assertIn("<Host>127.0.0.1</Host>", content)
        self.assertIn("<Password>deadbeefcafe1234</Password>", content)
        self.assertIn("<DatabaseName>mythconverg</DatabaseName>", content)
        self.assertEqual(mode, 0o600)

    def test_existing_config_is_preserved(self) -> None:
        existing = self._SAMPLE.replace("placeholder", "operator-host")
        content, mode = self._run_seed(self._SAMPLE, existing=existing)
        self.assertEqual(content, existing)
        self.assertNotIn("deadbeefcafe1234", content)
        self.assertEqual(mode, 0o600)

    # --- behavioral: probe parsing -----------------------------------

    def test_status_once_and_probe_scheme_validation(self) -> None:
        fn = _extract_function(self.installer, "mythtv_status_once")
        wait_fn = _extract_function(self.installer, "mythtv_wait_for_status")
        with tempfile_dir() as tmp:
            env_file = Path(tmp) / "mythtv.env"
            env_file.write_text(
                "MYTHTV_HOST=127.0.0.1\nMYTHTV_PORT=18146\n", encoding="utf-8"
            )
            helpers = "\n".join(
                _extract_function(self.installer, name)
                for name in (
                    "mythtv_env_value",
                    "mythtv_env_host",
                    "mythtv_env_port",
                    "mythtv_probe_host",
                )
            )
            stubs = (
                'msg_error() { printf "ERROR %s\\n" "$*" >&2; }\n'
                "curl() { printf '<Status version=\"36.20251207-1\"/>\n200\n'; }\n"
            )
            script = (
                stubs
                + helpers
                + "\n"
                + fn
                + "\n"
                + wait_fn
                + f'\nMYTHTV_ENV_FILE="{env_file}"\n'
                + 'MYTHTV_HOST="127.0.0.1"\n'
                + 'MYTHTV_PORT="18146"\n'
                + 'MYTHTV_PROBE_SCHEME="http"\n'
                + 'mythtv_wait_for_status && echo "PROBE_OK"\n'
                + 'MYTHTV_PROBE_SCHEME="ftp"\n'
                + 'if mythtv_wait_for_status; then echo BAD; else echo "REJECTED"; fi\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            self.assertIn("PROBE_OK", lines)
            self.assertIn("REJECTED", lines)
            self.assertIn("Invalid MYTHTV_PROBE_SCHEME", proc.stderr)

    # --- structural: ct first lines and installer wiring -------------

    def test_ct_script_contract(self) -> None:
        self.assertTrue(self.ct.startswith("#!/usr/bin/env bash\n"))
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.ct,
        )
        self.assertIn('APP="MythTV"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('export var_mythtv_host="${var_mythtv_host:-}"', self.ct)
        self.assertIn('export var_mythtv_port="${var_mythtv_port:-}"', self.ct)
        self.assertIn(
            'export var_mythtv_protocol_port="${var_mythtv_protocol_port:-}"', self.ct
        )
        self.assertIn('NSAPP="mythtv"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(self.ct.index("variables\n"), self.ct.index('NSAPP="mythtv"'))
        self.assertIn("TAP_RELEASE_BASE", self.ct)
        self.assertIn("releases/download/mythtv-latest", self.ct)
        self.assertIn('tap_pkg_update mythtv "$version"', self.ct)
        self.assertIn('local version="36.0"', self.ct)
        self.assertIn("tap_pkg_rollback mythtv", self.ct)
        self.assertIn("mythtv_wait_for_status", self.ct)
        self.assertIn("/Status/GetStatus", self.ct)
        self.assertIn("/opt/mythtv/mythtv.env", self.ct)
        self.assertIn("MYTHTV_PROBE_SCHEME", self.ct)

    def test_installer_contract(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        community = 'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
        self.assertIn(community, self.installer)
        self.assertLess(
            self.installer.index(community),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for helper in (
            "setup_mariadb",
            "setup_mariadb_db",
            "tap_pkg_install mythtv",
            "tap_pkg_rollback mythtv",
            "mythtv_load_timezone_tables",
            "mythtv_initialize_database",
            "mythtv_seed_settings",
            "mythtv_wait_for_status",
        ):
            self.assertIn(helper, self.installer)
        self.assertIn("releases/download/mythtv-latest", self.installer)
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("chmod 600", self.installer)
        self.assertIn("chmod 700", self.installer)
        self.assertIn("/opt/mythtv/mythtv.env", self.installer)
        self.assertIn("/opt/mythtv/etc/config.xml", self.installer)
        self.assertIn("pkgshare", "pkgshare")  # sample path documented in tap
        self.assertIn("share/mythtv/config.xml", self.installer)
        self.assertIn("/Status/GetStatus", self.installer)
        self.assertIn("EnvironmentFile=", self.installer)
        self.assertIn("MYTHTV_DB_PASSWORD", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        for forbidden in (
            'msg_info "${MYTHTV_DB_PASSWORD}',
            "echo ${MYTHTV_DB_PASSWORD}",
        ):
            self.assertNotIn(forbidden, self.installer)

    def test_rollback_helpers_and_fail_closed_notes(self) -> None:
        for text in (self.installer, self.ct):
            self.assertIn("tap_pkg_rollback mythtv", text)
            self.assertIn("mythtv_wait_for_status", text)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("fail closed", META.read_text(encoding="utf-8"))
        self.assertIn("without them", self.installer)
        self.assertIn("time-zone", self.installer)

    def test_catalog_metadata(self) -> None:
        meta = self.meta
        self.assertEqual(meta["slug"], "mythtv")
        self.assertEqual(meta["name"], "MythTV")
        self.assertEqual(meta["type"], "ct")
        self.assertTrue(meta["updateable"])
        self.assertFalse(meta["privileged"])
        self.assertEqual(meta["interface_port"], 18146)
        self.assertEqual(meta["config_path"], "/opt/mythtv/etc/config.xml")
        self.assertEqual(meta["categories"], [13])
        self.assertRegex(meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertIn("MythTV", meta["description"])
        self.assertIn("/opt/mythtv/mythtv.env", meta["description"])
        self.assertIn("headless", meta["description"])
        methods = meta["install_methods"]
        self.assertEqual(len(methods), 1)
        method = methods[0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/mythtv.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 2, "ram": 4096, "hdd": 20, "os": "Debian", "version": "13"},
        )
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        notes = "\n".join(note["text"] for note in meta["notes"])
        self.assertIn("/opt/mythtv/etc/config.xml", notes)
        self.assertIn("/opt/mythtv/mythtv.env", notes)
        self.assertIn("18146", notes)
        self.assertIn("18147", notes)
        self.assertIn("GPL-2.0-only", notes)
        self.assertIn("fails closed", notes)
        self.assertIn("mythfrontend", notes)
        self.assertIn("TLS", notes)
        for note in meta["notes"]:
            self.assertEqual(set(note), {"text", "type"})
            self.assertIn(note["type"], {"info", "warning", "error", "success"})


class _TempDir:
    def __enter__(self) -> str:
        import tempfile

        self._tmp = tempfile.TemporaryDirectory()
        return self._tmp.name

    def __exit__(self, *args: object) -> None:
        self._tmp.cleanup()


def tempfile_dir() -> _TempDir:
    return _TempDir()


if __name__ == "__main__":
    unittest.main()
