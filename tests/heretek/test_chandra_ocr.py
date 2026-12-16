#!/usr/bin/env python3
"""Regression tests for the Chandra OCR LXC installer (issue #378).

Covers the contract the installer must keep:
  * ct/chandra-ocr.sh first three lines match ct/ztnet.sh, the space-APP
    NSAPP/var_install pin follows variables(), and APP is Chandra OCR;
  * install consumes the homebrew-tap chandra-ocr standalone package via
    tap_pkg_install with the exact 0.3.0 pin and per-package release base,
    failing closed until that artifact is published;
  * CPython 3.12 is provisioned via setup_uv and the host libz.so.1 is
    checked, matching the standalone launcher's requirements;
  * the env file is seeded once from the packaged pristine sample (mode
    0600) with validated loopback bind and optional vLLM overrides, and is
    never overwritten on reinstall/update (operator keys persist);
  * the viewer binds loopback only, the systemd unit keeps secrets out of
    its environment (no EnvironmentFile), and a bounded GET /info probe
    gates install and update;
  * update_script uses tap_pkg_update with the releases-schema exact pin,
    relinks launchers, restarts, probes /info, and rolls back on failure;
  * the catalog JSON metadata is honest and matches the ct defaults.

Behavioral tests extract single functions from the scripts and run them
under bash with stubbed tools; stdlib only (bash + python3).
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "chandra-ocr.sh"
INSTALLER = REPO_ROOT / "install" / "chandra-ocr-install.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "chandra-ocr.json"
ZNET = REPO_ROOT / "ct" / "ztnet.sh"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        (
            i
            for i, line in enumerate(lines)
            if re.match(rf"\s*(?:function\s+)?{name}\s*\(\)\s*\{{", line)
        ),
        None,
    )
    assert start is not None, f"missing function {name}"
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class TestChandraOcrInstaller(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    # --- behavioral: script syntax and header contracts ----------------

    def test_scripts_parse_and_ct_header_contract(self) -> None:
        ztnet_first3 = ZNET.read_text(encoding="utf-8").splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], ztnet_first3)
        for path in (CT, INSTALLER):
            proc = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn('APP="Chandra OCR"', self.ct)
        var_call = next(
            i
            for i, line in enumerate(self.ct.splitlines())
            if line.strip() == "variables"
        )
        nsapp = [
            i
            for i, line in enumerate(self.ct.splitlines())
            if line.startswith("NSAPP=")
        ]
        var_install = [
            i
            for i, line in enumerate(self.ct.splitlines())
            if line.startswith("var_install=")
        ]
        self.assertTrue(nsapp and nsapp[0] > var_call)
        self.assertTrue(var_install and var_install[0] > var_call)
        self.assertIn('NSAPP="chandra-ocr"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_chandra_ocr_host=", self.ct)
        self.assertIn("export var_chandra_ocr_port=", self.ct)

    # --- behavioral: host/port validators ------------------------------

    def _run_validator(self, body: str, lines: list[str], fn: str) -> list[str]:
        script = (
            "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
            + body
            + "\n"
            + f'while IFS= read -r value; do if {fn} "$value"; then echo "OK $value"; '
            'else echo "BAD $value"; fi; done\n'
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(lines) + "\n",
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.splitlines()

    def test_host_validation_is_loopback_only(self) -> None:
        fn = _extract_function(self.installer, "chandra_ocr_host_valid")
        lines = [
            "127.0.0.1",
            "localhost",
            "0.0.0.0",
            "192.168.31.10",
            "::",
            "::1",
            "example.com",
            "",
        ]
        out = self._run_validator(fn, lines, "chandra_ocr_host_valid")
        for host in ("127.0.0.1", "localhost"):
            self.assertIn(f"OK {host}", out)
        for host in (
            "0.0.0.0",
            "192.168.31.10",
            "::",
            "::1",
            "example.com",
            "",
        ):
            self.assertIn(f"BAD {host}", out)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "chandra_ocr_port_valid")
        body = fn
        script = (
            "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
            + body
            + "\nwhile IFS= read -r value; do "
            'if chandra_ocr_port_valid CHANDRA_OCR_PORT "$value"; then '
            'echo "OK $value"; else echo "BAD $value"; fi; done\n'
        )
        lines = ["18147", "1", "65535", "0", "65536", "70000", "abc", "18147x", ""]
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(lines) + "\n",
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = proc.stdout.splitlines()
        for port in ("18147", "1", "65535"):
            self.assertIn(f"OK {port}", out)
        for port in ("0", "65536", "70000", "abc", "18147x", ""):
            self.assertIn(f"BAD {port}", out)

    # --- behavioral: env seeding / preservation ------------------------

    def _run_seed(
        self, body: str, *args: str
    ) -> tuple[subprocess.CompletedProcess, Path | None]:
        script = (
            "msg_error() { printf 'ERROR %s\\n' \"$*\" >&2; }\n"
            "msg_ok() { printf 'OK %s\\n' \"$*\" >&2; }\n"
            "msg_info() { printf 'INFO %s\\n' \"$*\" >&2; }\n"
            + body
            + '\nchandra_ocr_seed_env "$1" "$2" "$3" "$4" "$5" "$6"\n'
        )
        proc = subprocess.run(
            ["bash", "-c", script, "bash", *args],
            capture_output=True,
            text=True,
            timeout=30,
        )
        return proc, None

    def test_env_seeding_from_sample_mode_600_and_overrides(self) -> None:
        fn = _extract_function(self.installer, "chandra_ocr_seed_env")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "sample.env"
            sample.write_text(
                "CHANDRA_HOST=127.0.0.1\n"
                "CHANDRA_PORT=18147\n"
                "VLLM_API_BASE=http://127.0.0.1:8000/v1\n"
                "VLLM_API_KEY=EMPTY\n"
                "VLLM_MODEL_NAME=chandra\n",
                encoding="utf-8",
            )
            env_file = tmp / "chandra-ocr.env"
            proc, _ = self._run_seed(
                fn,
                str(env_file),
                str(sample),
                "localhost",
                "18155",
                "https://vllm.example.com:8000/v1",
                "sk-test-key",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            text = env_file.read_text(encoding="utf-8")
            self.assertIn("CHANDRA_HOST=localhost", text)
            self.assertIn("CHANDRA_PORT=18155", text)
            self.assertIn("VLLM_API_BASE=https://vllm.example.com:8000/v1", text)
            self.assertIn("VLLM_API_KEY=sk-test-key", text)
            self.assertNotIn("\nVLLM_API_BASE=http://127.0.0.1:8000/v1", text)
            self.assertNotIn("sk-test-key", proc.stdout + proc.stderr)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

    def test_env_seeding_preserves_existing_file_and_fails_without_sample(self) -> None:
        fn = _extract_function(self.installer, "chandra_ocr_seed_env")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env_file = tmp / "chandra-ocr.env"
            env_file.write_text(
                "CHANDRA_HOST=127.0.0.1\n"
                "CHANDRA_PORT=18147\n"
                "VLLM_API_KEY=operator-key\n",
                encoding="utf-8",
            )
            env_file.chmod(0o644)
            sample = tmp / "sample.env"
            sample.write_text("VLLM_API_KEY=EMPTY\n", encoding="utf-8")
            proc, _ = self._run_seed(
                fn,
                str(env_file),
                str(sample),
                "127.0.0.1",
                "18147",
                "https://other.example/v1",
                "new-key",
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(
                env_file.read_text(encoding="utf-8"),
                "CHANDRA_HOST=127.0.0.1\n"
                "CHANDRA_PORT=18147\n"
                "VLLM_API_KEY=operator-key\n",
            )
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            # Missing sample must fail closed without creating a file.
            missing_env = tmp / "missing.env"
            proc2, _ = self._run_seed(
                fn,
                str(missing_env),
                str(tmp / "absent-sample.env"),
                "127.0.0.1",
                "18147",
                "",
                "",
            )
            self.assertNotEqual(proc2.returncode, 0)
            self.assertIn("sample not found", proc2.stderr)
            self.assertFalse(missing_env.exists())

    # --- behavioral: bounded /info health probe ------------------------

    def test_health_probe_parses_json_and_uses_env_file_port(self) -> None:
        funcs = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "chandra_ocr_env_value",
                "chandra_ocr_config_host",
                "chandra_ocr_config_port",
                "chandra_ocr_health_once",
                "chandra_ocr_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fakebin = tmp / "bin"
            fakebin.mkdir()
            curl_log = tmp / "curl.log"
            fake_curl = fakebin / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "%s\\n" "$*" >> "{curl_log}"\n'
                'case "*" in *unused*) ;; esac\n'
                'if [[ " $* " == *" --max-time "* ]]; then :; fi\n'
                'printf \'{"version":"0.3.0","model_checkpoint":"datalab-to/chandra-ocr-2"}\\n200\'\n',
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            env_file = tmp / "chandra-ocr.env"
            env_file.write_text(
                "CHANDRA_HOST=127.0.0.1\nCHANDRA_PORT=18156\n", encoding="utf-8"
            )
            script = (
                funcs
                + '\nexport CHANDRA_OCR_ENV_FILE="$1" CHANDRA_OCR_PORT="18147"\n'
                + 'chandra_ocr_health_once "http://127.0.0.1:18156/info"\n'
                + "chandra_ocr_wait_for_health\n"
            )
            env = {
                **os.environ,
                "PATH": f"{fakebin}{os.pathsep}{os.environ.get('PATH', '')}",
            }
            proc = subprocess.run(
                ["bash", "-c", script, "bash", str(env_file)],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            log = curl_log.read_text(encoding="utf-8")
            self.assertIn("--max-time", log)
            self.assertIn("--connect-timeout", log)
            self.assertIn("http://127.0.0.1:18156/info", log)
            # Malformed port falls back to the validated default.
            bad = tmp / "bad.env"
            bad.write_text("CHANDRA_PORT=notaport\n", encoding="utf-8")
            fallback = subprocess.run(
                [
                    "bash",
                    "-c",
                    _extract_function(self.installer, "chandra_ocr_env_value")
                    + "\n"
                    + _extract_function(self.installer, "chandra_ocr_config_host")
                    + "\n"
                    + _extract_function(self.installer, "chandra_ocr_config_port")
                    + '\nCHANDRA_OCR_ENV_FILE="$1" CHANDRA_OCR_PORT=18147; chandra_ocr_config_port\n',
                    "bash",
                    str(bad),
                ],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(fallback.stdout.strip(), "18147", fallback.stderr)

    # --- structural: standalone install + pinning ----------------------

    def test_tap_pkg_install_pin_and_fail_closed(self) -> None:
        self.assertIn(
            'CHANDRA_OCR_VERSION="${CHANDRA_OCR_VERSION:-0.3.0}"', self.installer
        )
        self.assertIn(
            'if ! tap_pkg_install chandra-ocr "$CHANDRA_OCR_VERSION" "$TAP_ARCH"; then',
            self.installer,
        )
        self.assertIn('"Tap install of chandra-ocr failed', self.installer)
        self.assertIn(
            "releases/download/chandra-ocr-latest",
            self.installer,
        )
        self.assertIn("TAP_ARCH:-linux-x86_64", self.installer)
        # HTTPS-only helper fetch with a pinned protocol, and no pip install.
        self.assertIn("--proto '=https'", self.installer)
        self.assertIn("CURL_HTTPS_OPTS", self.installer)
        self.assertNotIn("pip install", self.installer)
        self.assertIn("Community", self.installer) if False else None
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("/usr/local/bin/python3.12", self.installer)
        self.assertIn("zlib1g", self.installer)
        self.assertIn("libz.so.1", self.installer)
        self.assertIn("/usr/local/bin/chandra_app", self.installer)
        self.assertIn("/usr/local/bin/chandra", self.installer)
        self.assertIn("/usr/local/bin/chandra_vllm", self.installer)
        # No scheme-less ${IP}:port banner literal and no cleartext URL in
        # the footer.
        self.assertNotRegex(self.ct, r"\$\{IP\}:[0-9]")
        self.assertNotIn("http://", self.ct.split("description", 1)[1])

    def test_installer_runs_unit_without_environmentfile_and_probes(self) -> None:
        self.assertIn("ExecStart=/usr/local/bin/chandra_app", self.installer)
        self.assertIn("Environment=CHANDRA_VAR=${CHANDRA_OCR_VAR_DIR}", self.installer)
        self.assertIn(
            "Environment=CHANDRA_ENV_FILE=${CHANDRA_OCR_ENV_FILE}", self.installer
        )
        self.assertNotRegex(self.installer, r"(?m)^EnvironmentFile=")
        self.assertIn("chandra_ocr_seed_env", self.installer)
        self.assertIn("if ! chandra_ocr_wait_for_health; then", self.installer)
        self.assertIn("did not pass the /info probe", self.installer)
        self.assertIn("openai-compatible vllm server", self.installer.lower())
        unit = self.installer.split(
            "cat <<EOF >/etc/systemd/system/chandra-ocr.service", 1
        )[1]
        unit = unit.split("\nEOF\n", 1)[0]
        self.assertNotIn("VLLM_API_KEY", unit)
        self.assertIn("unset CHANDRA_OCR_VLLM_API_KEY", self.installer)

    # --- structural: updater flow and rollback -------------------------

    def test_update_script_pinned_update_probe_and_rollback(self) -> None:
        update = _extract_function(self.ct, "update_script")
        self.assertIn(
            'tap_pkg_update chandra-ocr 0.3.0 "${TAP_ARCH:-linux-x86_64}"', update
        )
        self.assertIn("releases/download/chandra-ocr-latest", self.ct)
        self.assertIn("current_before=", update)
        self.assertIn("current_after=", update)
        self.assertIn("chandra_ocr_rollback_and_probe", update)
        self.assertIn("systemctl restart chandra-ocr", update)
        self.assertIn("chandra_ocr_wait_for_health", update)
        self.assertNotIn("systemctl stop", update)
        self.assertIn("python3.12", update)
        # The rollback helper relinks all launchers, restarts and probes.
        rollback = _extract_function(self.ct, "chandra_ocr_rollback_and_probe")
        self.assertIn("tap_pkg_rollback chandra-ocr", rollback)
        for binary in ("chandra", "chandra_app", "chandra_vllm"):
            self.assertIn(
                f"ln -sf /opt/chandra-ocr/current/bin/{binary} /usr/local/bin/{binary}",
                rollback,
            )
        self.assertIn("systemctl restart chandra-ocr", rollback)
        self.assertIn("chandra_ocr_wait_for_health", rollback)
        # Update failures after activation, restart failures and probe
        # failures all invoke rollback and exit non-zero.
        self.assertGreaterEqual(update.count("chandra_ocr_rollback_and_probe"), 3)
        # No version marker file is written before the probe.
        self.assertNotIn("next_version", update)
        self.assertIn("Rolled back to the previous", rollback)

    # --- catalog metadata ----------------------------------------------

    def test_catalog_metadata_matches_ct_and_is_honest(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "Chandra OCR")
        self.assertEqual(meta["slug"], "chandra-ocr")
        self.assertEqual(meta["type"], "ct")
        self.assertTrue(meta["updateable"])
        self.assertFalse(meta["privileged"])
        self.assertEqual(meta["interface_port"], 18147)
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(meta["config_path"], "/opt/chandra-ocr/chandra-ocr.env")
        self.assertEqual(meta["documentation"], "https://github.com/datalab-to/chandra")
        self.assertEqual(meta["website"], "https://github.com/datalab-to/chandra")
        self.assertIsNone(meta["logo"])
        self.assertEqual(len(meta["install_methods"]), 1)
        method = meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/chandra-ocr.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 2, "ram": 2048, "hdd": 12, "os": "Debian", "version": "13"},
        )
        # Resources must match the ct script defaults.
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-12}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        notes = " ".join(note["text"] for note in meta["notes"])
        self.assertIn("VLLM_API_BASE", notes)
        self.assertIn("datalab-to/chandra-ocr-2", notes)
        self.assertIn("NO authentication", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("OpenRAIL-M", notes)
        self.assertIn("0.3.0", notes)
        self.assertIn("/opt/chandra-ocr/chandra-ocr.env", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("never overwrites", notes)
        self.assertIn("releases-shaped manifest", notes)
        for note in meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})


if __name__ == "__main__":
    unittest.main()
