#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #727 (Request Tracker).

1. ct/request-tracker.sh update_script stops Apache before `make install`;
   on failure it exited without restarting Apache (the EXIT trap only ran
   popd/cleanup). The failure branch must restart Apache.
2. frontend/public/json/request-tracker.json said var_rt_web_domain defaults
   to the container IP, but the installer's ${IP:-localhost} fallback always
   resolved to localhost inside the container (host IP is not exported).
   The installer now derives the container address via `hostname -I`
   (explicit var_rt_web_domain / exported IP still win), so note and
   installer agree.
3. Fixed /tmp paths (/tmp/rt-<version>.tar.gz, /tmp/rt-build-$$,
   /tmp/rt-root-password.$$) let a local user plant files (e.g. a
   GNUmakefile) that root would later build. Both scripts now use one
   private mktemp -d directory (tarball + build + password file inside),
   extract with --strip-components=1, and remove it in the EXIT trap.
4. The MariaDB client check ran before setup_mariadb (which is what
   installs mariadb-client), so a fresh container always exited. The
   check now runs after setup_mariadb.
5. `make fixdeps`/`make testdeps` pass no flags, so rt-test-dependencies
   defaulted to SQLite and never installed/checked DBD::mysql. Both
   scripts now install/check with --with-mariadb --with-fastcgi via
   cpanminus (RT_FIX_DEPS_CMD=cpanm) so the DBD::mysql version range is
   honored, and Debian dev headers (libmariadb-dev) are installed.
6. `systemctl enable --now apache2` does not load the new MPM/vhost when
   Apache is already running (started by the package install). The
   installer now enables and then restarts Apache.
7. The EXIT trap replaced catch_errors' on_exit handler, so failures
   (and the unconditional `trap - EXIT` on success) skipped framework
   failure reporting. Both scripts now chain cleanup -> on_exit while
   preserving the original exit status.
8. The updater hardcoded `--upgrade-from 6.0.4` (the target), so
   rt-setup-database reported "up to date" and skipped migrations for
   any older database. The installed version is now read from
   RT/Generated.pm before `make install`, and a database-upgrade
   failure is fatal (Apache state restored) instead of warned past.
