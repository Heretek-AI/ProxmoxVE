#!/usr/bin/env python3
"""Regression tests for the Hickory DNS LXC installer (issue #617).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    after ``variables()`` so the slug matches the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install hickory-dns`` with the exact 0.26.4 pin (the
    per-package hickory-dns-latest release ships a releases-shaped
    manifest, so latest resolution fails closed) and the per-package
    release base, failing closed when the artifact is missing,
  * the editable config lives at the stable formula path
    ``etc/hickory-dns/named.toml`` under /opt/hickory-dns outside the
    tap keg, is seeded once from the packaged sample (or the builtin
    fallback), patches validated host/port values, is mode 0600, and
    never overwrites operator edits,
  * host validation accepts only dotted-quad IPv4 literals and port
    validation accepts 1-65535 only for at most five decimal digits; the
    config parser falls back to the tap formula loopback bind
    127.0.0.1:18053 when unset or malformed and preserves explicit
    loopback probe addresses such as 127.0.0.2,
  * install and update gate on a bounded UDP DNS probe and the update
    rolls back (with a fresh probe) when validation, restart, or the
    probe fails after a swap,
  * install and update gate on the host CPU AVX-512 features required by
    the published tap binary before activating it, fail closed naming the
    missing feature, and the completion message labels 127.0.0.1:18053 as
    the default endpoint,
  * update uses the pinned version with ``tap_pkg_update`` and only rolls
    back when the current symlink actually changed by this attempt
    (including all automatic rollback paths guarding an unchanged target),
  * catalog metadata matches the script defaults and records the
    loopback plain-DNS default and the releases-shaped manifest pin
    limitation.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "hickory-dns-install.sh"
CT = REPO_ROOT / "ct" / "hickory-dns.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "hickory-dns.json"


def _extract_function(text: str, name: str) -> str:
    """Return one shell function definition, counted by brace depth."""
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
    depth = 0
    for end in range(start, len(lines)):
        depth += lines[end].count("{") - lines[end].count("}")
        if depth == 0:
            return "\n".join(lines[start : end + 1])
    raise AssertionError(f"unterminated shell function: {name}")


class HickoryDnsInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        for tool in ("bash", "python3"):
            if shutil.which(tool) is None:
                raise unittest.SkipTest(f"requires {tool}")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    @staticmethod
    def run_bash(script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    # --- behavioral: host / port validators ---------------------------

    def _assert_classifier(
        self, script: str, expected_ok: list[str], expected_bad: list[str]
    ) -> None:
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(expected_ok + expected_bad) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        verdicts = proc.stdout.splitlines()
        for value in expected_ok:
            self.assertIn(f"OK {value}", verdicts)
        for value in expected_bad:
            self.assertIn(f"BAD {value}", verdicts)

    def test_host_validation_accepts_only_ipv4_literals(self) -> None:
        fn = _extract_function(self.installer, "hickory_dns_host_valid")
        script = fn + (
            "\nwhile IFS= read -r value; do\n"
            '  if hickory_dns_host_valid "$value"; then echo "OK $value"; else echo "BAD $value"; fi\n'
            "done\n"
        )
        self._assert_classifier(
            script,
            ["127.0.0.1", "127.0.0.2", "0.0.0.0", "192.168.31.10", "10.0.0.1"],
            [
                "10.0.0.256",
                "999.0.0.1",
                "127.0.0.1/32",
                "localhost",
                "example.com",
                "host name",
                "::1",
                "1.2.3",
                "1.2.3.4.5",
                "-1.2.3.4",
                "010.0.0.1",
                "",
            ],
        )

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "hickory_dns_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$1\" >&2; }\n"
            + fn
            + (
                "\nwhile IFS= read -r value; do\n"
                '  if hickory_dns_port_valid TEST_PORT "$value"; then echo "OK $value"; else echo "BAD $value"; fi\n'
                "done\n"
            )
        )
        self._assert_classifier(
            script,
            ["1", "53", "18053", "65535"],
            [
                "0",
                "65536",
                "99999",
                "655350",
                "999999",
                "18446744073709551669",
                "",
                "abc",
                "-1",
                "53.0",
                "018053",
            ],
        )

    # --- behavioral: config parsing + probe host (installer & ct) ----

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "hickory_dns_config_host",
                "hickory_dns_config_port",
                "hickory_dns_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "named.toml"
            config.write_text(config_content)
            script = (
                helpers
                + f'\nHICKORY_DNS_CONFIG_FILE="{config}"\n'
                + 'printf "host=%s\\n" "$(hickory_dns_config_host)"\n'
                + 'printf "port=%s\\n" "$(hickory_dns_config_port)"\n'
                + 'printf "probe=%s\\n" "$(hickory_dns_probe_host "$(hickory_dns_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        parsed = {}
        for entry in result.stdout.splitlines():
            key, _, value = entry.partition("=")
            parsed[key] = value
        return parsed

    def test_config_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    'listen_addrs_ipv4 = ["127.0.0.1"]\nlisten_port = 18053\n',
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18053", "probe": "127.0.0.1"},
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(
            self.installer,
            'listen_addrs_ipv4 = ["0.0.0.0"]\nlisten_port = 5353\n',
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "5353")
        out = self._run_config_helpers(
            self.installer,
            'listen_addrs_ipv4 = ["192.168.31.10"]\nlisten_port = 18053\n',
        )
        self.assertEqual(out["probe"], "192.168.31.10")
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    'listen_addrs_ipv4 = ["127.0.0.2"]\nlisten_port = 18053\n',
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.2", "port": "18053", "probe": "127.0.0.2"},
                )

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "listen_port = abc\n",
            "listen_port = 99999\n",
            "listen_port = 655350\n",
            "listen_port = 18446744073709551669\n",
            "listen_port = 0\n",
            'listen_addrs_ipv4 = ["not a host"]\nlisten_port = 18053\n',
            'listen_addrs_ipv4 = ["::1"]\nlisten_port = 18053\n',
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18053")
                if "not a host" in content or "::1" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_ct_and_install_share_probe_contract(self) -> None:
        for fn in (
            "hickory_dns_config_host",
            "hickory_dns_config_port",
            "hickory_dns_probe_host",
            "hickory_dns_require_cpu",
            "hickory_dns_dns_once",
            "hickory_dns_wait_for_dns",
        ):
            with self.subTest(fn=fn):
                self.assertEqual(
                    _extract_function(self.installer, fn),
                    _extract_function(self.ct, fn),
                )

    # --- behavioral: DNS liveness probe -------------------------------

    def _udp_probe_server(
        self, reply_id: bytes | None
    ) -> tuple[socket.socket, int, threading.Thread, dict]:
        server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        server.bind(("127.0.0.1", 0))
        server.settimeout(5)
        port = server.getsockname()[1]
        state: dict = {"query": b""}

        def serve() -> None:
            try:
                data, addr = server.recvfrom(512)
            except OSError:
                return
            state["query"] = data
            response_id = data[:2] if reply_id is None else reply_id
            flags_and_counts = struct.pack("!HHHHH", 0x8180, 1, 0, 0, 0)
            # Header (12 bytes) + echoed question when the query has one.
            server.sendto(response_id + flags_and_counts + data[12:], addr)

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        return server, port, thread, state

    def test_dns_probe_accepts_well_formed_reply(self) -> None:
        fn = _extract_function(self.installer, "hickory_dns_dns_once")
        server, port, thread, state = self._udp_probe_server(None)
        try:
            proc = self.run_bash(fn + f"\nhickory_dns_dns_once 127.0.0.1 {port}\n")
            thread.join(timeout=5)
        finally:
            server.close()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(state["query"][:2], b"\x48\x44")
        self.assertEqual(len(state["query"]), 17)

    def test_dns_probe_rejects_mismatched_transaction_id(self) -> None:
        fn = _extract_function(self.installer, "hickory_dns_dns_once")
        server, port, thread, _state = self._udp_probe_server(b"\x00\x00")
        try:
            proc = self.run_bash(fn + f"\nhickory_dns_dns_once 127.0.0.1 {port}\n")
            thread.join(timeout=5)
        finally:
            server.close()
        self.assertEqual(proc.returncode, 1, proc.stderr)

    def test_wait_for_dns_probes_configured_host(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "hickory_dns_config_host",
                    "hickory_dns_config_port",
                    "hickory_dns_probe_host",
                    "hickory_dns_wait_for_dns",
                )
            )
            for bind, expected in (
                ("127.0.0.1", "127.0.0.1:18053"),
                ("127.0.0.2", "127.0.0.2:18053"),
                ("0.0.0.0", "127.0.0.1:18053"),
                ("192.168.31.10", "192.168.31.10:18053"),
            ):
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        config = Path(tmp) / "named.toml"
                        config.write_text(
                            f'listen_addrs_ipv4 = ["{bind}"]\nlisten_port = 18053\n'
                        )
                        calls = Path(tmp) / "calls"
                        script = (
                            helpers
                            + f'\nHICKORY_DNS_CONFIG_FILE="{config}"\n'
                            + f'calls="{calls}"\n'
                            + "sleep() { :; }\n"
                            + 'hickory_dns_dns_once() { printf "%s:%s\\n" "$1" "$2" >> "$calls"; return 0; }\n'
                            + "hickory_dns_wait_for_dns\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(calls.read_text().splitlines(), [expected])

    # --- behavioral: config seeding -----------------------------------

    _SAMPLE = """listen_addrs_ipv4 = ["127.0.0.1"]
