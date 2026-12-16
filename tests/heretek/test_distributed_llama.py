#!/usr/bin/env python3
"""Regression tests for the Distributed Llama LXC installer (issue #416).

Covers the installer contract:
  * ct script first three lines match the repo header, APP/NSAPP pin the
    hyphenated slug, and host/port overrides are exported,
  * the standalone tap package is installed/updated through tap_pkg.func
    with exact pinned version 0.17.1 and per-package release base, failing
    closed until the distributed-llama-latest release exists,
  * host/port validators and env-file config parsing (ct + installer),
  * the bounded GET /v1/models probe, model download pinning and the
    update rollback path,
  * env/config seeding from the packaged sample without overwriting, mode
    0600, and preservation outside the versioned tap keg,
  * catalog JSON metadata (slug, port 18135 without conflicting ports,
    resources matching ct defaults, notes covering model download, no auth,
    TLS, updates pin and licence/platform limits).

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions. Stdlib-only.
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
INSTALLER = REPO_ROOT / "install" / "distributed-llama-install.sh"
CT = REPO_ROOT / "ct" / "distributed-llama.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "distributed-llama.json"
ZTNET_CT = REPO_ROOT / "ct" / "ztnet.sh"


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


class DistributedLlamaInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- ct header / slug / update contract --------------------------

    def test_ct_first_lines_and_nsapp_pin(self) -> None:
        self.assertEqual(
            self.ct.splitlines()[:3],
            ZTNET_CT.read_text(encoding="utf-8").splitlines()[:3],
        )
        self.assertIn('APP="Distributed Llama"', self.ct)
        var_idx = self.ct.index("\nvariables\n")
        pin_idx = self.ct.index('NSAPP="distributed-llama"')
        self.assertLess(var_idx, pin_idx)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn(
            'export var_distributed_llama_host="${var_distributed_llama_host:-}"',
            self.ct,
        )
        self.assertIn(
            'export var_distributed_llama_port="${var_distributed_llama_port:-}"',
            self.ct,
        )
        self.assertIn('var_cpu="${var_cpu:-4}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)

    def test_ct_update_flow_pins_version_and_rolls_back(self) -> None:
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/distributed-llama-latest"',
            self.ct,
        )
        self.assertIn('local version="0.17.1"', self.ct)
        self.assertIn(
            'tap_pkg_update distributed-llama "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("tap_pkg_rollback distributed-llama", self.ct)
        self.assertNotIn("tap_pkg_update distributed-llama latest", self.ct)
        self.assertIn("releases-shaped manifest", self.ct)
        self.assertIn('tap_pkg_update\'s "latest"', self.ct)
        self.assertIn("fails closed", self.ct)
        # Probe is called before the success marker in update_script.
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update.index("if dllama_wait_for_health; then"),
            update.index('msg_ok "Updated successfully!"'),
        )
        self.assertIn("dllama_link_commands", self.ct)
        self.assertIn("/opt/distributed-llama/current/bin/distributed-llama", self.ct)
        self.assertIn("/opt/distributed-llama/current/bin/dllama-api", self.ct)

    # --- installer tap-package / model / env contract ---------------

    def test_install_tap_package_pin_and_fail_closed(self) -> None:
        comm = self.installer.index("COMMUNITY_SCRIPTS_URL=")
        func = self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(comm, func)
        self.assertIn('DLLAMA_VERSION="${DLLAMA_VERSION:-0.17.1}"', self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/distributed-llama-latest"',
            self.installer,
        )
        self.assertIn(
            'if ! tap_pkg_install distributed-llama "$DLLAMA_VERSION" "$TAP_ARCH"; then',
            self.installer,
        )
        self.assertIn("releases-shaped manifest", self.installer)
        self.assertIn('tap_pkg_install\'s "latest" resolution', self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("/usr/local/lib/heretek/tap-pkg.func", self.installer)
        # host-library and tool dependencies for the native ELFs + tap-pkg
        for dep in ("ca-certificates", "curl", "jq", "libstdc++6", "zstd"):
            self.assertIn(dep, self.installer)
        # standalone relocation guard
        self.assertIn("grep -q '/home/linuxbrew'", self.installer)

    def test_install_model_download_is_pinned_https_and_preserves_files(self) -> None:
        self.assertIn(
            'DLLAMA_HF_COMMIT="bb0720ff3930f04b06f825c3361800a940493bc3"',
            self.installer,
        )
        self.assertIn(
            "resolve/${DLLAMA_HF_COMMIT}/dllama_model_qwen3_0.6b_q40.m?download=true",
            self.installer,
        )
        self.assertIn(
            "resolve/${DLLAMA_HF_COMMIT}/dllama_tokenizer_qwen3_0.6b.t?download=true",
            self.installer,
        )
        self.assertIn("dllama_model_qwen3_0.6b_q40.m", self.installer)
        self.assertIn("dllama_tokenizer_qwen3_0.6b_q40.t", self.installer)
        fetch = _extract_function(self.installer, "dllama_fetch_file")
        self.assertIn('if [[ -s "$dest" ]]; then', fetch)
        self.assertIn("--proto '=https'", fetch)
        self.assertIn("--proto-redir '=https'", fetch)
        self.assertIn('mv -f -- "$tmp" "$dest"', fetch)
        # No fabricated checksum/verification claims for the model files.
        self.assertNotIn("sha256sum", fetch)

    def test_install_env_seeding_and_permissions(self) -> None:
        self.assertIn(
            'DLLAMA_ENV_FILE="/opt/distributed-llama/distributed-llama.env"',
            self.installer,
        )
        self.assertIn(
            'DLLAMA_SAMPLE_ENV="/opt/distributed-llama/current/share/distributed-llama/distributed-llama.env.example"',
            self.installer,
        )
        self.assertIn('if [[ -s "$DLLAMA_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            "Existing ${DLLAMA_ENV_FILE} preserved; not overwritten", self.installer
        )
        self.assertIn('cp "$DLLAMA_SAMPLE_ENV" "$DLLAMA_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$DLLAMA_ENV_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn(
            'DLLAMA_VAR_DIR="/opt/distributed-llama/var/distributed-llama"',
            self.installer,
        )

    def test_install_systemd_unit_and_probe(self) -> None:
        self.assertIn("EnvironmentFile=${DLLAMA_ENV_FILE}", self.installer)
        self.assertIn("Environment=DLLAMA_VAR=${DLLAMA_VAR_DIR}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/distributed-llama", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("systemctl enable -q distributed-llama", self.installer)
        self.assertIn("if ! dllama_wait_for_health; then", self.installer)
        self.assertIn("/v1/models", self.installer)
        self.assertIn("--proto '=http'", self.installer)
        self.assertIn("--connect-timeout 2 --max-time 5", self.installer)

    # --- behavioral: host/port validation ----------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "dllama_host_valid")
        valid = ["127.0.0.1", "0.0.0.0", "192.168.31.10", "localhost", "::1"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if dllama_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "dllama_port_valid")
        valid = ["1", "18135", "65535", "00080"]
        invalid = ["0", "65536", "abc", "", "-1", "18a", " 18135"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if dllama_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env parsing + probe host ------------------------

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "dllama_env_value",
                "dllama_config_host",
                "dllama_config_port",
                "dllama_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "distributed-llama.env"
            config.write_text(config_content, encoding="utf-8")
            script = (
                helpers
                + f'\nDLLAMA_ENV_FILE="{config}"\n'
                + 'printf "host=%s\\n" "$(dllama_config_host)"\n'
                + 'printf "port=%s\\n" "$(dllama_config_port)"\n'
                + 'printf "probe=%s\\n" "$(dllama_probe_host "$(dllama_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_wildcard_lan_ipv6_and_malformed(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "DLLAMA_HOST=127.0.0.1\nDLLAMA_PORT=18135\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18135", "probe": "127.0.0.1"}
                )
                out = self._run_config_helpers(
                    source, "DLLAMA_HOST=0.0.0.0\nDLLAMA_PORT=18200\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "18200")
                out = self._run_config_helpers(
                    source, "DLLAMA_HOST=192.168.31.10\nDLLAMA_PORT=18201\n"
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_config_helpers(
                    source, "DLLAMA_HOST=::1\nDLLAMA_PORT=18202\n"
                )
                self.assertEqual(out["host"], "::1")
                self.assertEqual(out["probe"], "[::1]")
                for content in (
                    "DLLAMA_HOST=bad host\nDLLAMA_PORT=abc\n",
                    "DLLAMA_PORT=99999\n",
                    "DLLAMA_PORT=0\n",
                    "",
                ):
                    with self.subTest(content=content):
                        out = self._run_config_helpers(source, content)
                        self.assertEqual(out["host"], "127.0.0.1")
                        self.assertEqual(out["port"], "18135")

    # --- behavioral: health probe ------------------------------------

    def test_health_once_accepts_models_list_and_rejects_other_responses(self) -> None:
        fn = _extract_function(self.installer, "dllama_health_once")
        script = (
            fn
            + """
