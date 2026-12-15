#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #741 (rTorrent).

Covers the 12 unresolved threads:
- updater copies share/ CONTENTS (no share/share nesting);
- updater leaves /etc/apache2/.htpasswd-rutorrent untouched (never
  installs it 0644 over the live 0640 file);
- /downloads + rtorrent home owned by rtorrent:rtorrent in BOTH the
  installer and updater (www-data ownership removed rtorrent's write
  access to existing 0644 downloads);
- every post-stop mutation in the updater is guarded and restarts
  services on failure (restore_prev_and_restart helper); the version
  marker write is guarded;
- the previous tree (prevdir) is retained until `systemctl start`
  succeeds and restored on startup failure;
- JSON + ct comment document propagating a bumped pin to an existing
  container's ~/.rtorrent-pin;
- generated .rtorrent.rc uses rTorrent 0.9.8 command names
  (network.port_random.set, network.scgi.open_port, log.open_file
  with name+path), keeps TLS verification on (= 1), and enables
  system.daemon so the service needs no terminal;
- htpasswd is staged in a 0600 mktemp file and published only after
  validation (no incomplete final file on failure);
- the creds file is staged+validated in a 0600 mktemp file and
  published BEFORE the htpasswd hash, so a creds-write failure can
  never leave a valid hash with no saved password that a retry
  then skips (PRRT_kwDOT3k7I87EUtpV/EUtpg round 2); the installer
  header carries the Heretek COMMUNITY_SCRIPTS_URL default next to
  the documented guest FUNCTIONS_FILE_PATH exception;
- apache2 is restarted (not just enabled --now) so the vhost/PHP
  config installed after the package started it actually loads.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "rtorrent.sh"