listen_port = 18053

[[zones]]
zone = "."
zone_type = "External"

[zones.stores]
type = "forward"

[[zones.stores.name_servers]]
ip = "8.8.8.8"
connections = [
    { protocol = { type = "udp" } },
    { protocol = { type = "tcp" } },
]

[zones.stores.options]
timeout = 5
"""

    def _run_seed(
        self, sample_content: str | None, existing_content: str | None = None
    ) -> tuple[str, int, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "hickory_dns_config_host",
                "hickory_dns_config_port",
                "hickory_dns_patch_config",
                "hickory_dns_seed_config",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "etc" / "hickory-dns" / "named.toml"
            var_dir = Path(tmp) / "var" / "hickory-dns"
            if existing_content is not None:
                config.parent.mkdir(parents=True)
                config.write_text(existing_content)
                var_dir.mkdir(parents=True)
                var_dir.chmod(0o700)
            sample_arg = "()"
            if sample_content is not None:
                sample = Path(tmp) / "sample.toml"
                sample.write_text(sample_content)
                sample_arg = f'("{sample}")'
            script = (
                "msg_error() { printf 'ERR %s\\n' \"$1\" >&2; }\n"
                + helpers
                + f'\nHICKORY_DNS_CONFIG_FILE="{config}"\n'
                + f'HICKORY_DNS_VAR_DIR="{var_dir}"\n'
                + f"HICKORY_DNS_SAMPLE_CONFIGS={sample_arg}\n"
                + 'HICKORY_DNS_HOST="127.0.0.1"\n'
                + 'HICKORY_DNS_PORT="18053"\n'
                + "hickory_dns_seed_config\n"
                + 'cat "$HICKORY_DNS_CONFIG_FILE"\n'
                + 'stat -c %a "$HICKORY_DNS_CONFIG_FILE"\n'
                + 'stat -c %a "$HICKORY_DNS_VAR_DIR"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            dir_mode = int(lines[-1], 8)
            file_mode = int(lines[-2], 8)
            return "\n".join(lines[:-2]), file_mode, dir_mode

    def test_seed_from_sample_patches_listener_and_mode(self) -> None:
        content, file_mode, dir_mode = self._run_seed(self._SAMPLE)
        self.assertIn('listen_addrs_ipv4 = ["127.0.0.1"]', content)
        self.assertIn("listen_port = 18053", content)
        self.assertIn('type = "udp"', content)
        self.assertIn('type = "tcp"', content)
        self.assertIn('ip = "8.8.8.8"', content)
        self.assertEqual(file_mode, 0o600)
        self.assertEqual(dir_mode, 0o700)

    def test_seed_without_sample_uses_builtin_template(self) -> None:
        content, file_mode, _dir_mode = self._run_seed(None)
        self.assertIn('listen_addrs_ipv4 = ["127.0.0.1"]', content)
        self.assertIn("listen_port = 18053", content)
        self.assertIn('zone = "."', content)
        self.assertIn('type = "forward"', content)
        self.assertIn('type = "udp"', content)
        self.assertIn('type = "tcp"', content)
        self.assertEqual(file_mode, 0o600)

    def test_seed_honours_wildcard_bind(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "hickory_dns_config_host",
                "hickory_dns_config_port",
                "hickory_dns_patch_config",
                "hickory_dns_seed_config",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "named.toml"
            sample = Path(tmp) / "sample.toml"
            sample.write_text(self._SAMPLE)
            script = (
                helpers
                + f'\nHICKORY_DNS_CONFIG_FILE="{config}"\n'
                + f'HICKORY_DNS_VAR_DIR="{tmp}/var"\n'
                + f'HICKORY_DNS_SAMPLE_CONFIGS=("{sample}")\n'
                + 'HICKORY_DNS_HOST="0.0.0.0"\n'
                + 'HICKORY_DNS_PORT="5353"\n'
                + "hickory_dns_seed_config\n"
                + 'cat "$HICKORY_DNS_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('listen_addrs_ipv4 = ["0.0.0.0"]', result.stdout)
        self.assertIn("listen_port = 5353", result.stdout)

    def test_seed_preserves_existing_operator_config(self) -> None:
        existing = (
            'listen_addrs_ipv4 = ["192.168.31.10"]\nlisten_port = 5353\n# custom\n'
        )
        content, _file_mode, _dir_mode = self._run_seed(self._SAMPLE, existing)
        self.assertEqual(content, existing.rstrip("\n"))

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
        self.assertIn('APP="Hickory DNS"', self.ct)
        self.assertIn('NSAPP="hickory-dns"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_hickory_dns_host=", self.ct)
        self.assertIn("export var_hickory_dns_port=", self.ct)
        # NSAPP pin must follow variables().
        self.assertLess(
            self.ct.index("variables\n"), self.ct.index('NSAPP="hickory-dns"')
        )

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
        for label, payload in (("ct", self.ct), ("install", self.installer)):
            for banned in ("agent:ready", "figlet", "toilet"):
                self.assertNotIn(banned, payload, f"{label}: {banned}")

    def test_no_machine_local_paths(self) -> None:
        home_path = re.compile(r"/(?:home|Users)/[^/\s\"']+/")
        self.assertIsNotNone(home_path.search("/home/example/file"))
        payloads = {
            "ct": self.ct,
            "install": self.installer,
            "meta": META.read_text(encoding="utf-8"),
        }
        for label, payload in payloads.items():
            self.assertNotIn("file:///", payload, f"{label}: file:///")
            self.assertIsNone(home_path.search(payload), f"{label}: home path")

    def test_cpu_gate_accepts_full_features_and_names_missing(self) -> None:
        fn = _extract_function(self.installer, "hickory_dns_require_cpu")
        features = [
            "avx512f",
            "avx512bw",
            "avx512cd",
            "avx512dq",
            "avx512vl",
            "avx512vbmi",
            "avx512vbmi2",
            "avx512vpopcntdq",
            "gfni",
        ]
        with tempfile.TemporaryDirectory() as tmp:
            full = Path(tmp) / "cpuinfo-full"
            full.write_text("flags\t: " + " ".join(features) + "\n")
            missing = Path(tmp) / "cpuinfo-missing"
            missing.write_text(
                "flags\t: " + " ".join(f for f in features if f != "avx512vbmi2") + "\n"
            )
            prefix = "msg_error() { printf 'ERR %s\\n' \"$1\" >&2; }\n" + fn
            ok = self.run_bash(prefix + f'\nhickory_dns_require_cpu "{full}" x86_64\n')
            self.assertEqual(ok.returncode, 0, ok.stderr)
            bad = self.run_bash(
                prefix + f'\nhickory_dns_require_cpu "{missing}" x86_64\n'
            )
            self.assertEqual(bad.returncode, 1, bad.stderr)
            self.assertIn("lacks required feature 'avx512vbmi2'", bad.stderr)
            arch = self.run_bash(
                prefix + f'\nhickory_dns_require_cpu "{full}" aarch64\n'
            )
            self.assertEqual(arch.returncode, 1, arch.stderr)
            self.assertIn("Unsupported CPU architecture 'aarch64'", arch.stderr)

    def test_cpu_gate_precedes_activation_and_version_probe_fails_closed(self) -> None:
        for label, payload in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("if ! hickory_dns_require_cpu; then", payload, label)
            self.assertIn(
                "failed its --version execution probe on this host", payload, label
            )
        install_gate = self.installer.index("if ! hickory_dns_require_cpu; then")
        self.assertLess(
            install_gate,
            self.installer.index(
                'tap_pkg_install hickory-dns "$HICKORY_DNS_VERSION" "$TAP_ARCH"'
            ),
        )
        update_start = self.ct.index("function update_script() {")
        ct_gate = self.ct.index("if ! hickory_dns_require_cpu; then", update_start)
        self.assertLess(
            ct_gate,
            self.ct.index('tap_pkg_update hickory-dns "$version"', update_start),
        )

    def test_ct_completion_labels_endpoint_as_default(self) -> None:
        endpoint_lines = [
            line
            for line in self.ct.splitlines()
            if "${GATEWAY}" in line and "127.0.0.1:18053" in line
        ]
        self.assertTrue(endpoint_lines)
        for line in endpoint_lines:
            self.assertIn("Default endpoint:", line)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_exact_pin_and_release_base(self) -> None:
        self.assertIn(
            'HICKORY_DNS_VERSION="${HICKORY_DNS_VERSION:-0.26.4}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install hickory-dns "$HICKORY_DNS_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("hickory-dns-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("failed (nothing was activated)", self.installer)
        self.assertIn("package=hickory-dns", self.installer)
        self.assertIn("must be published", self.installer)
        # "latest" is refused because the manifest is releases-shaped.
        self.assertIn('"$HICKORY_DNS_VERSION" == "latest"', self.installer)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("releases-shaped", self.ct)

    def test_ct_update_uses_per_package_base_and_pin(self) -> None:
        self.assertIn("hickory-dns-latest", self.ct)
        self.assertIn('local version="0.26.4"', self.ct)
        self.assertIn(
            'tap_pkg_update hickory-dns "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertNotIn("tap_pkg_update hickory-dns latest", self.ct)

    def test_config_path_stable_outside_keg_and_mode600(self) -> None:
        self.assertIn(
            'HICKORY_DNS_CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"',
            self.installer,
        )
        self.assertIn(
            'HICKORY_DNS_CONFIG_FILE="/opt/hickory-dns/etc/hickory-dns/named.toml"',
            self.ct,
        )
        self.assertIn(
            "/opt/hickory-dns/current/share/hickory-dns/named.toml", self.installer
        )
        self.assertIn(
            "/opt/hickory-dns/current/etc/hickory-dns/named.toml", self.installer
        )
        self.assertIn('chmod 600 "$HICKORY_DNS_CONFIG_FILE"', self.installer)
        self.assertIn("Existing ${HICKORY_DNS_CONFIG_FILE} preserved", self.installer)
        self.assertIn("operator config not overwritten", self.installer)
        self.assertIn("Never overwrite an existing file", self.installer)

    def test_service_wiring_matches_formula_args(self) -> None:
        self.assertIn(
            "ExecStart=/usr/local/bin/hickory-dns -c ${HICKORY_DNS_CONFIG_FILE} -z ${HICKORY_DNS_VAR_DIR}",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/hickory-dns/current/bin/hickory-dns /usr/local/bin/hickory-dns",
            self.installer,
        )
        self.assertIn("systemctl enable -q hickory-dns", self.installer)
        self.assertIn("WorkingDirectory=${HICKORY_DNS_VAR_DIR}", self.installer)
        self.assertIn(
            '--validate -c "$HICKORY_DNS_CONFIG_FILE" -z "$HICKORY_DNS_VAR_DIR"',
            self.installer,
        )

    def test_no_bundled_upstream_binary_claim(self) -> None:
        # The installer consumes the tap package only; it never runs cargo
        # or downloads an upstream binary.
        self.assertNotIn("cargo install", self.installer)
        self.assertNotIn("cargo install", self.ct)
        self.assertIn("upstream publishes no binary release assets", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_dns_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("hickory_dns_wait_for_dns", text, name)
            self.assertIn("hickory_dns_dns_once", text, name)
            self.assertIn("sock.settimeout(8)", text, name)
            self.assertNotIn("http://", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback hickory-dns", self.ct)
        self.assertIn("hickory_dns_rollback_and_probe", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("hickory_dns_wait_for_dns"), 3)
        calls = [
            line.strip()
            for line in self.ct.splitlines()
            if line.strip().startswith("hickory_dns_rollback_and_probe ")
        ]
        self.assertGreaterEqual(len(calls), 4)
        for call in calls:
            self.assertIn('"$current_before"', call)

    def test_rollback_skips_unchanged_target_and_restores_changed(self) -> None:
        fn = _extract_function(self.ct, "hickory_dns_rollback_and_probe")
        harness = (
            'APP="Hickory DNS"\n'
            "msg_error() { printf 'ERR %s\\n' \"$1\" >&2; }\n"
            "readlink() { printf '%s\\n' \"$FAKE_CURRENT\"; }\n"
            "tap_pkg_rollback() { printf 'ROLLBACK %s\\n' \"$1\"; return 0; }\n"
            "ln() { printf 'LN %s\\n' \"$*\"; }\n"
            "systemctl() { printf 'SYSTEMCTL %s\\n' \"$*\"; }\n"
            "hickory_dns_wait_for_dns() { return 0; }\n"
            + fn
            + '\nhickory_dns_rollback_and_probe "$BEFORE"\n'
        )
        unchanged = self.run_bash(
            "BEFORE=versions/0.26.4-linux-x86_64\n"
            "FAKE_CURRENT=versions/0.26.4-linux-x86_64\n" + harness
        )
        self.assertEqual(unchanged.returncode, 0, unchanged.stderr)
        self.assertNotIn("ROLLBACK", unchanged.stdout)
        self.assertNotIn("LN", unchanged.stdout)
        self.assertNotIn("SYSTEMCTL", unchanged.stdout)
        self.assertIn("nothing to roll back", unchanged.stderr)
        changed = self.run_bash(
            "BEFORE=versions/0.25.0-linux-x86_64\n"
            "FAKE_CURRENT=versions/0.26.4-linux-x86_64\n" + harness
        )
        self.assertEqual(changed.returncode, 0, changed.stderr)
        self.assertIn("ROLLBACK hickory-dns", changed.stdout)
        self.assertIn("LN -sf", changed.stdout)
        self.assertIn("SYSTEMCTL restart hickory-dns", changed.stdout)
        self.assertIn("Rolled back", changed.stderr)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "hickory-dns")
        self.assertEqual(self.meta["name"], "Hickory DNS")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18053)
        self.assertEqual(
            self.meta["config_path"], "/opt/hickory-dns/etc/hickory-dns/named.toml"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/hickory-dns.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 512)
        self.assertEqual(resources["hdd"], 4)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertEqual(self.meta["categories"], [5])
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("loopback 127.0.0.1:18053", notes)
        self.assertIn("UDP and TCP", notes)
        self.assertIn("0.0.0.0:53", notes)
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("0.26.4", notes)
        self.assertIn("/opt/hickory-dns/etc/hickory-dns/named.toml", notes)
        self.assertIn("no upstream binary release assets exist", notes)
        self.assertIn("systemctl restart hickory-dns", notes)
        self.assertIn("CPU requirement", notes)
        self.assertIn("AVX-512", notes)


if __name__ == "__main__":
    unittest.main()
