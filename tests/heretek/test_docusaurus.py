#!/usr/bin/env python3
"""Behavioral and structural tests for the Docusaurus LXC installer.

The tap assessment (Heretek-AI/homebrew-tap PR #240) found Docusaurus is
a static-site generator/framework rather than a finished standalone
server product, so this ProxmoxVE script is a direct scaffold -> build ->
nginx-hosting installer (no tap package). These tests exercise the
validation, probe, env-file and updater helpers against local temp
directories and fake commands; no network or container is required.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "docusaurus.sh"
INSTALL_PATH = REPO_ROOT / "install" / "docusaurus-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "docusaurus.json"


def extract_function(text: str, name: str) -> str:
    """Extract a top-level Bash function by brace depth."""
    lines = text.splitlines()
    start = None
    for idx, line in enumerate(lines):
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{"):
            start = idx
            break
    if start is None:
        raise AssertionError(f"function {name} not found")
    out: list[str] = []
    depth = 0
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth <= 0:
            return "\n".join(out)
    raise AssertionError(f"function {name} was not closed")


class DocusaurusStaticContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.catalog = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_scripts_parse_and_json_valid(self) -> None:
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")
        self.assertIsInstance(self.catalog, dict)

    def test_ct_header_slug_and_resources(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('APP="Docusaurus"', self.ct)
        self.assertIn('NSAPP="docusaurus"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-16}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn(
            'export VAR_DOCUSAURUS_BASE_URL="${VAR_DOCUSAURUS_BASE_URL:-}"', self.ct
        )
        self.assertIn('export VAR_DOCUSAURUS_HOST="${VAR_DOCUSAURUS_HOST:-}"', self.ct)
        self.assertIn('export VAR_DOCUSAURUS_PORT="${VAR_DOCUSAURUS_PORT:-}"', self.ct)
        self.assertIn("function update_script() {", self.ct)

    def test_install_header_and_versions(self) -> None:
        self.assertTrue(self.install.startswith("#!/usr/bin/env bash\n"))
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertLess(
            self.install.index("COMMUNITY_SCRIPTS_URL="),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        non_comment = "\n".join(
            line
            for line in self.install.splitlines()
            if not line.lstrip().startswith("#")
        )
        for forbidden in ("build.func", "vm-core.func", "api.func", "source <(curl"):
            self.assertNotIn(forbidden, non_comment)
        self.assertIn('DOCUSAURUS_CREATE_VERSION="3.10.2"', self.install)
        self.assertIn('DOCUSAURUS_NODE_VERSION="22"', self.install)
        self.assertIn('DOCUSAURUS_SITE_NAME="site"', self.install)
        self.assertIn(
            'DOCUSAURUS_ENV_FILE="/opt/docusaurus/docusaurus.env"', self.install
        )
        self.assertIn('DOCUSAURUS_DEFAULT_PORT="18149"', self.install)
        self.assertIn('DOCUSAURUS_DEFAULT_HOST="127.0.0.1"', self.install)

    def test_scaffold_build_and_nginx_shape(self) -> None:
        self.assertIn(
            'npx -y "create-docusaurus@${DOCUSAURUS_CREATE_VERSION}" "$DOCUSAURUS_SITE_NAME" classic "$DOCUSAURUS_ROOT_DIR" --javascript --skip-install --package-manager npm',
            self.install,
        )
        self.assertIn("url: 'https://your-docusaurus-site.example.com'", self.install)
        self.assertIn("${DOCUSAURUS_SITE_DIR}/docusaurus.config.js", self.install)
        self.assertIn("$STD npm install --no-audit --no-fund", self.install)
        self.assertIn("$STD npm run build", self.install)
        self.assertIn("nginx_enable_site docusaurus.conf", self.install)
        self.assertIn("listen ${DOCUSAURUS_HOST}:${DOCUSAURUS_PORT};", self.install)
        self.assertIn("root ${DOCUSAURUS_SITE_DIR}/build;", self.install)
        self.assertIn("try_files \\$uri \\$uri/ =404;", self.install)
        self.assertIn("error_page 404 /404.html;", self.install)
        self.assertIn("docusaurus_wait_for_site", self.install)
        self.assertIn("--proto '=http'", self.install)
        self.assertIn("--connect-timeout 2 --max-time 5", self.install)

    def test_env_file_mode_and_preservation(self) -> None:
        write_fn = extract_function(self.install, "docusaurus_write_env_file")
        self.assertIn("umask 077", write_fn)
        self.assertIn('if [[ -e "$DOCUSAURUS_ENV_FILE" ]]; then', write_fn)
        self.assertIn("preserved; settings not regenerated", write_fn)
        self.assertIn('chmod 600 "$DOCUSAURUS_ENV_FILE"', write_fn)
        for forbidden in ("SECRET", "PASSWORD", "TOKEN", "API_KEY"):
            self.assertNotIn(forbidden, write_fn)

    def test_no_tap_package_dependency(self) -> None:
        # The tap assessment rejected a standalone formula; this script is
        # the recommended direct ProxmoxVE scaffold/build/host path.
        for text in (self.ct, self.install):
            self.assertNotIn("tap_pkg_install", text)
            self.assertNotIn("tap_pkg_update", text)
        self.assertNotIn("Formula", self.ct)
        self.assertNotIn("Formula", self.install)

    def test_ct_footer_scheme_less_and_single_line_constants(self) -> None:
        self.assertIn("${IP}:${DOCUSAURUS_DEFAULT_PORT}", self.ct)
        self.assertNotIn("http://${IP}", self.ct)
        self.assertNotIn("http://%s", self.ct)
        self.assertIn("/opt/docusaurus/site", self.ct)
        self.assertIn("127.0.0.1:18149", self.ct)

    def test_updater_staging_swap_and_rollback_shape(self) -> None:
        update = extract_function(self.ct, "update_script")
        self.assertIn("npm install --no-audit --no-fund", update)
        self.assertIn("npm run build -- --out-dir build.next-updater", update)
        self.assertIn("build.next-updater", update)
        self.assertIn("build.prev-updater", update)
        self.assertIn("systemctl reload nginx", update)
        self.assertIn("docusaurus_wait_for_site", update)
        self.assertIn("Rolled back to the previous", update)
        self.assertNotIn("systemctl stop", update)
        self.assertNotIn("npm install @docusaurus", update)

    def test_shared_helper_sources_match(self) -> None:
        for name in (
            "docusaurus_env_value",
            "docusaurus_env_port",
            "docusaurus_env_host",
            "docusaurus_probe_host",
            "docusaurus_health_once",
            "docusaurus_wait_for_site",
        ):
            with self.subTest(function=name):
                self.assertEqual(
                    extract_function(self.ct, name),
                    extract_function(self.install, name),
                )

    def test_catalog_metadata(self) -> None:
        data = self.catalog
        self.assertEqual(data["name"], "Docusaurus")
        self.assertEqual(data["slug"], "docusaurus")
        self.assertEqual(data["categories"], [20])
        self.assertEqual(data["date_created"], "2026-12-16")
        self.assertEqual(data["type"], "ct")
        self.assertIs(data["updateable"], True)
        self.assertIs(data["privileged"], False)
        self.assertEqual(data["interface_port"], 18149)
        self.assertEqual(data["config_path"], "/opt/docusaurus/docusaurus.env")
        self.assertEqual(data["website"], "https://docusaurus.io")
        self.assertEqual(
            data["install_methods"],
            [
                {
                    "type": "default",
                    "script": "ct/docusaurus.sh",
                    "resources": {
                        "cpu": 2,
                        "ram": 4096,
                        "hdd": 16,
                        "os": "Debian",
                        "version": "13",
                    },
                }
            ],
        )
        self.assertEqual(
            data["default_credentials"], {"username": None, "password": None}
        )
        notes = "\n".join(note["text"] for note in data["notes"])
        for needle in (
            "create-docusaurus@3.10.2",
            "Node.js 22",
            "127.0.0.1:18149",
            "plain HTTP",
            "TLS reverse proxy",
            "operator-owned",
            "docusaurus.config.js",
            "does NOT bump",
            "mit",
        ):
            self.assertIn(needle, notes)
        self.assertNotIn("E2E waiver", notes)


class DocusaurusValidationBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def run_bash(
        self, script: str, env: dict | None = None
    ) -> subprocess.CompletedProcess:
        merged = dict(os.environ)
        if env:
            merged.update(env)
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, env=merged
        )

    def test_bind_valid(self) -> None:
        funcs = extract_function(self.install, "docusaurus_bind_valid")
        script = (
            funcs
            + "\n"
            + textwrap.dedent(
                """
            for v in 127.0.0.1 0.0.0.0 localhost 192.168.31.59 10.0.0.1; do
              if ! docusaurus_bind_valid "$v"; then echo "FAIL_VALID:$v"; fi
            done
            for v in 256.1.1.1 1.2.3 '::1' 'http://127.0.0.1' '' '127.0.0.1;rm' 999.0.0.1; do
              if docusaurus_bind_valid "$v"; then echo "FAIL_INVALID:$v"; fi
            done
            """
            )
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_base_url_valid(self) -> None:
        funcs = extract_function(self.install, "docusaurus_base_url_valid")
        script = (
            funcs
            + "\n"
            + textwrap.dedent(
                """
            for v in http://127.0.0.1:18149 https://docs.example.com https://docs.example.com:8443 http://192.168.1.5:18149; do
              if ! docusaurus_base_url_valid "$v"; then echo "FAIL_VALID:$v"; fi
            done
            for v in '' ftp://docs.example.com https://docs.example.com/path https://docs.example.com/ http:// 'http://host:99999' 'https://bad host' 'https://example.com?x=1'; do
              if docusaurus_base_url_valid "$v"; then echo "FAIL_INVALID:$v"; fi
            done
            """
            )
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_node_supported(self) -> None:
        funcs = extract_function(self.install, "docusaurus_node_supported")
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            fake_node = bin_dir / "node"
            fake_node.write_text(
                '#!/usr/bin/env bash\nprintf "%s\\n" "$FAKE_NODE_VERSION"\n'
            )
            fake_node.chmod(0o755)
            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            for version, expected in (
                ("v22.11.0", "yes"),
                ("v20.0.0", "yes"),
                ("v26.15.0", "yes"),
                ("v18.20.0", "no"),
                ("v19.9.9", "no"),
                ("garbage", "no"),
                ("", "no"),
            ):
                env["FAKE_NODE_VERSION"] = version
                script = (
                    funcs
                    + "\nif docusaurus_node_supported; then echo yes; else echo no; fi\n"
                )
                result = subprocess.run(
                    ["bash", "-c", script], capture_output=True, text=True, env=env
                )
                self.assertEqual(result.stdout.strip(), expected, version)

    def test_probe_host_mapping(self) -> None:
        funcs = extract_function(self.install, "docusaurus_probe_host")
        script = (
            funcs
            + "\n"
            + textwrap.dedent(
                """
            docusaurus_probe_host 0.0.0.0
            docusaurus_probe_host localhost
            docusaurus_probe_host 127.0.0.1
            docusaurus_probe_host 192.168.1.5
            docusaurus_probe_host 127.0.1.1
            """
            )
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["127.0.0.1", "127.0.0.1", "127.0.0.1", "192.168.1.5", "127.0.1.1"],
        )

    def test_env_helpers_and_fallbacks(self) -> None:
        funcs = "\n\n".join(
            extract_function(self.install, name)
            for name in (
                "docusaurus_env_value",
                "docusaurus_env_port",
                "docusaurus_env_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "docusaurus.env"
            script = "\n".join(
                [
                    'DOCUSAURUS_DEFAULT_HOST="127.0.0.1"',
                    'DOCUSAURUS_DEFAULT_PORT="18149"',
                    f'DOCUSAURUS_ENV_FILE="{env_file}"',
                    funcs,
                    "docusaurus_env_host",
                    "docusaurus_env_port",
                ]
            )
            env_file.write_text("DOCUSAURUS_HOST=0.0.0.0\nDOCUSAURUS_PORT=19000\n")
            result = self.run_bash(script)
            self.assertEqual(
                result.stdout.splitlines(), ["0.0.0.0", "19000"], result.stderr
            )
            env_file.write_text("DOCUSAURUS_HOST=bad host;rm\nDOCUSAURUS_PORT=70000\n")
            result = self.run_bash(script)
            self.assertEqual(
                result.stdout.splitlines(), ["127.0.0.1", "18149"], result.stderr
            )
            env_file.unlink()
            result = self.run_bash(script)
            self.assertEqual(
                result.stdout.splitlines(), ["127.0.0.1", "18149"], result.stderr
            )

    def test_write_env_file_creates_mode_600_and_preserves_existing(self) -> None:
        funcs = extract_function(self.install, "docusaurus_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "docusaurus.env"
            script = "\n".join(
                [
                    f'DOCUSAURUS_ENV_FILE="{env_file}"',
                    f'DOCUSAURUS_SITE_DIR="{tmp}/site"',
                    'msg_info() { printf "INFO:%s\\n" "$*"; }',
                    funcs,
                    "docusaurus_write_env_file 127.0.0.1 18149 http://127.0.0.1:18149",
                ]
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(env_file.is_file())
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            content = env_file.read_text()
            for line in (
                "DOCUSAURUS_HOST=127.0.0.1",
                "DOCUSAURUS_PORT=18149",
                "DOCUSAURUS_BASE_URL=http://127.0.0.1:18149",
                f"DOCUSAURUS_SITE_DIR={tmp}/site",
                f"DOCUSAURUS_BUILD_DIR={tmp}/site/build",
            ):
                self.assertIn(line, content)
            self.assertNotIn("http://127.0.0.1:18149", result.stdout)

            env_file.write_text("OPERATOR=kept\n")
            env_file.chmod(0o644)
            script2 = script.replace(
                "docusaurus_write_env_file 127.0.0.1 18149 http://127.0.0.1:18149",
                "docusaurus_write_env_file 0.0.0.0 19000 https://docs.example.com",
            )
            result2 = self.run_bash(script2)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertEqual(env_file.read_text(), "OPERATOR=kept\n")
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            self.assertIn("preserved; settings not regenerated", result2.stdout)
            self.assertNotIn("docs.example.com", result2.stdout)


class DocusaurusProbeBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.helpers = "\n\n".join(
            extract_function(cls.install, name)
            for name in (
                "docusaurus_probe_host",
                "docusaurus_health_once",
                "docusaurus_wait_for_site",
                "docusaurus_env_value",
                "docusaurus_env_port",
                "docusaurus_env_host",
            )
        )

    def make_fake_curl(self, tmp: str, body: str, code: str) -> tuple[Path, Path]:
        bin_dir = Path(tmp) / "bin"
        bin_dir.mkdir()
        log = Path(tmp) / "curl.log"
        fake = bin_dir / "curl"
        fake.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "curl %s\\n" "$*" >> "{log}"\n'
            f"printf '%s\\n%s' {body!r} {code!r}\n"
        )
        fake.chmod(0o755)
        return bin_dir, log

    def test_health_once_requires_200_and_docusaurus_marker(self) -> None:
        cases = [
            ("<html><body id=__docusaurus>ok</body></html>", "200", 0),
            ("<html><body>not built</body></html>", "200", 1),
            ("<html><body id=__docusaurus>oops</body></html>", "404", 1),
            ("", "000", 1),
        ]
        for body, code, expected in cases:
            with (
                self.subTest(code=code, body=body),
                tempfile.TemporaryDirectory() as tmp,
            ):
                bin_dir, log = self.make_fake_curl(tmp, body, code)
                env = dict(os.environ)
                env["PATH"] = f"{bin_dir}:{env['PATH']}"
                script = (
                    self.helpers
                    + "\ndocusaurus_health_once 'http://127.0.0.1:18149/'\n"
                )
                result = subprocess.run(
                    ["bash", "-c", script], capture_output=True, text=True, env=env
                )
                self.assertEqual(result.returncode, expected, result.stderr)
                logged = log.read_text()
                self.assertIn("--proto =http", logged)
                self.assertIn("--connect-timeout 2", logged)
                self.assertIn("--max-time 5", logged)
                self.assertIn("http://127.0.0.1:18149/", logged)

    def test_wait_for_site_success_loopback_and_lan(self) -> None:
        for host, expected_url in (
            ("127.0.0.1", "http://127.0.0.1:18149/"),
            ("0.0.0.0", "http://127.0.0.1:18149/"),
            ("localhost", "http://127.0.0.1:18149/"),
            ("192.168.1.5", "192.168.1.5:18149/"),
        ):
            with self.subTest(host=host), tempfile.TemporaryDirectory() as tmp:
                bin_dir, log = self.make_fake_curl(
                    tmp, "<html><body id=__docusaurus>ok</body></html>", "200"
                )
                env_file = Path(tmp) / "docusaurus.env"
                env_file.write_text(f"DOCUSAURUS_HOST={host}\nDOCUSAURUS_PORT=18149\n")
                env = dict(os.environ)
                env["PATH"] = f"{bin_dir}:{env['PATH']}"
                script = "\n".join(
                    [
                        'DOCUSAURUS_DEFAULT_HOST="127.0.0.1"',
                        'DOCUSAURUS_DEFAULT_PORT="18149"',
                        f'DOCUSAURUS_ENV_FILE="{env_file}"',
                        self.helpers,
                        "docusaurus_wait_for_site",
                    ]
                )
                result = subprocess.run(
                    ["bash", "-c", script], capture_output=True, text=True, env=env
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                logged = log.read_text()
                self.assertIn(expected_url, logged)
                self.assertIn("--max-time 5", logged)


class DocusaurusUpdateBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.helpers = "\n\n".join(
            extract_function(cls.ct, name)
            for name in (
                "docusaurus_env_value",
                "docusaurus_env_port",
                "docusaurus_env_host",
                "docusaurus_probe_host",
                "docusaurus_health_once",
                "docusaurus_wait_for_site",
            )
        )
        cls.update = extract_function(cls.ct, "update_script")

    def run_update(
        self,
        build_rc: int = 0,
        curl_stateful: bool = False,
        reload_rc: int = 0,
    ) -> tuple[subprocess.CompletedProcess, Path, dict[str, str]]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        site = root / "site"
        (site / "build").mkdir(parents=True)
        (site / "package.json").write_text('{"name":"site","private":true}\n')
        (site / "build" / "index.html").write_text("<html>OLD __docusaurus</html>\n")
        env_file = root / "docusaurus.env"
        env_file.write_text(
            "DOCUSAURUS_HOST=127.0.0.1\nDOCUSAURUS_PORT=18149\n"
            "DOCUSAURUS_BASE_URL=http://127.0.0.1:18149\n"
        )
        bin_dir = root / "bin"
        bin_dir.mkdir()
        log = root / "calls.log"
        log.write_text("")
        state_file = root / "curl.state"
        fake_npm = bin_dir / "npm"
        fake_npm.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "npm %s\\n" "$*" >> "{log}"\n'
            'if [[ "$1" == "install" ]]; then exit 0; fi\n'
            'if [[ "$1" == "run" && "$2" == "build" ]]; then\n'
            f"  if (( {build_rc} != 0 )); then exit {build_rc}; fi\n"
            '  out="build"\n'
            '  args=("$@")\n'
            "  for ((i=0; i<${#args[@]}; i++)); do\n"
            '    if [[ "${args[$i]}" == "--out-dir" ]]; then out="${args[$((i+1))]}"; fi\n'
            "  done\n"
            '  mkdir -p "$out"\n'
            '  printf "<html>NEW __docusaurus</html>\\n" > "$out/index.html"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        )
        fake_npm.chmod(0o755)
        fake_systemctl = bin_dir / "systemctl"
        fake_systemctl.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "systemctl %s\\n" "$*" >> "{log}"\n'
            f"exit {reload_rc}\n"
        )
        fake_systemctl.chmod(0o755)
        fake_curl = bin_dir / "curl"
        fake_curl.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "curl %s\\n" "$*" >> "{log}"\n'
            + (
                f'count=0; [[ -f "{state_file}" ]] && count="$(cat "{state_file}")"\n'
                'count=$((count + 1)); printf "%s" "$count" > "'
                + str(state_file)
                + '"\n'
                'if (( count == 1 )); then printf "not ready\\n500"; exit 0; fi\n'
                if curl_stateful
                else ""
            )
            + 'printf "<html><body id=__docusaurus>NEW</body></html>\\n200"\n'
        )
        fake_curl.chmod(0o755)

        wait_helpers = self.helpers.replace(
            "deadline=$((SECONDS + 120))", "deadline=$((SECONDS + 1))"
        ).replace("sleep 3", "sleep 1")
        wrapper = "\n".join(
            [
                "#!/usr/bin/env bash",
                'APP="Docusaurus"',
                f'DOCUSAURUS_ENV_FILE="{env_file}"',
                f'DOCUSAURUS_SITE_DIR="{site}"',
                'DOCUSAURUS_DEFAULT_HOST="127.0.0.1"',
                'DOCUSAURUS_DEFAULT_PORT="18149"',
                'STD=""',
                "header_info() { :; }",
                "check_container_storage() { :; }",
                "check_container_resources() { :; }",
                'msg_info() { printf "INFO:%s\\n" "$*"; }',
                'msg_ok() { printf "OK:%s\\n" "$*"; }',
                'msg_error() { printf "ERR:%s\\n" "$*"; }',
                wait_helpers,
                self.update,
                "update_script",
            ]
        )
        wrapper_path = root / "run-update.sh"
        wrapper_path.write_text(wrapper)
        env = dict(os.environ)
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        result = subprocess.run(
            ["bash", str(wrapper_path)], capture_output=True, text=True, env=env
        )
        files = {
            "build": (
                (site / "build" / "index.html").read_text()
                if (site / "build" / "index.html").exists()
                else ""
            ),
            "next_exists": str((site / "build.next-updater").exists()).lower(),
            "prev_exists": str((site / "build.prev-updater").exists()).lower(),
            "log": log.read_text(),
        }
        return result, root, files

    def test_success_rebuilds_swaps_reloads_and_probes(self) -> None:
        result, _root, files = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("NEW __docusaurus", files["build"])
        self.assertEqual(files["next_exists"], "false")
        self.assertEqual(files["prev_exists"], "false")
        self.assertIn("npm install --no-audit --no-fund", files["log"])
        self.assertIn("npm run build -- --out-dir build.next-updater", files["log"])
        self.assertIn("systemctl reload nginx", files["log"])
        self.assertIn("http://127.0.0.1:18149/", files["log"])
        self.assertIn("Updated successfully!", result.stdout)
        self.assertNotIn("OLD __docusaurus", files["build"])

    def test_build_failure_leaves_previous_build_serving(self) -> None:
        result, _root, files = self.run_update(build_rc=1)
        self.assertEqual(result.returncode, 1)
        self.assertIn("OLD __docusaurus", files["build"])
        self.assertEqual(files["next_exists"], "false")
        self.assertEqual(files["prev_exists"], "false")
        self.assertNotIn("systemctl reload nginx", files["log"])
        self.assertNotIn("curl ", files["log"])
        self.assertIn(
            "npm run build failed; the previous Docusaurus build was left serving",
            result.stdout,
        )

    def test_probe_failure_restores_previous_build(self) -> None:
        result, _root, files = self.run_update(curl_stateful=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("OLD __docusaurus", files["build"])
        self.assertEqual(files["prev_exists"], "false")
        self.assertGreaterEqual(files["log"].count("systemctl reload nginx"), 2)
        self.assertIn("Rolled back to the previous Docusaurus build", result.stdout)

    def test_reload_failure_restores_previous_build(self) -> None:
        result, _root, files = self.run_update(reload_rc=1)
        self.assertEqual(result.returncode, 1)
        self.assertIn("OLD __docusaurus", files["build"])
        self.assertIn(
            "Reloading nginx failed; restored the previous Docusaurus build where available",
            result.stdout,
        )


if __name__ == "__main__":
    unittest.main()