INSTALL_PATH = REPO_ROOT / "install" / "rtorrent-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "rtorrent.json"


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class RtorrentCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = _read(CT_PATH)
        cls.install = _read(INSTALL_PATH)

    def test_share_contents_copied_not_nested(self):
        self.assertIn('"${install_dir}/share/."', self.ct)
        self.assertNotIn('cp -a "${install_dir}/share" "${stage}', self.ct)
        # Functional probe: old pattern nests, new pattern does not.
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "live" / "share" / "sub").mkdir(parents=True)
            (root / "live" / "share" / "sub" / "settings.json").write_text(
                "{}", encoding="utf-8"
            )
            (root / "stage" / "share").mkdir(parents=True)
            subprocess.run(
                [
                    "bash",
                    "-c",
                    'cp -a "$1/share/." "$2/share/"',
                    "probe",
                    str(root / "live"),
                    str(root / "stage"),
                ],
                check=True,
            )
            self.assertTrue(
                (root / "stage" / "share" / "sub" / "settings.json").exists()
            )
            self.assertFalse((root / "stage" / "share" / "share").exists())

    def test_updater_leaves_live_htpasswd_untouched(self):
        self.assertNotIn("-m 0644", self.ct)
        self.assertNotIn(
            'install -m 0644 "${install_dir}/.htpasswd-rutorrent"'
            " /etc/apache2/.htpasswd-rutorrent",
            self.ct,
        )
        self.assertIn('rm -f "${install_dir}/.htpasswd-rutorrent"', self.ct)

    def test_downloads_owned_by_rtorrent_in_both_scripts(self):
        for text in (self.ct, self.install):
            self.assertNotRegex(text, r"www-data:rtorrent[^\n]*/downloads")
            self.assertRegex(text, r"chown -R rtorrent:rtorrent[^\n]*/downloads")

    def test_post_stop_failures_guarded_and_restart(self):
        self.assertIn("restore_prev_and_restart() {", self.ct)
        self.assertIn("systemctl start rtorrent apache2 || true", self.ct)
        # Version-marker write is guarded, not bare.
        self.assertIn(
            'if ! printf \'%s\\n\' "${previous_version}" >"${version_file}"; then',
            self.ct,
        )
        # No unguarded marker/rm/mv left in the stopped-services segment:
        # every mv of the trees and the stage rm sits in an if ! guard
        # or inside the helper (which itself is only called guarded-off).
        for needle in (
            'if ! mv "${install_dir}" "${prevdir}/tree"; then',
            'if ! mv "${stage}/ruTorrent-${release#v}" "${install_dir}"; then',
            'if ! rm -rf "${stage}"; then',
        ):
            self.assertIn(needle, self.ct)

    def test_prev_tree_retained_until_startup_succeeds(self):
        start_idx = self.ct.index("systemctl start rtorrent apache2; then")
        # The pre-startup rm of prevdir must be gone; the remaining
        # prevdir removal after successful start comes after it.
        after_start = self.ct[start_idx:]
        self.assertIn('if ! rm -rf "${prevdir}"; then', after_start)
        self.assertLess(
            self.ct.index('msg_ok "Started Services"'),
            self.ct.index('if ! rm -rf "${prevdir}"; then', start_idx),
        )
        # Startup failure restores via the helper.
        self.assertIn(
            "previous installation restored and restart attempted",
            self.ct,
        )

    def test_pin_propagation_documented(self):
        self.assertIn("~/.rtorrent-pin", self.ct)
        self.assertIn("> ~/.rtorrent-pin", self.ct)
        catalog = json.loads(_read(JSON_PATH))
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("~/.rtorrent-pin", notes)
        self.assertIn("> ~/.rtorrent-pin", notes)

    def test_rc_uses_rtorrent_098_commands(self):
        for good in (
            "network.port_random.set = no",
            "network.scgi.open_port = 127.0.0.1:5000",
            'log.open_file = "rtorrent", /home/rtorrent/rtorrent.log',
            "system.daemon.set = true",
            "network.http.ssl_verify_peer.set = 1",
            "network.http.ssl_verify_host.set = 1",
        ):
            self.assertIn(good, self.install)
        # Only non-comment lines matter (the rc heredoc is commented
        # with the spellings that must NOT be used).
        active = "\n".join(
            line
            for line in self.install.splitlines()
            if not line.lstrip().startswith("#")
        )
        for bad in (
            "network.port_range.open_random.set",
            "network.scgi.open_port.set",
            "log.open_file.flush",
            "network.http.ssl_verify_peer.set = 0",
            "network.http.ssl_verify_host.set = 0",
        ):
            self.assertNotIn(bad, active)

    def test_htpasswd_staged_and_validated_before_publish(self):
        self.assertNotIn(
            'htpasswd -nb admin "${RTORRENT_PASSWORD}" '
            ">/etc/apache2/.htpasswd-rutorrent",
            self.install,
        )
        self.assertIn(
            "mktemp /etc/apache2/.htpasswd-rutorrent.XXXXXX",
            self.install,
        )
        self.assertIn("grep -q '^admin:'", self.install)
        self.assertIn(
            'mv "${htpasswd_tmp}" /etc/apache2/.htpasswd-rutorrent',
            self.install,
        )
        self.assertIn('chmod 0640 "${htpasswd_tmp}"', self.install)

    def test_installer_bootstrap_header(self):
        # PRRT_kwDOT3k7I87EUtpV: the installer carried no
        # COMMUNITY_SCRIPTS_URL default. Like the trailarr installer
        # it keeps the guest FUNCTIONS_FILE_PATH load (host-side core
        # build functions must not be sourced in the guest) but now
        # with the Heretek default documented next to it.
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            header,
        )
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("core/build.func", self.install)
        # The repository guidance itself must record the installer
        # exception (PRRT_kwDOT3k7I87EUtpV round 2) instead of stating
        # the fixed-three-lines rule for installers unqualified.
        agents = _read(REPO_ROOT / "AGENTS.md")
        self.assertIn("`install/<app>-install.sh` exception", agents)
        self.assertIn("must not be sourced in the guest", agents)

    def test_creds_saved_before_hash_published(self):
        # PRRT_kwDOT3k7I87EUtpg: the creds file must be staged and
        # published BEFORE the htpasswd hash, so a creds-write
        # failure cannot leave a valid hash (which makes the
        # existence check skip auth setup on retry) with no saved
        # password.
        creds_stage = self.install.index('mktemp "${HOME}/rtorrent.creds.XXXXXX"')
        creds_publish = self.install.index('mv "${creds_tmp}" "${HOME}/rtorrent.creds"')
        hash_stage = self.install.index(
            "mktemp /etc/apache2/.htpasswd-rutorrent.XXXXXX"
        )
        hash_publish = self.install.index(
            'mv "${htpasswd_tmp}" /etc/apache2/.htpasswd-rutorrent'
        )
        self.assertLess(creds_stage, creds_publish)
        self.assertLess(creds_publish, hash_stage)
        self.assertLess(hash_stage, hash_publish)
        # Creds staging is restrictive and validated against the
        # generated password before publishing.
        self.assertIn('chmod 0600 "${creds_tmp}"', self.install)
        self.assertIn('chmod 0600 "${HOME}/rtorrent.creds"', self.install)
        self.assertIn("password: ${RTORRENT_PASSWORD}", self.install)
        # No direct write to the final creds path remains.
        self.assertNotIn(
            'printf \'rtorrent (ruTorrent web UI):\\n  username: admin\\n  password: %s\\n\' "${RTORRENT_PASSWORD}" >"${HOME}/rtorrent.creds"',
            self.install,
        )
        # Existing credentials are preserved: generation only runs
        # when no htpasswd file exists yet.
        self.assertIn(
            "if [[ ! -f /etc/apache2/.htpasswd-rutorrent ]]; then", self.install
        )

    def test_apache_restarted_after_vhost_install(self):
        self.assertIn("systemctl enable -q --now rtorrent", self.install)
        self.assertIn("systemctl enable -q apache2", self.install)
        self.assertIn("systemctl restart apache2", self.install)
        self.assertNotIn("systemctl enable -q --now rtorrent apache2", self.install)


if __name__ == "__main__":
    unittest.main()
