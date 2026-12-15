#!/usr/bin/env python3
"""Regression tests for PrestaShop installer (#747 CodeRabbit)."""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "prestashop.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "prestashop-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "prestashop.json"


def runner_body(install: str) -> str:
    start = install.index("cat <<'RUNNER' >/usr/local/bin/prestashop-gsitemap-cron.sh")
    return install[start : install.index("\nRUNNER\n", start)]


class PrestaShopCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.runner = runner_body(cls.install)
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    def test_release_resolved_before_apache_stopped(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertLess(
            update.index("api.github.com/repos/PrestaShop/PrestaShop/releases"),
            update.index("systemctl stop apache2"),
        )

    def test_apache_restarted_on_exit_after_stop(self) -> None:
        self.assertIn("ps_restart_apache_on_exit", self.ct)
        self.assertIn("trap 'ps_exit_handler' EXIT", self.ct)
        # Handler chains to core on_exit last. Under core's set -Ee the
        # bare prime `(exit "$ec")` aborted the handler itself on nonzero
        # status (ERR trap fired, exit taken before on_exit), so the
        # handoff must first disable errexit/errtrace and the ERR trap,
        # then prime $? with the captured status for on_exit (core
        # on_exit reads $? and re-exits with it).
        handler = self.ct[self.ct.index("ps_exit_handler()") :]
        handler = handler[: handler.index("\nfunction update_script()")]
        self.assertIn("set +eE", handler)
        self.assertIn("trap - ERR", handler)
        self.assertLess(handler.index("set +eE"), handler.index('(exit "$ec")'))
        self.assertLess(handler.index('(exit "$ec")'), handler.index("\n  on_exit\n"))
        # Behaviour: ec=7 must still reach on_exit (with 7 visible via $?)
        # and exit 7; ec=0 likewise.
        import os
        import tempfile

        lines = self.ct.splitlines(keepends=True)
        start = next(
            i
            for i, l in enumerate(lines)
            if l.startswith("ps_restart_apache_on_exit()")
        )
        end = next(
            i for i, l in enumerate(lines) if l.startswith("function update_script()")
        )
        body = "".join(lines[start:end])
        harness = (
            "#!/usr/bin/env bash\n"
            + body
            + "\n".join(
                [
                    'on_exit() { local c=$?; echo "ON_EXIT:$c"; exit "$c"; }',
                    'error_handler() { echo "ERR_FIRED"; }',
                    'systemctl() { printf \'%s\\n\' "$*" >>"${PS_MARKER:-/dev/null}"; }',
                    "_ps_apache_stopped=1",
                    "set -Ee -o pipefail",
                    "trap 'error_handler' ERR",
                    "trap 'ps_exit_handler' EXIT",
                    'exit "${1:-7}"',
                    "",
                ]
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "handler.sh"
            script.write_text(harness, encoding="utf-8")
            for want in ("7", "0"):
                marker = Path(tmp) / f"systemctl.{want}.log"
                env = dict(os.environ)
                env["PS_MARKER"] = str(marker)
                r = subprocess.run(
                    ["bash", str(script), want],
                    capture_output=True,
                    text=True,
                    timeout=30,
                    env=env,
                )
                self.assertEqual(r.returncode, int(want), r.stdout + r.stderr)
                self.assertIn(f"ON_EXIT:{want}", r.stdout)
                self.assertNotIn("ERR_FIRED", r.stdout + r.stderr)
                # Apache recovery ran before on_exit (stdout of the stub
                # systemctl is /dev/null-redirected by design, so assert
                # on its marker side effect instead).
                self.assertIn(
                    "start apache2",
                    marker.read_text(encoding="utf-8") if marker.exists() else "",
                )

    def test_update_uses_assistant_with_detected_admin_dir(self) -> None:
        self.assertIn("ps_detect_admin_dir", self.ct)
        self.assertIn("filemanager", self.ct)
        self.assertIn("autoupgrade/bin/console", self.ct)
        self.assertIn('update:start --channel=online_recommended "$admin_dir"', self.ct)
        # Pinned asset + zip layout (top-level autoupgrade/ dir).
        self.assertIn(
            "autoupgrade/releases/download/v7.6.6/autoupgrade-v7.6.6.zip", self.ct
        )
        self.assertIn('cp -a "$au_tmp/au/autoupgrade"', self.ct)

    def test_install_dir_removed_after_update_only(self) -> None:
        update = self.ct[self.ct.index("function update_script()") :]
        self.assertIn("rm -rf /opt/prestashop/install", update)
        # Initial installation deliberately keeps /install for the wizard.
        self.assertNotIn("rm -rf /opt/prestashop/install", self.install)

    def test_installer_documents_bootstrap_exception(self) -> None:
        self.assertIn("FUNCTIONS_FILE_PATH", self.install)
        self.assertIn("install/ztnet-install.sh", self.install)

    def test_php_version_matches_release_cap(self) -> None:
        # PrestaShop 8.2.9 caps PHP at 8.1 (install_version.php 81099).
        self.assertIn('PHP_VERSION="8.1"', self.install)
        self.assertNotIn('PHP_VERSION="8.3"', self.install)
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("PHP 8.1", notes)
        self.assertNotIn("PHP 8.3", notes)

    def test_gsitemap_runner_follows_module_continuation(self) -> None:
        # The module token is bcrypt-based in 8.2 (Tools::hash), so the
        # runner must not synthesise an md5 token; it drives the module
        # over loopback php -S with CLI semantics (STDIN defined) and
        # follows the module's own Refresh/Location continuation URLs.
        self.assertIn('-S "127.0.0.1:${PORT}"', self.runner)
        self.assertIn("auto_prepend_file", self.runner)
        self.assertIn("STDIN", self.runner)
        self.assertIn("127.0.0.1", self.runner)
        self.assertNotIn("md5sum", self.runner)
        self.assertNotIn("_COOKIE_KEY_", self.runner)
        self.assertIn("^refresh:", self.runner)
        self.assertIn("^location:", self.runner)
        # Cron runs as www-data: lock must live in the shop root.
        self.assertIn('exec 9>"${PS_ROOT}/.prestashop-gsitemap.lock"', self.runner)
        self.assertIn("prestashop-gsitemap-cron.sh", self.install)
        # If the private server never becomes ready the runner must fail
        # BEFORE generation: a bare CLI pass only flushes the first chunk
        # (and clears the previous sitemap), silently leaving a partial
        # sitemap while reporting success.
        self.assertNotIn(
            'php "${PS_ROOT}/modules/gsitemap/gsitemap-cron.php"', self.runner
        )
        self.assertIn("exit 1", self.runner)
        import os
        import tempfile

        lines = self.runner.splitlines(keepends=True)
        start = next(i for i, l in enumerate(lines) if "READY=" in l)
        body = "".join(lines[start:])
        harness = (
            "#!/usr/bin/env bash\n"
            + "PS_ROOT=/tmp\nBASE=http://127.0.0.1:9\n"
            + "curl() { return 1; }\n"
            + 'php() { echo "PHP_INVOKED:$*"; }\n'
            + "seq() { printf '1\\n'; }\n"
            + "sleep() { :; }\n"
            + body
        )
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "probe.sh"
            script.write_text(harness, encoding="utf-8")
            r = subprocess.run(
                ["bash", str(script)], capture_output=True, text=True, timeout=30
            )
            self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertNotIn("PHP_INVOKED", r.stdout + r.stderr)

    def test_sonar_s7689_s5332_s6506_no_backticks_scheme_less_banner(self) -> None:
        # shell:S7689: no backtick command substitution (or backticked
        # prose) anywhere in either script. shell:S5332: the wizard
        # banner is scheme-less (plain HTTP on this host).
        # shell:S6506: every remote curl pins HTTPS proto + redirects.
        self.assertNotIn("`", self.ct)
        self.assertNotIn("`", self.install)
        self.assertNotIn("http://${IP}/install/", self.ct)
        self.assertIn("${IP}/install/", self.ct)
        self.assertIn("--proto '=https' --proto-redir '=https'", self.ct)
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("NOSONAR", self.install)

    def test_syntax_and_json(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
