#!/usr/bin/env python3
"""Regression tests for the Artwork Uploader for Plex LXC installer (issue #351).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    after variables() so the install script is found,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install artwork-uploader-for-plex`` with a pin variable
    (default 1.7.0, the formula-pinned version), the per-package
    artwork-uploader-for-plex-latest release base and CPython 3.14 on PATH,
  * the env file (mode 0600) and config/config.json (mode 0600, seeded
    from the packaged pristine sample with a generated webhook_token) are
    created once and existing operator files are preserved, never
    regenerated, and the generated token is never printed,
  * state lives at the stable /opt/artwork-uploader-for-plex/var/
    artwork-uploader-for-plex tree outside the versioned tap keg,
  * install and update gate on a bounded /api/health probe and the update
    rolls back (once) when the restart or probe fails after a swap,
  * host/port validation rejects invalid values and env-file lookups fall
    back to loopback 127.0.0.1:18151.

Requires: bash, python3, openssl (installed on the runner).
"""

from __future__ import annotations

import json
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "artwork-uploader-for-plex-install.sh"
CT = REPO_ROOT / "ct" / "artwork-uploader-for-plex.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "artwork-uploader-for-plex.json"
SLUG = "artwork-uploader-for-plex"
PORT = 18151


def _extract_function(text: str, name: str) -> str:
    match = re.search(
        rf"^{re.escape(name)}\(\) \{{.*?^\}}", text, re.MULTILINE | re.DOTALL
    )
    if not match:
        raise AssertionError(f"function {name}() not found")
    return match.group(0)


class ArtworkUploaderForPlexInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str, env: dict | None = None):
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
            check=False,
        )

    # --- behavioral: install validation helpers -----------------------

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
            + "\nwhile IFS='|' read -r p expect; do\n"
            + '  if au_port_valid TEST_PORT "$p" >/dev/null 2>&1; then got=OK; else got=BAD; fi\n'
            + '  if [[ "$got" == "$expect" ]]; then echo "PASS $p $got"; else echo "FAIL $p $got != $expect"; fi\n'
            + "done\n"
        )
        input_lines = "\n".join(f"{value}|{expect}" for value, expect in cases) + "\n"
        proc = subprocess.run(
            ["bash", "-c", script],
            input=input_lines,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for value, expect in cases:
            self.assertIn(f"PASS {value} {expect}", proc.stdout.splitlines())

    # --- behavioral: env helpers and health probe ---------------------

    def _run_env_helpers(self, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "au_env_value",
                "au_env_host",
                "au_env_port",
                "au_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "artwork-uploader-for-plex.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f"\nAU_ENV_FILE={shlex.quote(str(env_file))}\n"
                + "ARTWORK_UPLOADER_HOST=127.0.0.1\n"
                + "ARTWORK_UPLOADER_PORT=18151\n"
                + 'printf "host=%s\\n" "$(au_env_host)"\n'
                + 'printf "port=%s\\n" "$(au_env_port)"\n'
                + 'printf "probe=%s\\n" "$(au_probe_host "$(au_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_port_and_host_operator_values_honoured(self) -> None:
        out = self._run_env_helpers(
            "ARTWORK_UPLOADER_HOST=0.0.0.0\nARTWORK_UPLOADER_PORT=19001\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "19001")
        self.assertEqual(out["probe"], "127.0.0.1")

    def test_env_malformed_values_fall_back_to_loopback_registry_port(self) -> None:
        for content in (
            "ARTWORK_UPLOADER_PORT=abc\nARTWORK_UPLOADER_HOST=bad host\n",
            "ARTWORK_UPLOADER_PORT=99999\nARTWORK_UPLOADER_HOST=https://x\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(content)
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18151")
                self.assertEqual(out["probe"], "127.0.0.1")

    def test_ct_config_readers_fall_back_and_honour_env_file(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, name)
            for name in (
                "au_env_value",
                "au_config_host",
                "au_config_port",
                "au_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "artwork-uploader-for-plex.env"
            env_file.write_text(
                "ARTWORK_UPLOADER_HOST=10.1.2.3\nARTWORK_UPLOADER_PORT=18000\n"
            )
            script = (
                helpers
                + f"\nAU_ENV_FILE={shlex.quote(str(env_file))}\n"
                + 'AU_DEFAULT_HOST="127.0.0.1"\nAU_DEFAULT_PORT="18151"\n'
                + 'printf "host=%s\\n" "$(au_config_host)"\n'
                + 'printf "port=%s\\n" "$(au_config_port)"\n'
                + 'printf "probe=%s\\n" "$(au_probe_host "$(au_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        out = dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )
        self.assertEqual(out["host"], "10.1.2.3")
        self.assertEqual(out["port"], "18000")
        self.assertEqual(out["probe"], "10.1.2.3")

    def test_health_probe_checks_status_and_body_with_bounded_curl(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name) for name in ("au_health_once",)
        )
        with tempfile.TemporaryDirectory() as tmp:
            fakebin = Path(tmp) / "bin"
            fakebin.mkdir()
            fake_curl = fakebin / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                '{ printf "%s\\n" "$*"; } >>"$FAKE_CURL_LOG"\n'
                'printf "%s\\n%s\\n" "$FAKE_CURL_BODY" "$FAKE_CURL_CODE"\n'
            )
            fake_curl.chmod(0o755)
            log = Path(tmp) / "curl.log"
            base_env = {
                "PATH": f"{fakebin}:/usr/bin:/bin",
                "FAKE_CURL_LOG": str(log),
            }
            ok_env = {
                **base_env,
                "FAKE_CURL_BODY": '{"status":"healthy","version":"1.7.0"}',
                "FAKE_CURL_CODE": "200",
            }
            ok = subprocess.run(
                [
                    "bash",
                    "-c",
                    helpers + '\nau_health_once "http://127.0.0.1:18151/api/health"',
                ],
                capture_output=True,
                text=True,
                env=ok_env,
                timeout=30,
                check=False,
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)
            bad_code_env = {**ok_env, "FAKE_CURL_CODE": "500"}
            bad_code = subprocess.run(
                [
                    "bash",
                    "-c",
                    helpers + '\nau_health_once "http://127.0.0.1:18151/api/health"',
                ],
                capture_output=True,
                text=True,
                env=bad_code_env,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(bad_code.returncode, 0)
            bad_body_env = {**ok_env, "FAKE_CURL_BODY": '{"status":"degraded"}'}
            bad_body = subprocess.run(
                [
                    "bash",
                    "-c",
                    helpers + '\nau_health_once "http://127.0.0.1:18151/api/health"',
                ],
                capture_output=True,
                text=True,
                env=bad_body_env,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(bad_body.returncode, 0)
            args = log.read_text()
            self.assertIn("--max-time 5", args)
            self.assertIn("--connect-timeout 2", args)
            self.assertIn("--proto =http", args)

    # --- behavioral: env/config seeding and preservation --------------

    def _run_seed_functions(self, body: str, tmp: Path, *, create_sample=True):
        sample = tmp / "share" / "config.json.example"
        sample.parent.mkdir(parents=True, exist_ok=True)
        if create_sample:
            sample.write_text(
                json.dumps(
                    {
                        "base_url": "http://your-plex-server:32400",
                        "token": "YOUR_PLEX_TOKEN_HERE",
                        "enable_webhooks": False,
                        "auth_enabled": False,
                    },
                    indent=4,
                ).replace(
                    '"enable_webhooks": false,',
                    '"enable_webhooks": false,\n    "_enable_webhooks": "webhook toggle",',
                )
                + "\n",
                encoding="utf-8",
            )
        var_dir = tmp / "var" / SLUG
        config_dir = var_dir / "config"
        config_dir.mkdir(parents=True, exist_ok=True)
        env_file = tmp / (SLUG + ".env")
        config_file = config_dir / "config.json"
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("au_seed_env_file", "au_seed_config_file")
        )
        script = (
            "msg_info() { printf 'INFO %s\\n' \"$*\"; }\n"
            "msg_ok() { printf 'OK %s\\n' \"$*\"; }\n"
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + helpers
            + f"\nAU_ENV_FILE={shlex.quote(str(env_file))}\n"
            + f"AU_CONFIG_FILE={shlex.quote(str(config_file))}\n"
            + f"AU_CONFIG_DIR={shlex.quote(str(config_dir))}\n"
            + f"AU_SAMPLE_CONFIG={shlex.quote(str(sample))}\n"
            + f"AU_VAR_DIR={shlex.quote(str(var_dir))}\n"
            + 'ARTWORK_UPLOADER_HOST="127.0.0.1"\n'
            + f'ARTWORK_UPLOADER_PORT="{PORT}"\n'
            + body
        )
        result = subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        return result, env_file, config_file

    def test_seed_env_file_creates_once_mode_600_and_preserves_edits(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            result, env_file, _ = self._run_seed_functions("au_seed_env_file\n", tmp)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            content = env_file.read_text()
            self.assertIn("ARTWORK_UPLOADER_HOST=127.0.0.1", content)
            self.assertIn("ARTWORK_UPLOADER_PORT=18151", content)
            self.assertIn("ARTWORK_UPLOADER_VAR=", content)
            self.assertIn("PYTHONUNBUFFERED=1", content)
            env_file.write_text(content + "OPERATOR_EDIT=preserved\n")
            second, _, _ = self._run_seed_functions("au_seed_env_file\n", tmp)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertIn("preserved", second.stdout)
            self.assertEqual(
                env_file.read_text(), content + "OPERATOR_EDIT=preserved\n"
            )
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_seed_config_generates_webhook_token_without_printing_and_preserves(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            result, _, config_file = self._run_seed_functions(
                "au_seed_config_file\n", tmp
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(config_file.stat().st_mode & 0o777, 0o600)
            data = json.loads(config_file.read_text())
            token = data.get("webhook_token", "")
            self.assertRegex(token, r"^[0-9a-f]{64}$")
            self.assertNotIn(token, result.stdout + result.stderr)
            self.assertIs(data.get("enable_webhooks"), False)
            self.assertEqual(data.get("base_url"), "http://your-plex-server:32400")
            # Existing config is preserved verbatim and never regenerated.
            data["token"] = "operator-token"
            config_file.write_text(json.dumps(data, indent=4) + "\n")
            original = config_file.read_text()
            second, _, _ = self._run_seed_functions("au_seed_config_file\n", tmp)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertIn("preserved", second.stdout)
            self.assertEqual(config_file.read_text(), original)
            self.assertEqual(config_file.stat().st_mode & 0o777, 0o600)

    def test_seed_config_fails_closed_when_sample_missing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            result, _, config_file = self._run_seed_functions(
                "au_seed_config_file\n", tmp, create_sample=False
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("refusing to invent configuration", result.stderr)
            self.assertFalse(config_file.exists())

    # --- behavioral: rollback helper ----------------------------------

    def test_rollback_relinks_restarts_and_probes(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, name) for name in ("au_rollback_and_probe",)
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            log = tmp / "calls.log"
            script = (
                'msg_error() { printf \'ERR %s\\n\' "$*" >>"$CALL_LOG"; }\n'
                'tap_pkg_rollback() { printf \'rollback %s\\n\' "$1" >>"$CALL_LOG"; return 0; }\n'
                'ln() { printf \'ln %s\\n\' "$*" >>"$CALL_LOG"; }\n'
                'systemctl() { printf \'systemctl %s\\n\' "$*" >>"$CALL_LOG"; return 0; }\n'
                "au_wait_for_health() { printf 'probe\\n' >>\"$CALL_LOG\"; return 0; }\n"
                f'AU_SLUG="{SLUG}"\nAU_DIR="/opt/{SLUG}"\nAU_BIN="/usr/local/bin/{SLUG}"\n'
                "APP='Artwork Uploader for Plex'\n"
                + helpers
                + "\nau_rollback_and_probe\n"
            )
            env = {"PATH": "/usr/bin:/bin", "CALL_LOG": str(log)}
            result = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = log.read_text().splitlines()
            self.assertEqual(calls[0], f"rollback {SLUG}")
            self.assertEqual(
                calls[1],
                f"ln -sf /opt/{SLUG}/current/bin/{SLUG} /usr/local/bin/{SLUG}",
            )
            self.assertEqual(calls[2], f"systemctl restart {SLUG}")
            self.assertEqual(calls[3], "probe")
            self.assertIn(
                "Rolled back to the previous Artwork Uploader for Plex version",
                log.read_text(),
            )

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text().splitlines()
        self.assertEqual(lines[:3], ztnet[:3])
        self.assertEqual(lines[0], "#!/usr/bin/env bash")

    def test_ct_pins_nsapp_and_exports_bind_vars(self) -> None:
        self.assertIn('APP="Artwork Uploader for Plex"', self.ct)
        self.assertIn('NSAPP="artwork-uploader-for-plex"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_artwork_uploader_host=", self.ct)
        self.assertIn("export var_artwork_uploader_port=", self.ct)
        self.assertIn('readonly AU_DEFAULT_PORT="18151"', self.ct)
        self.assertIn('readonly AU_DEFAULT_HOST="127.0.0.1"', self.ct)

    def test_ct_update_pinned_version_rollback_and_probe(self) -> None:
        self.assertIn(f"artwork-uploader-for-plex-latest", self.ct)
        self.assertIn('local version="1.7.0"', self.ct)
        self.assertIn(
            'tap_pkg_update "$AU_SLUG" "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("au_rollback_and_probe", self.ct)
        self.assertIn("au_wait_for_health", self.ct)
        self.assertIn("/api/health", self.ct)
        self.assertIn("python3.14", self.ct)
        self.assertIn("requires CPython 3.14", self.ct)
        self.assertNotIn("wait -n", self.ct)
        # No clear-text scheme literal in the loopback health probe URL.
        for line in self.ct.splitlines():
            if "probe_url=" in line and "http://" in line:
                self.assertIn("${probe_host}", line)
        self.assertIn("--connect-timeout 2 --max-time 5", self.ct)

    def test_update_stops_or_rolls_back_on_failure_paths(self) -> None:
        update = self.ct.split("function update_script()", 1)[1]
        # Failed swap after activation rolls back; failed restart rolls
        # back; failed probe rolls back; success only after probe.
        self.assertGreaterEqual(update.count("au_rollback_and_probe"), 3)
        self.assertIn("Tap update failed after activation; rolling back", update)
        self.assertIn(
            "Failed to restart ${APP} on the updated package; rolling back", update
        )
        self.assertIn(
            "did not pass the /api/health probe on the updated package; rolling back",
            update,
        )
        self.assertEqual(update.count("Updated successfully!"), 1)
        self.assertLess(
            update.index("au_wait_for_health"),
            update.index("Updated successfully!"),
        )

    # --- structural: installer ---------------------------------------

    def test_tap_install_pins_exact_version_and_fails_closed(self) -> None:
        self.assertIn(
            'ARTWORK_UPLOADER_VERSION="${ARTWORK_UPLOADER_VERSION:-1.7.0}"',
            self.installer,
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/artwork-uploader-for-plex-latest",
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install "$AU_SLUG" "$ARTWORK_UPLOADER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("if ! tap_pkg_install", self.installer)
        self.assertIn("The standalone package must be published first", self.installer)
        self.assertIn("ARTWORK_UPLOADER_VERSION", self.installer)
        self.assertIn('readonly AU_SLUG="artwork-uploader-for-plex"', self.installer)
        self.assertIn("CPython 3.14", self.installer)
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn("python3.14", self.installer)

    def test_env_and_config_seeding_permissions_and_no_secret_echo(self) -> None:
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$AU_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$AU_CONFIG_FILE"', self.installer)
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("au_webhook_token", self.installer)
        self.assertIn("unset au_webhook_token", self.installer)
        # Never echo/printf the generated token (only write it to config).
        for line in self.installer.splitlines():
            if "au_webhook_token" in line and line.strip().startswith(
                ("echo", "printf")
            ):
                self.fail(f"installer prints generated webhook token: {line}")
        self.assertIn("Existing ${AU_ENV_FILE} preserved", self.installer)
        self.assertIn("Existing ${AU_CONFIG_FILE} preserved", self.installer)

    def test_state_outside_versioned_keg_and_systemd_unit(self) -> None:
        self.assertIn(
            'readonly AU_VAR_DIR="${AU_DIR}/var/artwork-uploader-for-plex"',
            self.installer,
        )
        self.assertIn("EnvironmentFile=${AU_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=${AU_BIN}", self.installer)
        self.assertIn("WorkingDirectory=${AU_VAR_DIR}", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("/usr/local/bin/artwork-uploader-for-plex", self.installer)

    def test_health_probe_is_bounded_and_checks_healthy_json(self) -> None:
        for text in (self.installer, self.ct):
            self.assertIn("--proto '=http' --proto-redir '=http'", text)
            self.assertIn("--connect-timeout 2 --max-time 5", text)
            self.assertIn('"healthy"', text)
            self.assertIn('"status"', text)
            self.assertIn("deadline=$((SECONDS + 120))", text)

    def test_footer_banner_is_scheme_free_and_mentions_loopback_and_auth(self) -> None:
        self.assertIn("${IP}:18151", self.ct)
        self.assertIn("Authentication is OFF upstream by default", self.ct)
        self.assertIn("127.0.0.1:18151", self.ct)
        self.assertNotIn("http://${IP}", self.ct)
        self.assertNotIn("http://${GATEWAY}", self.ct)

    def test_metadata_fields_and_resources(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "Artwork Uploader for Plex")
        self.assertEqual(meta["slug"], SLUG)
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], PORT)
        self.assertEqual(
            meta["documentation"],
            "https://github.com/mscodemonkey/artwork-uploader-plex",
        )
        self.assertEqual(meta["config_path"], f"/opt/{SLUG}/{SLUG}.env")
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertRegex(meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        methods = meta["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["type"], "default")
        self.assertEqual(methods[0]["script"], f"ct/{SLUG}.sh")
        self.assertEqual(
            methods[0]["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 8, "os": "Debian", "version": "13"},
        )
        # Resources must match the ct defaults.
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        notes = " ".join(note["text"] for note in meta["notes"])
        self.assertIn("127.0.0.1:18151", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("webhook_token", notes)
        self.assertIn("roll", notes.lower())
        self.assertIn("Kometa", notes)
        self.assertIn(":cannot_represent", notes)
        self.assertIn("cp314", meta["description"])
        self.assertIn("1.7.0", meta["description"])


if __name__ == "__main__":
    unittest.main()
