#!/usr/bin/env python3
"""Regression tests for the Get_iPlayer LXC installer (issue #328).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install get-iplayer`` with a pin variable (default 3.37,
    the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * the bundled XS modules' ABI requirement (perl 5.44
    x86_64-linux-thread-multi) is provisioned by building the
    checksum-pinned upstream Perl 5.44.0 runtime outside the versioned
    keg, with ffmpeg and AtomicParsley installed from Debian,
  * the mode-0600 service env file is seeded once, preserved across
    reinstalls, and never overwritten; host/port/base-URL validation
    rejects malformed values,
  * install and update gate on a bounded HTTP 200 root probe and the
    update rolls back (once) when the probe fails after a swap, with
    the exact version pin documented,
  * metadata fields match the ct resources and honest limits.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "get-iplayer-install.sh"
CT = REPO_ROOT / "ct" / "get-iplayer.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "get-iplayer.json"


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


class GetIplayerInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port / base-URL validators ---------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "get_iplayer_host_valid")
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
            '  if get_iplayer_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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

    def test_port_validation_and_octal_guard(self) -> None:
        fn = _extract_function(self.installer, "get_iplayer_port_valid")
        valid = ["1", "18051", "65535"]
        invalid = ["0", "65536", "99999", "0100000", "018051", "abc", "", "1805 1"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if get_iplayer_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    def test_base_url_validation(self) -> None:
        fn = _extract_function(self.installer, "get_iplayer_base_url_valid")
        valid = [
            "",
            "https://get-iplayer.example.com",
            "https://get-iplayer.example.com/",
            "http://127.0.0.1:18051",
        ]
        invalid = [
            "get-iplayer.example.com",
            "ftp://get-iplayer.example.com/",
            "https://get-iplayer.example.com/path",
            "https://get-iplayer.example.com//",
            "https://bad host/",
        ]
        script = fn + (
            "\nwhile IFS= read -r u; do\n"
            '  if get_iplayer_base_url_valid "$u"; then echo "OK $u"; else echo "BAD $u"; fi\n'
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
        for url in valid:
            self.assertIn(f"OK {url}", lines)
        for url in invalid:
            self.assertIn(f"BAD {url}", lines)

    # --- behavioral: env parsing + probe (installer & ct) ------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "get_iplayer_env_value",
                "get_iplayer_env_host",
                "get_iplayer_env_port",
                "get_iplayer_probe_url",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "get-iplayer.env"
            env_file.write_text(env_content)
            if source is self.ct:
                fallback = 'GETIPLAYER_DEFAULT_HOST="127.0.0.1"\nGETIPLAYER_DEFAULT_PORT="18051"\n'
            else:
                fallback = 'GETIPLAYER_HOST="127.0.0.1"\nGETIPLAYER_PORT="18051"\n'
            script = (
                helpers
                + f'\nGETIPLAYER_ENV_FILE="{env_file}"\n'
                + fallback
                + 'printf "host=%s\\n" "$(get_iplayer_env_host)"\n'
                + 'printf "port=%s\\n" "$(get_iplayer_env_port)"\n'
                + 'printf "url=%s\\n" "$(get_iplayer_probe_url)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        content = "GETIPLAYER_HOST=127.0.0.1\nGETIPLAYER_PORT=18051\n"
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(source, content)
                self.assertEqual(
                    out,
                    {
                        "host": "127.0.0.1",
                        "port": "18051",
                        "url": "http://127.0.0.1:18051/",
                    },
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(
            self.installer, "GETIPLAYER_HOST=0.0.0.0\nGETIPLAYER_PORT=8080\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["url"], "http://127.0.0.1:8080/")
        out = self._run_env_helpers(
            self.installer, "GETIPLAYER_HOST=192.168.31.10\nGETIPLAYER_PORT=18051\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["url"], "192.168.31.10:18051/")
        out = self._run_env_helpers(
            self.ct, "GETIPLAYER_HOST=localhost\nGETIPLAYER_PORT=9\n"
        )
        self.assertEqual(out["url"], "http://127.0.0.1:9/")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "GETIPLAYER_PORT=abc\n",
            "GETIPLAYER_PORT=99999\n",
            "GETIPLAYER_PORT=0\n",
            "GETIPLAYER_PORT=018051\n",
            "GETIPLAYER_HOST=bad host\nGETIPLAYER_PORT=18051\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18051")
                if "bad host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_probe_uses_loopback_or_schemeless_url(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18051/"),
            ("0.0.0.0", "http://127.0.0.1:18051/"),
            ("192.168.31.10", "192.168.31.10:18051/"),
            ("localhost", "http://127.0.0.1:18051/"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${host}', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "get_iplayer_env_value",
                    "get_iplayer_env_host",
                    "get_iplayer_env_port",
                    "get_iplayer_probe_url",
                    "get_iplayer_wait_for_health",
                )
            )
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "get-iplayer.env"
                        env_file.write_text(
                            f"GETIPLAYER_HOST={host}\nGETIPLAYER_PORT=18051\n"
                        )
                        args_file = Path(tmp) / "curl_args"
                        if source is self.ct:
                            fallback = 'GETIPLAYER_DEFAULT_HOST="127.0.0.1"\nGETIPLAYER_DEFAULT_PORT="18051"\n'
                        else:
                            fallback = (
                                'GETIPLAYER_HOST="127.0.0.1"\nGETIPLAYER_PORT="18051"\n'
                            )
                        script = (
                            helpers
                            + f'\nGETIPLAYER_ENV_FILE="{env_file}"\n'
                            + fallback
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "get_iplayer_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("=http", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: env seeding / preservation ----------------------

    def _run_seed(
        self, env_file: Path, base_url: str = ""
    ) -> subprocess.CompletedProcess:
        helpers = _extract_function(self.installer, "get_iplayer_seed_env")
        script = (
            helpers
            + f'\nprepare_seed() {{ get_iplayer_seed_env "{env_file}" "127.0.0.1" "18051" "{base_url}"; }}\n'
            + "prepare_seed\n"
        )
        return self.run_bash(script)

    def test_seed_env_creates_mode600_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "get-iplayer" / "get-iplayer.env"
            result = self._run_seed(env_file)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text()
            self.assertIn("GETIPLAYER_HOST=127.0.0.1\n", content)
            self.assertIn("GETIPLAYER_PORT=18051\n", content)
            self.assertIn(
                "# GETIPLAYER_BASE_URL=https://get-iplayer.example.com/", content
            )
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_seed_env_writes_base_url_only_when_given(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "get-iplayer.env"
            result = self._run_seed(env_file, "https://tv.example.com/")
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text()
            self.assertIn("GETIPLAYER_BASE_URL=https://tv.example.com/\n", content)
            self.assertNotIn("# GETIPLAYER_BASE_URL", content)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_seed_env_preserves_existing_file_and_reasserts_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "get-iplayer.env"
            operator = (
                "GETIPLAYER_HOST=192.168.31.10\n"
                "GETIPLAYER_PORT=19051\n"
                "# operator custom setting\n"
            )
            env_file.write_text(operator)
            env_file.chmod(0o644)
            result = self._run_seed(env_file, "https://tv.example.com/")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(), operator)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    # --- behavioral: Perl runtime check ------------------------------

    def test_perl_runtime_check_requires_executable_and_matching_result(self) -> None:
        fn = _extract_function(self.installer, "get_iplayer_perl_runtime_ok")
        with tempfile.TemporaryDirectory() as tmp:
            ok_perl = Path(tmp) / "ok-perl"
            ok_perl.write_text("#!/usr/bin/env bash\nexit 0\n")
            ok_perl.chmod(0o755)
            bad_perl = Path(tmp) / "bad-perl"
            bad_perl.write_text("#!/usr/bin/env bash\nexit 1\n")
            bad_perl.chmod(0o755)
            script = (
                fn
                + f'\nif get_iplayer_perl_runtime_ok "{ok_perl}" 5.44.0 x86_64-linux-thread-multi; then echo OK; else echo BAD; fi\n'
                + f'if get_iplayer_perl_runtime_ok "{bad_perl}" 5.44.0 x86_64-linux-thread-multi; then echo OK; else echo BAD; fi\n'
                + f'if get_iplayer_perl_runtime_ok "{Path(tmp) / "missing"}" 5.44.0 x86_64-linux-thread-multi; then echo OK; else echo BAD; fi\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["OK", "BAD", "BAD"])

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_bind_overrides(self) -> None:
        self.assertIn('NSAPP="get-iplayer"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_get_iplayer_host=", self.ct)
        self.assertIn("export var_get_iplayer_port=", self.ct)
        self.assertIn("export var_get_iplayer_base_url=", self.ct)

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
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'GETIPLAYER_VERSION="${GETIPLAYER_VERSION:-3.37}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install get-iplayer "$GETIPLAYER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("get-iplayer-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=get-iplayer", self.installer)

    def test_perl_544_runtime_built_from_pinned_source(self) -> None:
        self.assertIn('GETIPLAYER_PERL_VERSION="5.44.0"', self.installer)
        self.assertIn(
            'GETIPLAYER_PERL_ARCH="x86_64-linux-thread-multi"', self.installer
        )
        self.assertIn(
            'GETIPLAYER_PERL_URL="https://www.cpan.org/src/5.0/perl-${GETIPLAYER_PERL_VERSION}.tar.gz"',
            self.installer,
        )
        match = re.search(
            r'^GETIPLAYER_PERL_SHA256="([0-9a-f]{64})"$', self.installer, re.M
        )
        self.assertIsNotNone(match, "pinned Perl tarball SHA-256 missing")
        self.assertEqual(
            match.group(1),
            "3b855066b92491cb40e86affb1ca57d1a388aa43e51b91c7806a32c2f65f96c3",
        )
        self.assertIn("./Configure -des -Dprefix=", self.installer)
        self.assertIn("-Dusethreads", self.installer)
        self.assertIn("sha256sum -c -", self.installer)
        self.assertIn(
            'GETIPLAYER_RUNTIME_ROOT="/opt/get-iplayer/runtime"', self.installer
        )
        self.assertIn(
            'GETIPLAYER_PERL_PREFIX="${GETIPLAYER_RUNTIME_ROOT}/perl-${GETIPLAYER_PERL_VERSION}"',
            self.installer,
        )
        self.assertIn("$Config{version} eq $ARGV[0]", self.installer)
        self.assertIn("$Config{archname} eq $ARGV[1]", self.installer)

    def test_debian_runtime_dependencies_installed(self) -> None:
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for dep in (
            "atomicparsley",
            "build-essential",
            "ca-certificates",
            "curl",
            "ffmpeg",
            "jq",
            "libcrypt-dev",
            "python3",
            "zstd",
        ):
            self.assertIn(dep, deps)

    def test_env_file_path_stable_and_seeded_once(self) -> None:
        self.assertIn(
            'GETIPLAYER_ENV_FILE="/opt/get-iplayer/get-iplayer.env"', self.installer
        )
        self.assertIn('GETIPLAYER_ENV_FILE="/opt/get-iplayer/get-iplayer.env"', self.ct)
        self.assertIn('chmod 600 "$GETIPLAYER_ENV_FILE"', self.installer)
        self.assertIn(
            "preserved; operator bind/base-URL settings not overwritten", self.installer
        )
        self.assertIn("get_iplayer_seed_env", self.installer)

    def test_wrappers_and_systemd_service_wiring(self) -> None:
        self.assertIn("for bin in get-iplayer get-iplayer-web; do", self.installer)
        self.assertIn('"/opt/get-iplayer/current/bin/${bin}"', self.installer)
        self.assertIn("export PATH=", self.installer)
        self.assertIn("EnvironmentFile=${GETIPLAYER_ENV_FILE}", self.installer)
        self.assertIn("Environment=HOME=${GETIPLAYER_VAR_DIR}", self.installer)
        self.assertIn(
            "ExecStart=/opt/get-iplayer/current/bin/get-iplayer-web", self.installer
        )
        self.assertIn("systemctl enable -q get-iplayer", self.installer)
        self.assertIn("${GETIPLAYER_VAR_DIR}/recordings", self.installer)

    def test_version_probe_and_health_probe_bounded(self) -> None:
        self.assertIn("get-iplayer -V", self.installer)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("get_iplayer_wait_for_health", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--max-time 5", text, name)

    # --- structural: update rollback / pin ----------------------------

    def test_ct_update_pins_version_and_uses_per_package_latest_base(self) -> None:
        self.assertIn("get-iplayer-latest", self.ct)
        self.assertIn('local version="3.37"', self.ct)
        self.assertIn(
            'tap_pkg_update get-iplayer "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("releases-shaped manifest", self.ct)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback get-iplayer", self.ct)
        self.assertIn("get_iplayer_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("get_iplayer_wait_for_health"), 3)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "get-iplayer")
        self.assertEqual(self.meta["name"], "Get_iPlayer")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18051)
        self.assertEqual(self.meta["config_path"], "/opt/get-iplayer/get-iplayer.env")
        self.assertIn(13, self.meta["categories"])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/get-iplayer.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("no authentication", notes.lower())
        self.assertIn("127.0.0.1:18051", notes)
        self.assertIn("GETIPLAYER_BASE_URL", notes)
        self.assertIn("--pvr", notes)
        self.assertIn("perl-5.44.0", notes)
        self.assertIn("3.37", notes)
        self.assertIn("GPL-3.0-or-later", notes)
        self.assertIn("geo-blocked", notes)


if __name__ == "__main__":
    unittest.main()