9. Debian 13's libmariadb-dev ships no mysql_config, which
   DBD::mysql 4.x (the version RT's mariadb range selects) needs;
   libmariadb-dev-compat provides it.
10. A container with only an IPv6 address fell back to localhost
    WebDomain/WebBaseURL. IPv6 is now accepted (bare in WebDomain,
    bracketed in URLs).
11. Installer bootstrap: the Heretek COMMUNITY_SCRIPTS_URL default is
    present in the header (before the source line) and the guest
    initialization contract (host-exported FUNCTIONS_FILE_PATH via
    /dev/stdin) stays intact. ct-style core/build.func loads must NOT be
    copied into the guest script: they dispatch host-side container
    creation and would re-run it inside the container.
12. `make install` replaced Generated.pm before the database upgrade,
    so after a failed upgrade a retry read the target version as its
    starting version and skipped the missing migrations. The starting
    version is now persisted to /opt/rt6/etc/.pending-upgrade-from
    before replacement and removed only after a successful upgrade.
13. A real version change needs upstream's backup confirmation, which
    </dev/null fails. The updater obtains explicit operator
    confirmation for actual upgrades, then passes --force; same-version
    updates need no confirmation.
14. That confirmation ran after `make install`, so declining left the
    new binaries against an unmigrated database. It now runs before
    Apache is stopped or any binary is replaced.
15. RT migrations contain plain DDL which MySQL/MariaDB commits
    implicitly, so a retry --upgrade-from the recorded version replays
    already-committed steps and fails forever. The failure guidance
    (and the resumed-attempt warning) now requires restoring the
    pre-upgrade backup before retrying instead of presenting a plain
    rerun as recovery.
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "request-tracker.json"
INSTALL_PATH = REPO_ROOT / "install" / "request-tracker-install.sh"
CT_PATH = REPO_ROOT / "ct" / "request-tracker.sh"


def extract_update_script(ct_text: str) -> str:
    start = ct_text.index("function update_script() {")
    end = ct_text.index("\n}\n", start) + len("\n}\n")
    return ct_text[start:end]


def extract_web_domain_block(install_text: str) -> str:
    start = install_text.index("RT_WEB_DOMAIN=")
    end = install_text.index('msg_info "Writing RT Site Configuration"')
    return install_text[start:end]


FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
if [ "$1" = "is-active" ]; then
  state="0"
  if [ -f "$FAKE_STATE_DIR/apache" ]; then
    state="$(cat "$FAKE_STATE_DIR/apache")"
  fi
  if [ "$state" = "1" ]; then
    exit 0
  fi
  exit 3
fi
if [ "$1" = "stop" ] && [ "$2" = "apache2" ]; then
  printf '0\\n' > "$FAKE_STATE_DIR/apache"
fi
if [ "$1" = "start" ] || [ "$1" = "restart" ]; then
  printf '1\\n' > "$FAKE_STATE_DIR/apache"
fi
exit 0
"""

FAKE_CURL = """#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'fake tarball\\n' > "$out"
exit 0
"""

FAKE_SHA256SUM = """#!/bin/sh
cat >/dev/null
exit 0
"""

FAKE_TAR = """#!/bin/sh
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-C" ]; then out="$arg"; fi
  prev="$arg"
done
mkdir -p "$out/rt-6.0.4/sbin"
printf '#!/bin/sh\\nexit 0\\n' > "$out/rt-6.0.4/configure"
chmod +x "$out/rt-6.0.4/configure"
printf 'all:\\n\\t@true\\n' > "$out/rt-6.0.4/GNUmakefile"
cat > "$out/rt-6.0.4/sbin/rt-test-dependencies" <<'PERLEOF'
#!/usr/bin/perl
if (defined $ENV{FAKE_LOG}) { open my $fh, ">>", $ENV{FAKE_LOG} or die $!; print $fh "rt-test-dependencies @ARGV\\n"; close $fh; }
exit(($ENV{FAKE_RT_DEPS_FAIL} // "") eq "1" ? 42 : 0);
PERLEOF
chmod +x "$out/rt-6.0.4/sbin/rt-test-dependencies"
case " $* " in
  *" --strip-components=1 "*) cp -R "$out/rt-6.0.4/." "$out/" ;;
  *) : ;;
esac
exit 0
"""

MAKE_STUB = """make() {
  echo "make $*" >> "$FAKE_LOG"
  case "${1:-}" in
    install)
      if [ "${FAKE_MAKE_INSTALL_FAIL:-0}" = "1" ]; then return 42; fi
      ;;
  esac
  return 0
}
"""


class RequestTrackerStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.json = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_no_fixed_tmp_paths(self):
        for text, name in ((self.install, "install"), (self.ct, "ct")):
            # mktemp templates (/tmp/rt-build.XXXXXX) are allowed; fixed,
            # predictable paths built from the version or the PID are not.
            self.assertNotIn(
                "/tmp/rt-${RT_VERSION}", text, f"{name} uses a fixed /tmp path"
            )
            self.assertNotIn('"/tmp/${RT_TARBALL}"', text)
            self.assertNotIn("/tmp/rt-root-password", text)
            self.assertNotIn("rt-build-$$", text)
            self.assertNotIn("-C /tmp ", text)
            self.assertNotIn("-C /tmp\n", text)

    def test_mktemp_private_work_dir(self):
        for text, name in ((self.install, "install"), (self.ct, "ct")):
            self.assertRegex(
                text,
                r'WORK_DIR="\$\(mktemp -d [^"]*\)"',
                f"{name} must create a private mktemp work dir",
            )
            self.assertIn("--strip-components=1", text)
            self.assertIn('rm -rf "${WORK_DIR}"', text)

    def test_mariadb_check_after_setup_mariadb(self):
        check = self.install.index("Checking MariaDB Availability")
        setup = self.install.index("\nsetup_mariadb\n")
        self.assertLess(setup, check)
        self.assertLess(
            self.install.index("setup_mariadb_db"),
            self.install.index("Downloading Request Tracker"),
        )

    def test_mariadb_feature_deps(self):
        for text, name in ((self.install, "install"), (self.ct, "ct")):
            self.assertIn("RT_FIX_DEPS_CMD=cpanm", text, name)
            self.assertIn("--with-mariadb --with-fastcgi", text, name)
            self.assertNotRegex(text, r"(?m)^\s*make (fixdeps|testdeps)\b", name)
        for pkg in ("cpanminus", "libmariadb-dev", "libmariadb-dev-compat"):
            self.assertIn(pkg, self.install, f"installer must install {pkg}")

    def test_exit_trap_chains_framework_handler(self):
        # catch_errors installs on_exit as EXIT trap; replacing it (or the
        # old unconditional `trap - EXIT` on success) skips framework
        # failure artifacts. Cleanup must chain into on_exit and preserve
        # the original status (re-exit with captured code).
        for text, name in ((self.install, "install"), (self.ct, "ct")):
            self.assertIn("trap 'rt_exit_cleanup' EXIT", text, name)
            self.assertIn("declare -f on_exit", text, name)
            self.assertIn("_rt_set_rc", text, name)
            self.assertIn('exit "$_rc"', text, name)
            self.assertNotIn("trap - EXIT\n  extract_cleanup\n  msg_ok", text, name)
            self.assertNotIn("trap - EXIT\nextract_cleanup", text, name)

    def test_upgrade_from_uses_captured_installed_version(self):
        self.assertNotIn("--upgrade-from 6.0.4", self.ct)
        self.assertIn('--upgrade-from "$INSTALLED_RT_VERSION"', self.ct)
        capture = self.ct.index("/opt/rt6/lib/RT/Generated.pm")
        make_install = self.ct.index("make install", capture)
        self.assertLess(capture, make_install)
        # A database-upgrade failure must not be reported as success.
        self.assertIn("Database upgrade for ${APP} from", self.ct)

    def test_installer_bootstrap_keeps_guest_contract(self):
        # Heretek install scripts carry the repo URL default in the
        # header, before the FUNCTIONS_FILE_PATH source that injects the
        # helper library into the guest (misc/build.func exports it).
        # ct-style core/build.func loads would re-run host-side container
        # creation inside the guest and must not appear here.
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        self.assertLess(
            self.install.index("COMMUNITY_SCRIPTS_URL="),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("_cs_boot", self.install)
        self.assertNotIn("core/build.func", self.install)

    def test_apache_restart_not_enable_now_only(self):
        self.assertNotIn("enable --now apache2", self.install)
        enable = self.install.index("systemctl enable apache2")
        restart = self.install.index("systemctl restart apache2", enable)
        self.assertLess(enable, restart)

    def test_apache_enable_and_restart_failures_are_independent(self):
        # `enable && restart || error` (SC2015) would run the error branch
        # even when enable succeeded and restart failed, and would skip the
        # error branch entirely when restart succeeds after a failed enable
        # is masked by && short-circuit semantics in some shells. Each
        # command must guard its own failure with its own || branch.
        self.assertNotIn("systemctl enable apache2 &&", self.install)
        self.assertIn("systemctl enable apache2 || {", self.install)
        self.assertIn("systemctl restart apache2 || {", self.install)

    def test_installer_derives_container_ip(self):
        block = extract_web_domain_block(self.install)
        self.assertIn("hostname -I", block)
        self.assertIn("var_rt_web_domain", block)
        notes = " ".join(n.get("text", "") for n in self.json.get("notes", []))
        self.assertIn("container IP", notes)
        self.assertIn("defaults to the container IP", notes)


class RequestTrackerUpdateBehaviorTests(unittest.TestCase):
    """ct update_script: make-install failure must restart Apache."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.state_dir = root / "state"
        self.state_dir.mkdir()
        (self.state_dir / "apache").write_text("1\n", encoding="utf-8")
        self.log = root / "systemctl.log"
        self.log.write_text("", encoding="utf-8")

        for name, body in (
            ("systemctl", FAKE_SYSTEMCTL),
            ("curl", FAKE_CURL),
            ("sha256sum", FAKE_SHA256SUM),
            ("tar", FAKE_TAR),
        ):
            path = self.bin_dir / name
            path.write_text(body, encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IEXEC)

        preamble = (
            "#!/usr/bin/env bash\n"
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            'msg_info() { echo "INFO $*"; }\n'
            'msg_ok() { echo "OK $*"; }\n'
            'msg_warn() { echo "WARN $*" >&2; }\n'
            'msg_error() { echo "ERROR $*" >&2; }\n' + MAKE_STUB
        )
        func = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        rt6 = root / "rt6" / "sbin"
        rt6.mkdir(parents=True)
        server = rt6 / "rt-server.fcgi"
        server.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        server.chmod(server.stat().st_mode | stat.S_IEXEC)
        # Installed-version marker the updater reads before make install.
        lib_dir = root / "rt6" / "lib" / "RT"
        lib_dir.mkdir(parents=True)
        self.generated_pm = lib_dir / "Generated.pm"
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.4';\n",
            encoding="utf-8",
        )
        # Fake rt-setup-database: logs argv, rc via FAKE_SETUP_DB_RC.
        setup_db = rt6 / "rt-setup-database"
        setup_db.write_text(
            "#!/bin/sh\n"
            'echo "rt-setup-database $*" >> "$FAKE_LOG"\n'
            'exit "${FAKE_SETUP_DB_RC:-0}"\n',
            encoding="utf-8",
        )
        setup_db.chmod(setup_db.stat().st_mode | stat.S_IEXEC)
        func = func.replace("/opt/rt6", str(root / "rt6"))
        self.preamble = preamble
        self.func = func
        self.root = root
        self.driver = root / "driver.sh"
        self.driver.write_text(preamble + func + "\nupdate_script\n", encoding="utf-8")

    def run_update(self, stdin_data="", **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_STATE_DIR"] = str(self.state_dir)
        env["APP"] = "Request Tracker"
        for key, value in env_extra.items():
            env[key] = value
        return subprocess.run(
            ["bash", "-e", str(self.driver)],
            env=env,
            input=stdin_data,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def is_running(self):
        return (self.state_dir / "apache").read_text(encoding="utf-8").strip() == "1"

    def test_make_install_failure_restarts_apache(self):
        result = self.run_update(FAKE_MAKE_INSTALL_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.is_running(), "Apache must be restarted on failure")
        self.assertIn("systemctl start apache2", self.log.read_text(encoding="utf-8"))

    def test_make_install_failure_keeps_stopped_apache_stopped(self):
        # An operator who deliberately stopped Apache before updating must
        # not find it started again by a failed update: only the
        # pre-update running state is restored.
        (self.state_dir / "apache").write_text("0\n", encoding="utf-8")
        result = self.run_update(FAKE_MAKE_INSTALL_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(
            self.is_running(),
            "Apache was stopped before the update and must stay stopped",
        )
        self.assertNotIn(
            "systemctl start apache2", self.log.read_text(encoding="utf-8")
        )

    def test_successful_update_restarts_apache_with_mariadb_deps(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.is_running())
        log = self.log.read_text(encoding="utf-8")
        self.assertIn("systemctl restart apache2", log)
        self.assertIn(
            "rt-test-dependencies --install --with-mariadb --with-fastcgi", log
        )
        self.assertIn("rt-test-dependencies --with-mariadb --with-fastcgi", log)
        # The upgrade runs from the captured installed version (6.0.4 here).
        self.assertIn("--upgrade-from 6.0.4", log)
        self.assertIn("--force", log)
        self.assertFalse((self.root / "rt6" / "etc" / ".pending-upgrade-from").exists())

    def test_older_installed_version_drives_upgrade_from(self):
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.3';\n",
            encoding="utf-8",
        )
        result = self.run_update(stdin_data="y\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text(encoding="utf-8")
        self.assertIn("--upgrade-from 6.0.3", log)
        self.assertIn("--force", log)
        self.assertNotIn("--upgrade-from 6.0.4", log)

    def test_unreadable_installed_version_aborts_before_replacement(self):
        self.generated_pm.unlink()
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0)
        log = self.log.read_text(encoding="utf-8")
        # Nothing replaced and Apache never stopped.
        self.assertNotIn("make install", log)
        self.assertNotIn("systemctl stop apache2", log)
        self.assertTrue(self.is_running())

    def test_database_upgrade_failure_is_fatal_and_restarts_apache(self):
        result = self.run_update(FAKE_SETUP_DB_RC="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Updated successfully!", result.stdout)
        self.assertNotIn("Upgraded Request Tracker Database", result.stdout)
        self.assertTrue(self.is_running())
        self.assertIn("systemctl start apache2", self.log.read_text(encoding="utf-8"))

    def test_pending_upgrade_record_survives_failed_database_upgrade(self):
        # First attempt: binaries replaced, database upgrade fails. The
        # pending record keeps 6.0.3 even after Generated.pm reports the
        # target, so the retry still migrates from 6.0.3.
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.3';\n",
            encoding="utf-8",
        )
        pending = self.root / "rt6" / "etc" / ".pending-upgrade-from"
        first = self.run_update(stdin_data="y\n", FAKE_SETUP_DB_RC="1")
        self.assertNotEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertEqual(pending.read_text(encoding="utf-8"), "6.0.3\n")
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.4';\n",
            encoding="utf-8",
        )
        self.log.write_text("", encoding="utf-8")
        second = self.run_update(stdin_data="y\n")
        self.assertEqual(second.returncode, 0, second.stderr)
        log = self.log.read_text(encoding="utf-8")
        self.assertIn("--upgrade-from 6.0.3", log)
        self.assertFalse(pending.exists())

    def test_unconfirmed_actual_upgrade_aborts_before_database_step(self):
        # EOF at the confirmation prompt must abort BEFORE any binary is
        # replaced or Apache stopped (declining leaves the existing
        # installation intact), retain the pending record, and leave
        # Apache in its pre-update state.
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.3';\n",
            encoding="utf-8",
        )
        result = self.run_update(stdin_data="")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("not confirmed", result.stderr)
        log = self.log.read_text(encoding="utf-8")
        self.assertNotIn("rt-setup-database", log)
        self.assertNotIn("make install", log)
        self.assertNotIn("systemctl stop apache2", log)
        pending = self.root / "rt6" / "etc" / ".pending-upgrade-from"
        self.assertEqual(pending.read_text(encoding="utf-8"), "6.0.3\n")
        self.assertTrue(self.is_running())

    def test_declined_upgrade_leaves_installation_untouched(self):
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.3';\n",
            encoding="utf-8",
        )
        result = self.run_update(stdin_data="n\n")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        log = self.log.read_text(encoding="utf-8")
        self.assertNotIn("make install", log)
        self.assertNotIn("systemctl stop apache2", log)
        self.assertNotIn("rt-setup-database", log)
        self.assertTrue(self.is_running())

    def test_database_failure_requires_backup_restore_not_plain_rerun(self):
        # A partway upgrade may have committed DDL (implicit commit), so
        # a plain retry --upgrade-from replays it and fails forever. The
        # guidance must require restoring the pre-upgrade backup.
        self.generated_pm.write_text(
            "package RT::Generated;\nour $VERSION = '6.0.3';\n",
            encoding="utf-8",
        )
        result = self.run_update(stdin_data="y\n", FAKE_SETUP_DB_RC="1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        output = result.stdout + result.stderr
        self.assertIn("Restore the pre-upgrade database backup", output)
        self.assertIn("Do NOT simply re-run", output)
        self.assertNotIn(
            f"run: {self.root / 'rt6' / 'sbin' / 'rt-setup-database'}", output
        )
        pending = self.root / "rt6" / "etc" / ".pending-upgrade-from"
        self.assertEqual(pending.read_text(encoding="utf-8"), "6.0.3\n")

    def _driver_with_fake_on_exit(self):
        # Simulate catch_errors: framework on_exit installed as EXIT trap,
        # records the status it observes.
        preamble = (
            self.preamble
            + 'on_exit() { echo "on_exit:$?" >> "$FAKE_LOG"; }\n'
            + "trap 'on_exit' EXIT\n"
        )
        driver = self.root / "driver-onexit.sh"
        driver.write_text(preamble + self.func + "\nupdate_script\n", encoding="utf-8")
        return driver

    def run_alt_driver(self, driver, stdin_data="", **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_STATE_DIR"] = str(self.state_dir)
        env["APP"] = "Request Tracker"
        env.update(env_extra)
        return subprocess.run(
            ["bash", "-e", str(driver)],
            env=env,
            input=stdin_data,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_exit_trap_chains_on_exit_preserving_status(self):
        driver = self._driver_with_fake_on_exit()
        fail = self.run_alt_driver(driver, FAKE_MAKE_INSTALL_FAIL="1")
        self.assertNotEqual(fail.returncode, 0)
        self.assertIn("on_exit:1", self.log.read_text(encoding="utf-8"))
        ok = self.run_alt_driver(driver)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("on_exit:0", self.log.read_text(encoding="utf-8"))


FAKE_HOSTNAME = """#!/bin/sh
if [ "$1" = "-I" ]; then
  if [ -n "${FAKE_HOSTNAME_I+x}" ]; then
    printf '%s\\n' "$FAKE_HOSTNAME_I"
  else
    printf '%s\\n' "192.0.2.10 2001:db8::4"
  fi
fi
exit 0
"""


class RequestTrackerWebDomainTests(unittest.TestCase):
    """The RT_WEB_DOMAIN fallback block, run against a fake hostname."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        hostname = self.bin_dir / "hostname"
        hostname.write_text(FAKE_HOSTNAME, encoding="utf-8")
        hostname.chmod(hostname.stat().st_mode | stat.S_IEXEC)
        preamble = '#!/usr/bin/env bash\nmsg_warn() { echo "WARN $*" >&2; }\n'
        block = extract_web_domain_block(INSTALL_PATH.read_text(encoding="utf-8"))
        self.script = root / "webdomain.sh"
        self.script.write_text(
            preamble + block + "\nprintf '%s\\n' \"$RT_WEB_DOMAIN\"\n", encoding="utf-8"
        )

    def run_block(self, **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        for key in ("IP", "var_rt_web_domain"):
            env.pop(key, None)
        env.update(env_extra)
        result = subprocess.run(
            ["bash", str(self.script)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip().splitlines()[-1]

    def test_defaults_to_first_container_ipv4(self):
        self.assertEqual(self.run_block(), "192.0.2.10")

    def test_explicit_domain_wins(self):
        self.assertEqual(
            self.run_block(var_rt_web_domain="rt.example.com"), "rt.example.com"
        )

    def test_host_ip_env_wins_over_hostname(self):
        self.assertEqual(self.run_block(IP="198.51.100.7"), "198.51.100.7")

    def test_localhost_when_no_address(self):
        self.assertEqual(self.run_block(FAKE_HOSTNAME_I=""), "localhost")

    def test_ipv6_only_container_address_is_used(self):
        self.assertEqual(self.run_block(FAKE_HOSTNAME_I="2001:db8::4"), "2001:db8::4")

    def test_bracketed_ipv6_env_is_unwrapped_for_webdomain(self):
        self.assertEqual(
            self.run_block(var_rt_web_domain="[2001:db8::99]"), "2001:db8::99"
        )

    def test_invalid_colon_value_falls_back_to_localhost(self):
        self.assertEqual(self.run_block(var_rt_web_domain="bad:host!"), "localhost")

    def test_urls_bracket_ipv6_literals(self):
        install = INSTALL_PATH.read_text(encoding="utf-8")
        self.assertIn('RT_WEB_URL_HOST="[${RT_WEB_DOMAIN}]"', install)
        self.assertIn("WebBaseURL, 'http://${RT_WEB_URL_HOST}'", install)
        self.assertIn("ready at ${RT_WEB_URL_HOST}/", install)
        self.assertNotIn("ready at http://", install)


if __name__ == "__main__":
    unittest.main()
