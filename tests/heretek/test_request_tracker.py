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
        for pkg in ("cpanminus", "libmariadb-dev"):
            self.assertIn(pkg, self.install, f"installer must install {pkg}")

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
        func = func.replace("/opt/rt6", str(root / "rt6"))
        self.driver = root / "driver.sh"
        self.driver.write_text(preamble + func + "\nupdate_script\n", encoding="utf-8")

    def run_update(self, **env_extra):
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
        # /opt/rt6/sbin/rt-setup-database is absent in this harness, so the
        # upgrade step warns (non-fatal) and the script still restarts.
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.is_running())
        log = self.log.read_text(encoding="utf-8")
        self.assertIn("systemctl restart apache2", log)
        self.assertIn(
            "rt-test-dependencies --install --with-mariadb --with-fastcgi", log
        )
        self.assertIn("rt-test-dependencies --with-mariadb --with-fastcgi", log)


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


if __name__ == "__main__":
    unittest.main()
