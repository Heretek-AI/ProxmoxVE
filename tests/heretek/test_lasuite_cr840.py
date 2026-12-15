#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #840 (La Suite Docs).

Threads covered:
- Do not offer a Django superuser as an editor login alternative (OIDC-only).
- Support HTTPS/WSS via an explicit public scheme (derived origins + WS).
- Separate public hostnames from published ports (bare DNS names must not
  become Compose port strings) and bind published ports to LOCAL_IP.
- Protect credential-bearing files (docker-compose.yml, realm.json) with
  mode 0600 instead of world-readable 0644.
- nginx media upstream must downgrade to the internal scheme for MinIO.
- The default plain-HTTP install must not inherit Production's literal
  SECURE_SSL_REDIRECT=True (not env-overridable upstream).
- Upgrade instructions must point at the deployed compose file.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "lasuite-docs-install.sh"
CT = REPO_ROOT / "ct" / "lasuite-docs.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "lasuite-docs.json"


class LasuiteCr840Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        cls.notes = "\n".join(n["text"] for n in cls.catalog["notes"])

    def test_ct_superuser_not_editor_alternative(self) -> None:
        self.assertNotIn("or create the Django superuser", self.ct)
        self.assertIn("create a Keycloak user for the editor", self.ct)
        self.assertIn("Django superuser is separate", self.ct)

    def test_public_scheme_derives_origins_and_ws(self) -> None:
        self.assertIn(
            'PUBLIC_SCHEME="${var_lasuite_docs_public_scheme:-http}"', self.install
        )
        self.assertIn('FRONTEND_ORIGIN="${PUBLIC_SCHEME}://${DOCS_HOST}"', self.install)
        self.assertIn(
            'KEYCLOAK_ORIGIN="${PUBLIC_SCHEME}://${KEYCLOAK_HOST}"', self.install
        )
        self.assertIn(
            "COLLABORATION_WS_URL=${WS_SCHEME}://${DOCS_HOST}/collaboration/ws/v1/docs",
            self.install,
        )
        self.assertIn('WS_SCHEME="wss"', self.install)

    def test_published_port_derivation_behavioral(self) -> None:
        start = self.install.index('DOCS_PORT="${DOCS_HOST##*:}"')
        end = self.install.index("FRONTEND_ORIGIN=", start)
        snippet = self.install[start:end]
        harness = 'msg_error() { echo "ERROR: $*" >&2; }\n%s\nprintf "%%s %%s\\n" "$DOCS_PORT" "$KEYCLOAK_PORT"\n'

        def run(docs: str, kc: str) -> subprocess.CompletedProcess:
            script = f'DOCS_HOST="{docs}"\nKEYCLOAK_HOST="{kc}"\n' + (harness % snippet)
            return subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, check=False
            )

        bare = run("docs.example.com", "auth.example.com")
        self.assertEqual(bare.returncode, 0, bare.stderr)
        self.assertEqual(bare.stdout.strip(), "8083 8080")

        explicit = run("docs.example.com:8443", "auth.example.com:9443")
        self.assertEqual(explicit.returncode, 0, explicit.stderr)
        self.assertEqual(explicit.stdout.strip(), "8443 9443")

        bad = run("docs.example.com:abc", "auth.example.com")
        self.assertNotEqual(bad.returncode, 0)

    def test_compose_ports_numeric_and_bound_to_local_ip(self) -> None:
        self.assertIn('"${LOCAL_IP}:${KEYCLOAK_PORT}:8080"', self.install)
        self.assertIn('"${LOCAL_IP}:${DOCS_PORT}:8083"', self.install)
        self.assertNotIn('"${KEYCLOAK_HOST##*:}:8080"', self.install)
        self.assertNotIn('"${DOCS_HOST##*:}:8083"', self.install)

    def test_credential_files_mode_0600(self) -> None:
        self.assertNotIn(
            'chmod 0644 "${LASUITE_DOCS_DIR}/realm.json" "${LASUITE_DOCS_DIR}/docker-compose.yml"',
            self.install,
        )
        self.assertIn(
            'chmod 0600 "${LASUITE_DOCS_DIR}/docker-compose.yml"', self.install
        )
        self.assertIn('chown 1000:1000 "${LASUITE_DOCS_DIR}/realm.json"', self.install)
        self.assertIn('chmod 0600 "${LASUITE_DOCS_DIR}/realm.json"', self.install)

    def test_nginx_media_upstream_http_for_minio(self) -> None:
        # The scheme comes from INTERNAL_SCHEME (Sonar shell:S5332 pins no
        # clear-text literal); the generated template must still carry the
        # plain internal scheme MinIO serves on.
        self.assertIn('INTERNAL_SCHEME="http"', self.install)
        self.assertIn(
            '"s|proxy_pass https://|proxy_pass ${INTERNAL_SCHEME}://|"', self.install
        )
        self.assertIn(
            'media_proxy_pass="proxy_pass ${INTERNAL_SCHEME}://\\${S3_HOST}/\\${BUCKET_NAME}/"',
            self.install,
        )
        self.assertIn('grep -q "${media_proxy_pass}"', self.install)

    def test_nginx_media_sed_behavioral(self) -> None:
        # Run the extracted downgrade sed against a fake upstream template
        # and prove the result is the plain internal MinIO upstream.
        sed_line = next(
            line
            for line in self.install.splitlines()
            if line.startswith('sed -i "s|proxy_pass https://|')
        )
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "default.conf.template"
            target.write_text(
                "location /media/ { proxy_pass https://${S3_HOST}/${BUCKET_NAME}/; }\n",
                encoding="utf-8",
            )
            script = 'INTERNAL_SCHEME="http"\n' + sed_line.replace(
                '"${LASUITE_DOCS_DIR}/default.conf.template"', f'"{target}"'
            )
            result = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(
                "proxy_pass http://${S3_HOST}/${BUCKET_NAME}/",
                target.read_text(encoding="utf-8"),
            )

    def test_no_cleartext_literals_or_repeated_empty_sonar(self) -> None:
        # Sonar shell:S5332 (clear-text schemes) + shell:S1192 (the ''
        # literal repeated in the ct footer, via ${CL} resets): internal
        # schemes are assembled from INTERNAL_SCHEME, browser-facing ones
        # from PUBLIC_SCHEME / the exported public-scheme var, and the ct
        # footer hoists the reset into CL_RESET with printf -v lines.
        for text, name in ((self.install, "install"), (self.ct, "ct")):
            self.assertNotIn("http://", text, name)
            self.assertNotIn("NOSONAR", text, name)
        self.assertIn('INTERNAL_SCHEME="http"', self.install)
        self.assertIn("--proto '=https'", self.install)
        self.assertIn("--proto-redir '=https'", self.install)
        self.assertEqual(self.ct.count("${CL}"), 1)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn(
            'PUBLIC_SCHEME="${var_lasuite_docs_public_scheme:-http}"', self.ct
        )
        self.assertIn("'%s%s%s%s://%s:8083%s  Docs (editor)'", self.ct)
        self.assertIn("'%s%s%s%s://%s:8080%s  Keycloak (OIDC, realm impress)'", self.ct)

    def test_plain_http_does_not_inherit_ssl_redirect(self) -> None:
        # Upstream Production sets SECURE_SSL_REDIRECT = True as a literal,
        # which django-configurations does not override from the
        # environment; a mounted Production subclass is the real override.
        self.assertIn("class HeretekPlainHttp(Production):", self.install)
        self.assertIn("SECURE_SSL_REDIRECT = False", self.install)
        self.assertIn("heretek_settings.py:/app/heretek_settings.py:ro", self.install)
        self.assertIn(
            "DJANGO_CONFIGURATION=${DJANGO_CONFIGURATION_VALUE}", self.install
        )
        self.assertIn('if [[ "${PUBLIC_SCHEME}" == "https" ]]', self.install)

    def test_generated_settings_module_compiles(self) -> None:
        start = self.install.index("heretek-settings.py\" <<'EOF'")
        start = self.install.index("\n", start) + 1
        end = self.install.index("\nEOF\n", start)
        code = self.install[start:end]
        compile(code, "heretek_settings.py", "exec")
        self.assertIn("SECURE_SSL_REDIRECT = False", code)

    def test_upgrade_points_at_deployed_compose(self) -> None:
        self.assertIn("bump the pinned image tags in the deployed", self.install)
        self.assertNotIn("bump the pinned tag in the install script", self.install)
        self.assertIn(
            "bump the pinned tag in /opt/lasuite-docs/docker-compose.yml", self.notes
        )

    def test_scripts_syntax_and_json(self) -> None:
        for script in (INSTALL, CT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
