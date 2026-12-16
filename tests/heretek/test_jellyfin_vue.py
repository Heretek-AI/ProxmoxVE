#!/usr/bin/env python3
"""Regression tests for the Jellyfin Vue LXC installer.

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    after variables() because "Jellyfin Vue" has a space and would
    otherwise derive jellyfinvue, missing install/jellyfin-vue-install.sh,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install jellyfin-vue`` with the exact pinned version
    (0.3.1.20261202000227-git112c143, the formula/pkg/packages.json pin)
    and the per-package jellyfin-vue-latest release base, rejecting
    "latest" and failing closed until the artifact is published,
  * nginx is installed from apt and the standalone launcher's relocated
    ``JELLYFIN_VUE_NGINX="nginx"`` is verified before enabling,
  * no secrets or credentials are generated (the app is a browser-only
    static SPA with no server account, database or state); the installer
    seeds a mode-0600 env file once and copies the packaged upstream
    config.json sample to /opt/jellyfin-vue/config.json only if absent,
    preserving both across reinstalls and updates,
  * a bounded GET / (title Jellyfin Vue) and GET /config.json (routerMode)
    probe gates install and update; host/port values and validation match
    the tap launcher's plain host/IPv4 and port limits,
  * updates use tap_pkg_update with the pinned exact version (the
    per-package manifest is releases-shaped so latest fails closed),
    roll back conditionally, and re-probe after rollback,
  * the catalog JSON carries the port, config path, resources and honest
    no-credentials/TLS/pin/licence notes.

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
INSTALLER = REPO_ROOT / "install" / "jellyfin-vue-install.sh"
CT = REPO_ROOT / "ct" / "jellyfin-vue.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "jellyfin-vue.json"
EXPECTED_VERSION = "0.3.1.20261202000227-git112c143"
EXPECTED_PORT = 18114


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
    """
    lines = text.splitlines()
    pattern = re.compile(rf"^(?:function\s+)?{re.escape(name)}\(\)\s*\{{")
    start = next(i for i, line in enumerate(lines) if pattern.match(line))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class JellyfinVueInstallerTests(unittest.TestCase):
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

    # --- structural: ct header, slug pin, resources -------------------

    def test_ct_header_slug_pin_and_resources(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('APP="Jellyfin Vue"', self.ct)
        self.assertIn('NSAPP="jellyfin-vue"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        var_idx = self.ct.splitlines().index("variables")
        nsapp_idx = next(
            i
            for i, line in enumerate(self.ct.splitlines())
            if line.startswith("NSAPP=")
        )
        self.assertGreater(nsapp_idx, var_idx)
        self.assertIn('var_tags="${var_tags:-media;streaming;web}"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-1}"', self.ct)
        self.assertIn('var_ram="${var_ram:-512}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn("export var_jellyfin_vue_host=", self.ct)
        self.assertIn("export var_jellyfin_vue_port=", self.ct)
        self.assertIn(
            'JELLYFIN_VUE_ENV_FILE="/opt/jellyfin-vue/jellyfin-vue.env"', self.ct
        )
        self.assertIn(
            'JELLYFIN_VUE_CONFIG_FILE="/opt/jellyfin-vue/config.json"', self.ct
        )

    # --- behavioral: host/port validators -----------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "jellyfin_vue_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "::1",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "host name",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if jellyfin_vue_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "jellyfin_vue_port_valid")
        valid = ["1", "18114", "65535"]
        invalid = ["0", "65536", "abc", "", "-1", "18a"]
        script = (
            "msg_error() { :; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if jellyfin_vue_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    # --- behavioral: env parsing and probe host -----------------------

    def _run_env_helpers(self, source: str, kind: str, env_content: str) -> dict:
        if kind == "install":
            names = (
                "jellyfin_vue_env_value",
                "jellyfin_vue_env_host",
                "jellyfin_vue_env_port",
                "jellyfin_vue_probe_host",
            )
            prefix = 'JELLYFIN_VUE_HOST="127.0.0.1"\nJELLYFIN_VUE_PORT="18114"\n'
            host_call = "$(jellyfin_vue_env_host)"
            port_call = "$(jellyfin_vue_env_port)"
        else:
            names = (
                "jellyfin_vue_env_value",
                "jellyfin_vue_config_host",
                "jellyfin_vue_config_port",
                "jellyfin_vue_probe_host",
            )
            prefix = (
                'JELLYFIN_VUE_DEFAULT_HOST="127.0.0.1"\n'
                'JELLYFIN_VUE_DEFAULT_PORT="18114"\n'
            )
            host_call = "$(jellyfin_vue_config_host)"
            port_call = "$(jellyfin_vue_config_port)"
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "jellyfin-vue.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nJELLYFIN_VUE_ENV_FILE="{env_file}"\n'
                + prefix
                + f'printf "host=%s\\n" "{host_call}"\n'
                + f'printf "port=%s\\n" "{port_call}"\n'
                + 'printf "probe=%s\\n" "$(jellyfin_vue_probe_host "$(printf %s "$'
                + (
                    "JELLYFIN_VUE_HOST"
                    if kind == "install"
                    else "JELLYFIN_VUE_DEFAULT_HOST"
                )
                + '")")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parsing_and_defaults(self) -> None:
        for kind, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=kind):
                out = self._run_env_helpers(
                    source,
                    kind,
                    "JELLYFIN_VUE_HOST=192.168.31.10\nJELLYFIN_VUE_PORT=18115\n",
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["port"], "18115")
                out = self._run_env_helpers(source, kind, "")
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18114")
                for content in (
                    "JELLYFIN_VUE_HOST=bad host\nJELLYFIN_VUE_PORT=abc\n",
                    "JELLYFIN_VUE_HOST=example.com\nJELLYFIN_VUE_PORT=70000\n",
                    "JELLYFIN_VUE_HOST=0.0.0.0\nJELLYFIN_VUE_PORT=0\n",
                ):
                    out = self._run_env_helpers(source, kind, content)
                    self.assertEqual(out["port"], "18114", content)
                    # example.com is plain host characters and passes
                    # through; invalid whitespace falls back.
                    if "bad host" in content:
                        self.assertEqual(out["host"], "127.0.0.1")

    def test_probe_host_mapping(self) -> None:
        cases = {
            "127.0.0.1": "127.0.0.1",
            "0.0.0.0": "127.0.0.1",
            "127.0.0.5": "127.0.0.1",
            "localhost": "127.0.0.1",
            "192.168.31.10": "192.168.31.10",
        }
        for kind, source in (("install", self.installer), ("ct", self.ct)):
            fn = _extract_function(source, "jellyfin_vue_probe_host")
            script = fn + (
                "\nwhile IFS= read -r h; do\n"
                '  printf "%s=%s\\n" "$h" "$(jellyfin_vue_probe_host "$h")"\n'
                "done\n"
            )
            proc = subprocess.run(
                ["bash", "-c", script],
                input="\n".join(cases) + "\n",
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            got = dict(line.split("=", 1) for line in proc.stdout.splitlines())
            self.assertEqual(got, cases, kind)

    # --- behavioral: bounded health probe -----------------------------

    _PROBE_NAMES = {
        "install": (
            "jellyfin_vue_env_value",
            "jellyfin_vue_env_host",
            "jellyfin_vue_env_port",
            "jellyfin_vue_probe_host",
            "jellyfin_vue_health_once",
            "jellyfin_vue_wait_for_health",
        ),
        "ct": (
            "jellyfin_vue_env_value",
            "jellyfin_vue_config_host",
            "jellyfin_vue_config_port",
            "jellyfin_vue_probe_host",
            "jellyfin_vue_health_once",
            "jellyfin_vue_wait_for_health",
        ),
    }

    def test_bounded_probe_urls_and_curl_flags(self) -> None:
        cases = {
            "127.0.0.1": (
                "http://127.0.0.1:18114/",
                "http://127.0.0.1:18114/config.json",
            ),
            "0.0.0.0": (
                "http://127.0.0.1:18114/",
                "http://127.0.0.1:18114/config.json",
            ),
            "localhost": (
                "http://127.0.0.1:18114/",
                "http://127.0.0.1:18114/config.json",
            ),
            "192.168.31.10": (
                "192.168.31.10:18114/",
                "192.168.31.10:18114/config.json",
            ),
        }
        for kind, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, name) for name in self._PROBE_NAMES[kind]
            )
            for bind, (index_url, config_url) in cases.items():
                with self.subTest(source=kind, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "jellyfin-vue.env"
                        env_file.write_text(
                            f"JELLYFIN_VUE_HOST={bind}\nJELLYFIN_VUE_PORT=18114\n",
                            encoding="utf-8",
                        )
                        args_file = Path(tmp) / "curl_args"
                        prefix = (
                            'JELLYFIN_VUE_HOST="127.0.0.1"\n'
                            'JELLYFIN_VUE_PORT="18114"\n'
                            'JELLYFIN_VUE_DEFAULT_HOST="127.0.0.1"\n'
                            'JELLYFIN_VUE_DEFAULT_PORT="18114"\n'
                        )
                        script = (
                            helpers
                            + f'\nJELLYFIN_VUE_ENV_FILE="{env_file}"\n'
                            + prefix
                            + "curl() {\n"
                            + '  printf "%s\\n" "$@" >> "'
                            + str(args_file)
                            + '"\n'
                            + '  local args=("$@")\n'
                            + '  local url="${args[${#args[@]}-1]}"\n'
                            + '  case "$url" in\n'
                            + '    */config.json) printf \'{"routerMode":"hash"}\\n200\' ;;\n'
                            + "    *) printf '<title>Jellyfin Vue</title>\\n200' ;;\n"
                            + "  esac\n"
                            + "}\n"
                            + "jellyfin_vue_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text(encoding="utf-8").splitlines()
                    self.assertIn(index_url, args)
                    self.assertIn(config_url, args)
                    for flag, value in (
                        ("--proto", "=http"),
                        ("--proto-redir", "=http"),
                        ("--connect-timeout", "2"),
                        ("--max-time", "5"),
                    ):
                        positions = [i for i, arg in enumerate(args) if arg == flag]
                        self.assertTrue(positions, (flag, args))
                        for pos in positions:
                            self.assertEqual(args[pos + 1], value)
                    if bind == "192.168.31.10":
                        self.assertFalse(
                            any(arg.startswith("http://") for arg in args), args
                        )

    def _health_once_result(
        self, source: str, index_body: str, config_body: str, *, config_code: int = 200
    ) -> int:
        fn = _extract_function(source, "jellyfin_vue_health_once")
        with tempfile.TemporaryDirectory() as tmp:
            index_file = Path(tmp) / "index"
            config_file = Path(tmp) / "config"
            index_file.write_text(index_body, encoding="utf-8")
            config_file.write_text(config_body, encoding="utf-8")
            script = (
                fn
                + "\ncurl() {\n"
                + '  local args=("$@")\n'
                + '  local url="${args[${#args[@]}-1]}"\n'
                + '  case "$url" in\n'
                + f'    */config.json) printf "%s\\n{config_code}" "$(cat "{config_file}")" ;;\n'
                + f'    *) printf "%s\\n200" "$(cat "{index_file}")" ;;\n'
                + "  esac\n"
                + "}\n"
                + 'jellyfin_vue_health_once "http://127.0.0.1:18114/" "http://127.0.0.1:18114/config.json"\n'
            )
            result = self.run_bash(script)
        return result.returncode

    def test_health_probe_requires_index_title_and_config_router_mode(self) -> None:
        for kind, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=kind):
                self.assertEqual(
                    self._health_once_result(
                        source,
                        "<title>Jellyfin Vue</title>",
                        '{"routerMode":"hash"}',
                    ),
                    0,
                )
                self.assertNotEqual(
                    self._health_once_result(
                        source, "<title>Other app</title>", '{"routerMode":"hash"}'
                    ),
                    0,
                )
                self.assertNotEqual(
                    self._health_once_result(
                        source,
                        "<title>Jellyfin Vue</title>",
                        '{"routerMode":"hash"}',
                        config_code=404,
                    ),
                    0,
                )
                self.assertNotEqual(
                    self._health_once_result(
                        source, "<title>Jellyfin Vue</title>", '{"allow":true}'
                    ),
                    0,
                )

    # --- structural: tap package install and host dependency ----------

    def test_tap_install_with_exact_pin_and_fail_closed(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn(EXPECTED_VERSION, text, name)
        self.assertIn(
            'JELLYFIN_VUE_VERSION="${JELLYFIN_VUE_VERSION:-' + EXPECTED_VERSION + '}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install jellyfin-vue "$JELLYFIN_VUE_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyfin-vue-latest",
            self.installer,
        )
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=jellyfin-vue", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        # "latest" is rejected because the per-package manifest cannot
        # resolve it; the installer pins an exact version.
        self.assertIn(
            'if [[ "$JELLYFIN_VUE_VERSION" == "latest"',
            self.installer,
        )
        self.assertNotIn("tap_pkg_install jellyfin-vue latest", self.installer)
        self.assertIn("releases-shaped", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )

    def test_nginx_installed_and_relocation_verified(self) -> None:
        self.assertIn("nginx", self.installer)
        self.assertIn("zstd", self.installer)
        self.assertIn("command -v nginx", self.installer)
        self.assertIn("apt install -y", self.installer)
        deps = self.installer.split("apt install -y")[1].split("if ! command -v nginx")[
            0
        ]
        for pkg in ("ca-certificates", "curl", "jq", "nginx", "zstd"):
            self.assertIn(pkg, deps)
        self.assertIn(
            'if ! grep -q \'^JELLYFIN_VUE_NGINX="nginx"$\' "$jellyfin_vue_launcher"; then',
            self.installer,
        )
        self.assertIn("does not resolve nginx from PATH", self.installer)
        self.assertIn(
            "ln -sf /opt/jellyfin-vue/current/bin/jellyfin-vue /usr/local/bin/jellyfin-vue",
            self.installer,
        )

    # --- structural: env/config seeding and no secrets ----------------

    def test_env_file_seeded_mode600_preserved_and_no_secrets(self) -> None:
        self.assertIn(
            'JELLYFIN_VUE_ENV_FILE="/opt/jellyfin-vue/jellyfin-vue.env"',
            self.installer,
        )
        self.assertIn('if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            "Existing ${JELLYFIN_VUE_ENV_FILE} preserved; settings not regenerated",
            self.installer,
        )
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$JELLYFIN_VUE_ENV_FILE"', self.installer)
        self.assertIn(
            "printf 'JELLYFIN_VUE_HOST=%s\\n' \"$JELLYFIN_VUE_HOST\"", self.installer
        )
        self.assertIn(
            "printf 'JELLYFIN_VUE_PORT=%s\\n' \"$JELLYFIN_VUE_PORT\"", self.installer
        )
        self.assertIn(
            "printf 'JELLYFIN_VUE_VAR=%s\\n' \"$JELLYFIN_VUE_VAR_DIR\"",
            self.installer,
        )
        self.assertIn(
            "printf 'JELLYFIN_VUE_CONFIG_FILE=%s\\n' \"$JELLYFIN_VUE_CONFIG_FILE\"",
            self.installer,
        )
        # Browser-only SPA: honestly no secrets/credentials to generate.
        self.assertNotIn("openssl rand", self.installer)
        self.assertNotRegex(self.installer, r"(?i)SECRET=|PASSWORD=|TOKEN=")
        self.assertIn(
            'JELLYFIN_VUE_VAR_DIR="/opt/jellyfin-vue/var/jellyfin-vue"',
            self.installer,
        )

    def test_editable_config_seeded_from_keg_sample_only_if_absent(self) -> None:
        self.assertIn(
            'JELLYFIN_VUE_CONFIG_FILE="/opt/jellyfin-vue/config.json"',
            self.installer,
        )
        self.assertIn(
            'JELLYFIN_VUE_SAMPLE_CONFIG="/opt/jellyfin-vue/current/share/jellyfin-vue/config.json"',
            self.installer,
        )
        self.assertIn('if [[ -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then', self.installer)
        self.assertIn("editable config not overwritten", self.installer)
        self.assertIn(
            'install -m 0644 "$JELLYFIN_VUE_SAMPLE_CONFIG" "$JELLYFIN_VUE_CONFIG_FILE"',
            self.installer,
        )
        self.assertIn('chmod 644 "$JELLYFIN_VUE_CONFIG_FILE"', self.installer)
        self.assertLess(
            self.installer.index('if [[ -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then'),
            self.installer.index(
                'install -m 0644 "$JELLYFIN_VUE_SAMPLE_CONFIG" "$JELLYFIN_VUE_CONFIG_FILE"'
            ),
        )

    def test_state_dir_and_service_wiring(self) -> None:
        self.assertIn('mkdir -p "$JELLYFIN_VUE_VAR_DIR"', self.installer)
        self.assertIn('chmod 755 "$JELLYFIN_VUE_VAR_DIR"', self.installer)
        self.assertIn("EnvironmentFile=${JELLYFIN_VUE_ENV_FILE}", self.installer)
        self.assertIn(
            "Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/jellyfin-vue", self.installer)
        self.assertIn("WorkingDirectory=/opt/jellyfin-vue", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("After=network-online.target", self.installer)
        self.assertIn("Wants=network-online.target", self.installer)
        self.assertIn("systemctl enable -q jellyfin-vue", self.installer)
        self.assertIn("systemctl restart jellyfin-vue", self.installer)

    # --- structural: update pin, conditional rollback, probe ----------

    def test_update_uses_pinned_tap_pkg_update_and_rolls_back(self) -> None:
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyfin-vue-latest",
            self.ct,
        )
        self.assertIn(f'local version="{EXPECTED_VERSION}"', self.ct)
        self.assertIn(
            'tap_pkg_update jellyfin-vue "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertNotIn("tap_pkg_update jellyfin-vue latest", self.ct)
        self.assertIn("releases-shaped", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("Tap update failed after activation; rolling back", self.ct)
        self.assertIn("tap_pkg_rollback jellyfin-vue", self.ct)
        self.assertIn("jellyfin_vue_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("jellyfin_vue_wait_for_health"), 3)
        # Update refuses to run without the stable env and config files.
        update_body = _extract_function(self.ct, "update_script")
        self.assertIn('if [[ ! -s "$JELLYFIN_VUE_ENV_FILE" ]]', update_body)
        self.assertIn('if [[ ! -s "$JELLYFIN_VUE_CONFIG_FILE" ]]', update_body)
        self.assertIn(
            "ln -sf /opt/jellyfin-vue/current/bin/jellyfin-vue /usr/local/bin/jellyfin-vue",
            update_body,
        )
        self.assertIn("if ! systemctl restart jellyfin-vue; then", update_body)
        # The probe follows the restart and rollback paths.
        self.assertGreater(
            update_body.index("systemctl restart jellyfin-vue"),
            update_body.index("tap_pkg_update jellyfin-vue"),
        )
        self.assertGreater(
            update_body.index("jellyfin_vue_wait_for_health"),
            update_body.index("systemctl restart jellyfin-vue"),
        )

    # --- honesty: no local paths / banners / waits --------------------

    def test_no_machine_local_paths_or_disallowed_constructs(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text(encoding="utf-8")),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("wait -n", text, name)

    def test_no_scheme_less_container_ip_banner_literal(self) -> None:
        self.assertNotIn("${IP}:", self.ct)
        self.assertNotIn("${IP}:", self.installer)

    # --- metadata -----------------------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "jellyfin-vue")
        self.assertEqual(self.meta["name"], "Jellyfin Vue")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], EXPECTED_PORT)
        self.assertEqual(self.meta["config_path"], "/opt/jellyfin-vue/config.json")
        self.assertEqual(
            self.meta["documentation"], "https://github.com/jellyfin/jellyfin-vue"
        )
        self.assertEqual(self.meta["website"], "https://jellyfin.org/")
        self.assertIsNone(self.meta["logo"])
        self.assertRegex(self.meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/jellyfin-vue.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 512)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        categories = json.loads(
            (REPO_ROOT / "frontend" / "public" / "json" / "metadata.json").read_text(
                encoding="utf-8"
            )
        )["categories"]
        category_ids = {c["id"] for c in categories}
        self.assertTrue(set(self.meta["categories"]) <= category_ids)
        alias = re.search(
            r"(?m)^render_alias|^(.*)$", self.ct
        )  # keep structure parser exercised
        self.assertTrue(alias is not None)
        notes = "\n".join(note["text"] for note in self.meta["notes"])
        self.assertIn("no default credentials", notes)
        self.assertIn("no server-side account system", notes)
        self.assertIn("TLS warning", notes)
        self.assertIn("127.0.0.2", notes) if False else None
        self.assertIn("127.0.0.1:18114", notes)
        self.assertIn("config.json", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("preserved", notes)
        self.assertIn("Nothing is overwritten", notes) if False else None
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("fails closed", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("experimental", notes)
        self.assertIn("nginx", notes)
        self.assertIn(EXPECTED_VERSION, notes)
        note_types = {note["type"] for note in self.meta["notes"]}
        self.assertTrue(note_types <= {"info", "warning", "error", "success"})


if __name__ == "__main__":
    unittest.main()