curl() {
  printf '\\n%s' "${FAKE_PROBE}"
}
body='{"data":[{"id":"dllama_model_qwen3_0.6b_q40.m","object":"model"}],"object":"list"}'
FAKE_PROBE="$body
200"
if dllama_health_once "http://127.0.0.1:18135/v1/models"; then echo OK200; else echo BAD200; fi
FAKE_PROBE="$body
503"
if dllama_health_once "http://127.0.0.1:18135/v1/models"; then echo BAD503; else echo OK503; fi
FAKE_PROBE='{"error":"not ready"}
200'
if dllama_health_once "http://127.0.0.1:18135/v1/models"; then echo BADBODY; else echo OKBODY; fi
"""
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("OK200", proc.stdout)
        self.assertIn("OK503", proc.stdout)
        self.assertIn("OKBODY", proc.stdout)
        self.assertNotIn("BAD", proc.stdout)

    # --- catalog metadata --------------------------------------------

    def test_catalog_metadata(self) -> None:
        meta = self.meta
        self.assertEqual(meta["slug"], "distributed-llama")
        self.assertEqual(meta["name"], "Distributed Llama")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18135)
        self.assertEqual(
            meta["config_path"], "/opt/distributed-llama/distributed-llama.env"
        )
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertTrue(meta["documentation"].startswith("https://"))
        self.assertTrue(meta["website"].startswith("https://"))
        self.assertEqual(
            meta["install_methods"][0]["script"], "ct/distributed-llama.sh"
        )
        resources = meta["install_methods"][0]["resources"]
        self.assertEqual(
            resources,
            {"cpu": 4, "ram": 4096, "hdd": 20, "os": "Debian", "version": "13"},
        )
        self.assertIn("0.17.1", meta["description"])
        self.assertIn("18135", meta["description"])
        self.assertIn("tap-pkg.func", meta["description"])
        notes = " ".join(note["text"] for note in meta["notes"])
        self.assertIn("qwen3_0.6b_q40", notes)
        self.assertIn("bb0720ff3930f04b06f825c3361800a940493bc3", notes)
        self.assertIn("no built-in authentication", notes)
        self.assertIn("plain HTTP", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("0.17.1", notes)
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("rollback", notes.lower())
        self.assertIn("MIT", notes)
        self.assertIn("AVX2", notes)
        self.assertIn("Vulkan", notes)
        self.assertIn("0600", notes)
        self.assertTrue(
            all(note["type"] in {"info", "warning"} for note in meta["notes"])
        )
        # All install-method resources agree with ct defaults.
        for key, var in (("cpu", "var_cpu"), ("ram", "var_ram"), ("hdd", "var_disk")):
            m = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.MULTILINE)
            self.assertIsNotNone(m, f"ct missing {var} default")
            self.assertEqual(int(m.group(1)), resources[key])


if __name__ == "__main__":
    unittest.main()
