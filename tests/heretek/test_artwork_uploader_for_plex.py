#!/usr/bin/env python3
"""Regression tests for the Artwork Uploader for Plex LXC installer (native uv).

Covers:
  * ct first-3-lines match ct/ztnet.sh and NSAPP is pinned to
    artwork-uploader-for-plex,
  * native direct install from GitHub + uv CPython 3.14 (no homebrew-tap /
    tap-pkg.func),
  * host/port validation and env parsing,
  * env and config seeding (mode 0600, generated webhook_token, preserved
    across reinstalls),
  * bounded /api/health probe in both scripts,
  * updater stages before stopping, writes .installed-version only after
    /api/health probe, and rolls back + restores backups on failure.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import UpdaterSandbox, extract_update_function  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "artwork-uploader-for-plex-install.sh"
CT = REPO_ROOT / "ct" / "artwork-uploader-for-plex.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "artwork-uploader-for-plex.json"
SLUG = "artwork-uploader-for-plex"
PORT = 18151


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


class ArtworkUploaderForPlexInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, env: dict | None = None):
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
            check=False,
        )

    def test_host_validation_accepts_loopback_wildcard_and_ipv4_only(self) -> None:
        fn = _extract_function(self.installer, "au_host_valid")
        valid = ["127.0.0.1", "0.0.0.0", "localhost", "10.0.0.5", "255.255.255.255"]
        invalid = [
            "256.1.1.1",
            "1.2.3",
            "example.com",
            "127.0.0.1;rm -rf /",
            "",
            "::1",
            "https://127.0.0.1",
            "127.0.0.1:18151",
        ]
        script = (
            fn
            + "\nwhile IFS= read -r h; do\n"
            + '  if au_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            + "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for host in valid:
            self.assertIn(f"OK {host}", proc.stdout.splitlines())
        for host in invalid:
            self.assertIn(f"BAD {host}", proc.stdout.splitlines())

    def test_port_validation_rejects_malformed_and_out_of_range(self) -> None:
        fn = _extract_function(self.installer, "au_port_valid")
        cases = [
            ("18151", "OK"),
            ("1", "OK"),
            ("65535", "OK"),
            ("0", "BAD"),
            ("65536", "BAD"),
            ("abc", "BAD"),
            ("", "BAD"),
            ("18151;id", "BAD"),
        ]
        script = (
            "msg_error() { :; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if au_port_valid ARTWORK_UPLOADER_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(p for p, _ in cases) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for port, expected in cases:
            self.assertIn(f"{expected} {port}", proc.stdout.splitlines())

    def test_seed_config_preserves_existing_and_sets_mode_600(self) -> None:
        fn = _extract_function(self.installer, "au_seed_config_file")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_dir = root / "config"
            cfg_dir.mkdir()
            sample = root / "config.json.example"
            sample.write_text(
                '{\n  "enable_webhooks": false,\n  "plex_url": ""\n}\n',
                encoding="utf-8",
            )
            cfg_file = cfg_dir / "config.json"
            script = (
                "msg_info() { :; }\nmsg_ok() { :; }\nmsg_error() { echo \"$*\" >&2; }\n"
                + f'AU_CONFIG_DIR="{cfg_dir}"\n'
                + f'AU_CONFIG_FILE="{cfg_file}"\n'
                + f'AU_SAMPLE_CONFIG="{sample}"\n'
                + fn
                + "\nau_seed_config_file\n"
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(stat.S_IMODE(cfg_file.stat().st_mode), 0o600)
            data = json.loads(cfg_file.read_text(encoding="utf-8"))
            self.assertIn("webhook_token", data)
            self.assertEqual(len(data["webhook_token"]), 64)
            token_before = data["webhook_token"]

            # Re-running preserves existing config.json.
            second = self.run_bash(script)
            self.assertEqual(second.returncode, 0, second.stderr)
            data_after = json.loads(cfg_file.read_text(encoding="utf-8"))
            self.assertEqual(data_after["webhook_token"], token_before)

    def _setup_updater_sandbox(self) -> UpdaterSandbox:
        sb = UpdaterSandbox(
            SLUG,
            app_display="Artwork Uploader for Plex",
            commands=("systemctl", "curl", "tar", "uv", "python3.14", SLUG),
        )
        self.addCleanup(sb.cleanup)
        sb.mkdir_rootfs("opt/artwork-uploader-for-plex/app")
        sb.write_rootfs(
            "opt/artwork-uploader-for-plex/.venv/bin/python",
            "#!/usr/bin/env bash\nexit 0\n",
            mode=0o755,
        )
        sb.write_rootfs(
            "opt/artwork-uploader-for-plex/artwork-uploader-for-plex.env",
            "ARTWORK_UPLOADER_HOST=127.0.0.1\nARTWORK_UPLOADER_PORT=18151\n",
            mode=0o600,
        )
        sb.write_rootfs(
            "opt/artwork-uploader-for-plex/var/artwork-uploader-for-plex/config/config.json",
            '{"webhook_token":"keep-me"}\n',
            mode=0o600,
        )
        sb.write_rootfs("opt/artwork-uploader-for-plex/.installed-version", "v1.6.0\n")
        sb.add_stub("python3.14", '#!/usr/bin/env bash\necho "3.14"\n')
        sb.add_stub(
            "tar",
            '#!/usr/bin/env bash\n'
            'printf "tar %s\\n" "$*" >>"$UPDATER_LOG"\n'
            'dest=""\n'
            'for ((i=1;i<=$#;i++)); do\n'
            '  arg="${!i}"\n'
            '  if [[ "$arg" == "-C" ]]; then j=$((i+1)); dest="${!j}"; fi\n'
            'done\n'
            'if [[ -n "$dest" ]]; then\n'
            '  mkdir -p "$dest/services"\n'
            '  printf "flask\\n" >"$dest/requirements.txt"\n'
            '  printf "web_routes.start_web_server(web_app, DEFAULT_WEB_HOST, port or DEFAULT_WEB_PORT, globals.debug)\\n" >"$dest/artwork_uploader.py"\n'
            '  printf "return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))\\n" >"$dest/services/utility_service.py"\n'
            'fi\n',
        )
        sb.add_stub(
            "uv",
            '#!/usr/bin/env bash\n'
            'printf "uv %s\\n" "$*" >>"$UPDATER_LOG"\n'
            'if [[ "$1" == "venv" ]]; then\n'
            '  mkdir -p "$2/bin"\n'
            '  printf "#!/usr/bin/env bash\\nexit 0\\n" >"$2/bin/python"\n'
            '  chmod +x "$2/bin/python"\n'
            'elif [[ "$1" == "pip" && "${UV_FAIL_INSTALL:-0}" == "1" ]]; then\n'
            '  exit 1\n'
            "fi\n",
        )
        return sb

    def _build_ct_updater_driver(self, sb: UpdaterSandbox) -> Path:
        helpers = "\n".join(
            _extract_function(self.ct, fn)
            for fn in (
                "au_env_value",
                "au_config_host",
                "au_config_port",
                "au_probe_host",
                "au_health_once",
                "au_wait_for_health",
                "au_patch_sources",
                "au_rollback_and_probe",
            )
        )
        update_body = extract_update_function(self.ct)
        extra = {
            f"/usr/local/bin/{SLUG}": str(sb.bin_dir / SLUG),
            f"/tmp/{SLUG}-": str(sb.tmpdir / f"{SLUG}-"),
        }
        rewritten = sb.rewrite(helpers + "\n" + update_body, extra=extra)
        preamble = sb.preamble(
            f'AU_SLUG="{SLUG}"\n'
            f'AU_DIR="{sb.rootfs_path("opt/artwork-uploader-for-plex")}"\n'
            f'AU_APP_DIR="{sb.rootfs_path("opt/artwork-uploader-for-plex/app")}"\n'
            f'AU_VENV_DIR="{sb.rootfs_path("opt/artwork-uploader-for-plex/.venv")}"\n'
            f'AU_VAR_DIR="{sb.rootfs_path("opt/artwork-uploader-for-plex/var/artwork-uploader-for-plex")}"\n'
            f'AU_ENV_FILE="{sb.rootfs_path("opt/artwork-uploader-for-plex/artwork-uploader-for-plex.env")}"\n'
            f'AU_VERSION_FILE="{sb.rootfs_path("opt/artwork-uploader-for-plex/.installed-version")}"\n'
            f'AU_BIN="{sb.bin_dir / SLUG}"\n'
            'AU_DEFAULT_HOST="127.0.0.1"\n'
            'AU_DEFAULT_PORT="18151"\n'
        )
        return sb.write_driver(rewritten, call="update_script", preamble=preamble)

    def test_updater_happy_path_and_rollback(self) -> None:
        sb = self._setup_updater_sandbox()
        sb.set_rules(
            "curl",
            [
                {"match": "api.github.com", "stdout": '{"tag_name":"v1.7.0"}'},
                {"match": "/archive/refs/tags/", "to_output_arg": True, "stdout": "tarball"},
                {"match": "/api/health", "stdout": '{"status":"healthy"}\n200'},
            ],
        )
        driver = self._build_ct_updater_driver(sb)
        result = sb.run(driver)
        self.assertEqual(result.returncode, 0)
        sb.assert_call_order(
            "api.github.com",
            "tar -xzf",
            "uv venv",
            "uv pip install",
            f"systemctl stop {SLUG}",
            f"systemctl restart {SLUG}",
            "http://127.0.0.1:18151/api/health",
        )
        sb.assert_file_content(
            sb.rootfs_path("opt/artwork-uploader-for-plex/.installed-version"),
            "v1.7.0\n",
        )
        sb.assert_file_preserved(
            sb.rootfs_path(
                "opt/artwork-uploader-for-plex/var/artwork-uploader-for-plex/config/config.json"
            ),
            '{"webhook_token":"keep-me"}\n',
            0o600,
        )

    def test_updater_staging_failure_never_stops_service(self) -> None:
        sb = self._setup_updater_sandbox()
        sb.set_rules(
            "curl",
            [
                {"match": "api.github.com", "stdout": '{"tag_name":"v1.7.0"}'},
                {"match": "/archive/refs/tags/", "to_output_arg": True, "stdout": "tarball"},
            ],
        )
        driver = self._build_ct_updater_driver(sb)
        result = sb.run(driver, env_extra={"UV_FAIL_INSTALL": "1"})
        self.assertEqual(result.returncode, 1)
        sb.assert_no_calls("systemctl stop")
        sb.assert_file_content(
            sb.rootfs_path("opt/artwork-uploader-for-plex/.installed-version"),
            "v1.6.0\n",
        )

    def test_updater_restart_failure_rolls_back_and_probes(self) -> None:
        sb = self._setup_updater_sandbox()
        sb.set_rules(
            "curl",
            [
                {"match": "api.github.com", "stdout": '{"tag_name":"v1.7.0"}'},
                {"match": "/archive/refs/tags/", "to_output_arg": True, "stdout": "tarball"},
                {"match": "/api/health", "stdout": '{"status":"healthy"}\n200'},
            ],
        )
        sb.fail_first("systemctl", f"restart {SLUG}", 1)
        driver = self._build_ct_updater_driver(sb)
        result = sb.run(driver)
        self.assertEqual(result.returncode, 1)
        sb.assert_call_order(
            f"systemctl restart {SLUG}",
            "/api/health",
        )
        sb.assert_file_content(
            sb.rootfs_path("opt/artwork-uploader-for-plex/.installed-version"),
            "v1.6.0\n",
        )

    def test_no_homebrew_tap_or_tap_pkg_references(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("tap_pkg", text, name)
            self.assertNotIn("homebrew-tap", text, name)

    def test_ct_first_three_lines_and_nsapp(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8").splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], ztnet)
        self.assertIn('APP="Artwork Uploader for Plex"', self.ct)
        self.assertIn('NSAPP="artwork-uploader-for-plex"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], SLUG)
        self.assertEqual(self.meta["interface_port"], PORT)
        self.assertEqual(self.meta["install_methods"][0]["script"], f"ct/{SLUG}.sh")
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 8)


if __name__ == "__main__":
    unittest.main()
