#!/usr/bin/env python3
"""Metadata and validator coverage for the Artlite LXC installer.

Covers ct/artlite.sh host preflight (amd64 + exactly one XDNA 2 accel node,
loopback-by-default bind validation, opt-in seeding flag), the install
script's tap/source branch and service unit, and the frontend catalog entry.
No Proxmox host, NPU, or network is required.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "artlite.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "artlite-install.sh"
CATALOG_PATH = REPO_ROOT / "frontend" / "public" / "json" / "artlite.json"
SHELLCHECK = "/tmp/sc-extract/shellcheck-v0.12.0/shellcheck"


def run_bash(body: str, env: dict | None = None) -> subprocess.CompletedProcess:
    # Drop every inherited ARTLITE_* variable first: ambient caller config
    # (e.g. an exported ARTLITE_ALLOW_LAN=yes) must not change outcomes.
    # The explicit env argument below can still set any variable it needs.
    full_env = {k: v for k, v in os.environ.items() if not k.startswith("ARTLITE_")}
    full_env.update(
        {
            "ARTLITE_TEST_STUB_FUNCTIONS": "1",
            "COMMUNITY_SCRIPTS_CORE_DIR": "/nonexistent-core",
        }
    )
    if env:
        full_env.update(env)
    # Absolute bash path so tests may restrict PATH (e.g. hide pveversion)
    # without breaking the interpreter lookup itself.
    bash = shutil.which("bash") or "/bin/bash"
    return subprocess.run(
        [bash, "-c", body],
        capture_output=True,
        text=True,
        env=full_env,
        timeout=60,
    )


def restricted_path_with(*tools: str) -> tuple[tempfile.TemporaryDirectory, str]:
    """Temp dir exposing only the named tools (by symlink) as PATH."""
    td = tempfile.TemporaryDirectory()
    for tool in tools:
        exe = shutil.which(tool)
        assert exe is not None, f"required tool not found: {tool}"
        (Path(td.name) / tool).symlink_to(exe)
    return td, td.name


# systemd src/basic/env-file.c DOUBLE_QUOTE_VALUE_ESCAPE unescapes only
# SHELL_NEED_ESCAPE (" \ ` $): the backslash is dropped for those, kept
# for any other char (escaped newline dropped entirely).
_SYSTEMD_SHELL_NEED_ESCAPE = '"\\`$'


def systemd_double_quoted_value(raw: str) -> str:
    """Decode a double-quoted EnvironmentFile value per env-file.c."""
    if len(raw) < 2 or not (raw.startswith('"') and raw.endswith('"')):
        raise AssertionError(f"expected double-quoted value, got {raw!r}")
    inner = raw[1:-1]
    out: list[str] = []
    i = 0
    while i < len(inner):
        c = inner[i]
        if c == "\\" and i + 1 < len(inner):
            nxt = inner[i + 1]
            if nxt in _SYSTEMD_SHELL_NEED_ESCAPE:
                out.append(nxt)
            elif nxt == "\n":
                pass
            else:
                out.append("\\" + nxt)
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def stub_ct() -> str:
    # Source the ct script with core functions stubbed out, so only the
    # Heretek validators and preflight helpers are defined.
    return (
        "header_info() { :; }; variables() { :; }; color() { :; }; "
        'catch_errors() { :; }; curl() { return 1; }; msg_ok() { printf "OK:%s\\n" "$*"; }; '
        'msg_error() { printf "ERR:%s\\n" "$*" >&2; }; '
        f'source "{CT_SCRIPT}"\n'
    )


class CatalogTests(unittest.TestCase):
    def metadata(self) -> dict:
        self.assertTrue(CATALOG_PATH.is_file(), f"missing catalog: {CATALOG_PATH}")
        return json.loads(CATALOG_PATH.read_text(encoding="utf-8"))

    def test_catalog_shape_and_resources(self):
        data = self.metadata()
        self.assertEqual(data["slug"], "artlite")
        self.assertEqual(data["type"], "ct")
        self.assertEqual(data["categories"], [20])
        self.assertFalse(data["privileged"])
        self.assertTrue(data["updateable"])
        self.assertEqual(data["interface_port"], 8080)
        self.assertEqual(data["config_path"], "/opt/artlite/artlite.env")
        self.assertEqual(
            data["default_credentials"], {"username": None, "password": None}
        )
        method = data["install_methods"][0]
        self.assertEqual(method["script"], "ct/artlite.sh")
        res = method["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (4, 16384, 32))
        self.assertEqual(res["os"], "Debian")
        self.assertEqual(res["version"], "13")
        self.assertTrue(CT_SCRIPT.is_file())
        self.assertTrue(INSTALL_SCRIPT.is_file())

    def test_catalog_matches_ct_defaults(self):
        data = self.metadata()
        res = data["install_methods"][0]["resources"]
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        for key, var in (("cpu", "var_cpu"), ("ram", "var_ram"), ("hdd", "var_disk")):
            m = re.search(rf'{var}="\$\{{{var}:-([0-9]+)\}}"', ct_text)
            self.assertIsNotNone(m, var)
            self.assertEqual(res[key], int(m.group(1)), var)
        self.assertIn('var_os="${var_os:-debian}"', ct_text)
        self.assertIn('var_version="${var_version:-13}"', ct_text)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', ct_text)

    def test_passthrough_uses_pct_reboot_not_restart(self):
        # Regression (PRRT...pX): `pct restart` is not a pct command; the
        # documented host step must say `pct reboot <CTID>` in both the ct
        # script and the catalog.
        ct_text = CT_SCRIPT.read_text(encoding="utf-8")
        cat_text = CATALOG_PATH.read_text(encoding="utf-8")
        for text in (ct_text, cat_text):
            self.assertNotIn("pct restart", text)
        self.assertIn("pct reboot <CTID>", ct_text)
        self.assertIn("pct reboot <CTID>", cat_text)

    def test_catalog_documents_memlock_cap(self):
        # Regression (PRRT...pl): LimitMEMLOCK=infinity must not be
        # documented as guaranteeing unlimited locked memory in LXC.
        text = CATALOG_PATH.read_text(encoding="utf-8").lower()
        self.assertIn("hard rlimit_memlock", text)
        self.assertIn("lxc.prlimit.memlock", text)

    def test_catalog_documents_passthrough_and_loopback(self):
        data = self.metadata()
        text = (
            data["description"]
            + " "
            + " ".join(n["text"] for n in data.get("notes", []))
        ).lower()
        for fragment in (
            "accel0",
            "gid=992",
            "manual",
            "loopback",
            "no api key",
            "router",
        ):
            self.assertIn(fragment, text)

    def test_no_credentials_or_local_paths(self):
        raw = CATALOG_PATH.read_text(encoding="utf-8")
        install_raw = INSTALL_SCRIPT.read_text(encoding="utf-8")
        for bad in ("/home/", "/Users/", "C:\\"):
            self.assertNotIn(bad, raw)
            self.assertNotIn(bad, install_raw)


class CtScriptTests(unittest.TestCase):
    def test_first_three_lines_fixed(self):
        lines = CT_SCRIPT.read_text(encoding="utf-8").splitlines()[:3]
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("core/build.func", lines[2])

    def test_preflight_requires_pveversion(self):
        # PATH exposes only sed, so pveversion lookup fails deterministically
        # even when unittest itself runs on a Proxmox VE host.
        td, path = restricted_path_with("sed")
        with td:
            r = run_bash(stub_ct() + "artlite_preflight", env={"PATH": path})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("pveversion", r.stderr + r.stdout)

    def test_preflight_requires_accel_node(self):
        # Fake host root without any accel node: PATH stub for pveversion/dpkg.
        body = (
            'pveversion() { :; }; dpkg() { printf "amd64\\n"; }; '
            + stub_ct()
            + 'ARTLITE_HOST_ROOT="$(mktemp -d)"; mkdir -p "$ARTLITE_HOST_ROOT/dev/accel"; '
            'ARTLITE_DEVICE="$ARTLITE_HOST_ROOT/dev/accel/accel0"; artlite_preflight'
        )
        r = run_bash(body)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("accel", (r.stderr + r.stdout).lower())
        self.assertIn("gid=992", r.stderr + r.stdout)

    def test_preflight_passes_with_one_node(self):
        body = (
            'pveversion() { :; }; dpkg() { printf "amd64\\n"; }; '
            + stub_ct()
            + 'ARTLITE_HOST_ROOT="$(mktemp -d)"; mkdir -p "$ARTLITE_HOST_ROOT/dev/accel"; '
            'touch "$ARTLITE_HOST_ROOT/dev/accel/accel0"; '
            'ARTLITE_DEVICE="$ARTLITE_HOST_ROOT/dev/accel/accel0"; artlite_preflight'
        )
        r = run_bash(body)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_preflight_rejects_two_nodes(self):
        body = (
            'pveversion() { :; }; dpkg() { printf "amd64\\n"; }; '
            + stub_ct()
            + 'ARTLITE_HOST_ROOT="$(mktemp -d)"; mkdir -p "$ARTLITE_HOST_ROOT/dev/accel"; '
            'touch "$ARTLITE_HOST_ROOT/dev/accel/accel0" "$ARTLITE_HOST_ROOT/dev/accel/accel1"; '
            'ARTLITE_DEVICE="$ARTLITE_HOST_ROOT/dev/accel/accel0"; artlite_preflight'
        )
        r = run_bash(body)
        self.assertNotEqual(r.returncode, 0)

    def test_bind_and_port_validators(self):
        body = stub_ct() + (
            "artlite_validate_inputs 127.0.0.1 ARTLITE_BIND && "
            "artlite_validate_inputs 8080 ARTLITE_PORT && "
            "artlite_validate_inputs yes ARTLITE_SEED_MODELS; "
            "echo rc=$?"
        )
        r = run_bash(body)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("rc=0", r.stdout)
        body_bad = (
            stub_ct() + "artlite_validate_inputs 999.1.1.1 ARTLITE_BIND; echo rc=$?"
        )
        r2 = run_bash(body_bad)
        self.assertIn("rc=1", r2.stdout)
        body_port = stub_ct() + "artlite_validate_inputs 70000 ARTLITE_PORT; echo rc=$?"
        r3 = run_bash(body_port)
        self.assertIn("rc=1", r3.stdout)

    def test_incontainer_update_skips_host_preflight(self):
        # Mirror core start(): inside a container it dispatches
        # update_script and exits, where pveversion is absent. The host
        # preflight must not run (and fail) before that dispatch.
        td, path = restricted_path_with("sed")
        with td:
            body = (
                "header_info() { :; }; variables() { :; }; color() { :; }; "
                "catch_errors() { :; }; curl() { return 1; }; "
                'msg_ok() { printf "OK:%s\\n" "$*"; }; '
                'msg_error() { printf "ERR:%s\\n" "$*" >&2; }; '
                "check_container_storage() { :; }; check_container_resources() { :; }; "
                'STD=""; start() { printf "START_DISPATCH\\n"; update_script; }; '
                'build_container() { printf "BUILD_RAN\\n"; }; description() { :; }; '
                "unset ARTLITE_TEST_STUB_FUNCTIONS; "
                f'source "{CT_SCRIPT}"\n'
            )
            r = run_bash(body, env={"PATH": path})
        self.assertIn("START_DISPATCH", r.stdout)
        self.assertNotIn("BUILD_RAN", r.stdout)
        self.assertNotIn("pveversion", r.stderr + r.stdout)

    def test_update_script_uses_generated_updater(self):
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("/usr/local/bin/artlite-update", text)
        self.assertIn("function update_script()", text)


class InstallScriptTests(unittest.TestCase):
    def validators(self) -> str:
        return f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'

    def test_install_validators_default_loopback(self):
        r = run_bash(self.validators() + "artlite_validate_inputs; echo rc=$?")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("rc=0", r.stdout)

    def test_install_rejects_lan_bind_without_opt_in(self):
        r = run_bash(
            self.validators()
            + "export ARTLITE_BIND=192.168.1.10; artlite_validate_inputs; echo rc=$?"
        )
        self.assertIn("rc=1", r.stdout)
        r2 = run_bash(
            self.validators()
            + "export ARTLITE_BIND=192.168.1.10 ARTLITE_ALLOW_LAN=yes; artlite_validate_inputs; echo rc=$?"
        )
        self.assertIn("rc=0", r2.stdout)

    def test_run_bash_clears_inherited_artlite_env(self):
        # Regression: an inherited ARTLITE_ALLOW_LAN=yes used to leak into
        # run_bash and flip the LAN rejection below to rc=0.
        with mock.patch.dict(
            os.environ,
            {"ARTLITE_ALLOW_LAN": "yes", "ARTLITE_BIND": "192.168.1.10"},
        ):
            r = run_bash(
                self.validators()
                + "export ARTLITE_BIND=192.168.1.10; artlite_validate_inputs; echo rc=$?"
            )
        self.assertIn("rc=1", r.stdout)

    def test_resolve_source_ref_latest_and_pinned(self):
        # "latest" has no upstream ref; it must resolve to origin/HEAD,
        # while an explicit ref passes through unchanged.
        with tempfile.TemporaryDirectory() as td:
            body = (
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f'd="{td}"; '
                'git init -q -b main "$d/origin-src" && '
                'printf x > "$d/origin-src/f" && '
                'git -C "$d/origin-src" -c user.email=a@b.c -c user.name=t add f && '
                'git -C "$d/origin-src" -c user.email=a@b.c -c user.name=t commit -qm init && '
                'git clone -q "$d/origin-src" "$d/clone" && '
                'sha="$(git -C "$d/clone" rev-parse HEAD)"; '
                'resolved="$(artlite_resolve_source_ref "$d/clone" latest)"; '
                'pinned="$(artlite_resolve_source_ref "$d/clone" abc123)"; '
                'echo "resolved=$resolved"; echo "sha=$sha"; echo "pinned=$pinned"'
            )
            r = run_bash(body)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        resolved = next(
            (
                ln.split("=", 1)[1]
                for ln in r.stdout.splitlines()
                if ln.startswith("resolved=")
            ),
            "",
        )
        sha = next(
            (
                ln.split("=", 1)[1]
                for ln in r.stdout.splitlines()
                if ln.startswith("sha=")
            ),
            "",
        )
        self.assertTrue(sha)
        self.assertEqual(resolved, sha)
        self.assertIn("pinned=abc123", r.stdout)

    def test_env_persistence_quotes_spaces_for_both_readers(self):
        # Regression (PRRT...pe, PRRT..ESoE8): a spaced ARTLITE_SRC_DIR
        # persisted unquoted broke bash `source` (updater) AND systemd
        # EnvironmentFile=. Persisted double-quoted with \ " $ ` escaped
        # must round-trip through BOTH readers: bash `source`, and
        # systemd's DOUBLE_QUOTE_VALUE parser (env-file.c), simulated by
        # systemd_double_quoted_value. The ANSI-C $'...' form printf %q
        # emits is NOT used: systemd cannot parse it.
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "artlite.env"
            spaced = "/opt/my dir/$src"
            body = (
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f"ARTLITE_SRC_DIR='{spaced}'; ARTLITE_ENV_FILE='{env_file}'; artlite_write_env"
            )
            r = run_bash(body)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            text = env_file.read_text(encoding="utf-8")
            self.assertNotIn("$'", text)
            lines = dict(ln.split("=", 1) for ln in text.splitlines() if "=" in ln)
            raw = lines["ARTLITE_SRC_DIR"]
            self.assertTrue(raw.startswith('"') and raw.endswith('"'), raw)
            self.assertIn("\\$", raw)  # $src escaped inside double quotes
            # bash round-trip (the updater sources this file)
            r2 = run_bash(f'source "{env_file}"; printf "%s" "$ARTLITE_SRC_DIR"')
            self.assertEqual(r2.stdout, spaced, r2.stderr)
            # systemd DOUBLE_QUOTE_VALUE round-trip (env-file.c)
            self.assertEqual(systemd_double_quoted_value(raw), spaced)
            # Every persisted value uses the double-quoted form, so a
            # spaced value carries no bare (unquoted) space for either
            # reader to split on.
            for key, val in lines.items():
                self.assertTrue(
                    val.startswith('"') and val.endswith('"'), f"{key}={val!r}"
                )

    def test_env_persistence_quotes_unicode_dir_independent_of_locale(self):
        # Regression (PRRT..ESoE8): LC_ALL=C printf %q emitted
        # $'/srv/mod\303\250les' for a Unicode dir. Bash decodes that,
        # but systemd's EnvironmentFile parser does not decode ANSI-C
        # quoting and produced a mangled path. The value must persist as
        # literal UTF-8 inside double quotes so both readers round-trip
        # it identically regardless of installer locale.
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "artlite.env"
            unicode_dir = "/srv/mod\u00e8les"
            body = (
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f"ARTLITE_MODELS_DIR='{unicode_dir}'; ARTLITE_ENV_FILE='{env_file}'; artlite_write_env"
            )
            r = run_bash(body, env={"LC_ALL": "C"})
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            text = env_file.read_text(encoding="utf-8")
            self.assertNotIn("$'", text)
            self.assertNotIn("\\303", text)  # no %q octal escape form
            lines = dict(ln.split("=", 1) for ln in text.splitlines() if "=" in ln)
            raw = lines["ARTLITE_MODELS_DIR"]
            self.assertIn("mod\u00e8les", raw)
            # bash round-trip under the same C locale
            r2 = run_bash(
                f'source "{env_file}"; printf "%s" "$ARTLITE_MODELS_DIR"',
                env={"LC_ALL": "C"},
            )
            self.assertEqual(r2.stdout, unicode_dir, r2.stderr)
            # systemd DOUBLE_QUOTE_VALUE round-trip (env-file.c)
            self.assertEqual(systemd_double_quoted_value(raw), unicode_dir)

    def test_env_persistence_roundtrips_allow_lan_yes(self):
        # Regression (PRRT..ESoFI): merely mentioning ARTLITE_ALLOW_LAN
        # somewhere in the installer does not prove it is persisted. If
        # artlite_write_env dropped the key, validation would accept a
        # LAN bind but artlite-check-bind (defaulting the missing opt-in
        # to no) would reject service startup. Writing with yes must
        # restore yes when the written file is loaded.
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "artlite.env"
            body = (
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f"ARTLITE_ALLOW_LAN=yes; ARTLITE_ENV_FILE='{env_file}'; artlite_write_env"
            )
            r = run_bash(body)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            # run_bash strips inherited ARTLITE_* vars, so `yes` here can
            # only come from the written file.
            r2 = run_bash(f'source "{env_file}"; printf "%s" "$ARTLITE_ALLOW_LAN"')
            self.assertEqual(r2.stdout, "yes", r2.stderr)
            lines = dict(
                ln.split("=", 1)
                for ln in env_file.read_text(encoding="utf-8").splitlines()
                if "=" in ln
            )
            self.assertEqual(
                systemd_double_quoted_value(lines["ARTLITE_ALLOW_LAN"]), "yes"
            )

    def test_warn_memlock_flags_finite_hard_limit(self):
        # Regression (PRRT...pl): finite inherited HARD RLIMIT_MEMLOCK must
        # warn (LimitMEMLOCK=infinity cannot exceed the hard limit, field 5);
        # unlimited and missing-limits stay quiet and never fail.
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "limits"
            # soft=67108864 hard=33554432: warning must cite the HARD value.
            f.write_text(
                "Max locked memory 67108864 33554432 bytes\n", encoding="utf-8"
            )
            body = (
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f'ARTLITE_MEMLOCK_LIMITS="{f}"; artlite_warn_memlock; echo rc=$?'
            )
            r = run_bash(body)
            self.assertIn("rc=0", r.stdout, r.stdout + r.stderr)
            self.assertIn("pct reboot", r.stdout)
            self.assertIn("33554432", r.stdout)
            self.assertNotIn("67108864", r.stdout)
            self.assertIn("lxc.prlimit.memlock: unlimited", r.stdout)
            f.write_text(
                "Max locked memory unlimited unlimited bytes\n", encoding="utf-8"
            )
            r2 = run_bash(body)
            self.assertIn("rc=0", r2.stdout)
            self.assertNotIn("WARNING", r2.stdout + r2.stderr)
            r3 = run_bash(
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f'ARTLITE_MEMLOCK_LIMITS="{f}.missing"; artlite_warn_memlock; echo rc=$?'
            )
            self.assertIn("rc=0", r3.stdout)

    def test_seed_models_uses_installed_uv(self):
        # Regression: seeding called $ARTLITE_SRC_DIR/.venv/bin/uv, which
        # never exists. It must call the installed uv with --python.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            venv_bin = root / "src" / ".venv" / "bin"
            venv_bin.mkdir(parents=True)
            python = venv_bin / "python"
            python.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            python.chmod(0o755)
            log = root / "seed.log"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            for tool in ("mkdir", "chmod", "dirname"):
                exe = shutil.which(tool)
                self.assertIsNotNone(exe, tool)
                (bin_dir / tool).symlink_to(exe)
            uv_stub = bin_dir / "uv"
            uv_stub.write_text(
                "#!/bin/sh\n"
                f'echo "UV:$@" >> "{log}"\n'
                'prev=""\n'
                'for a in "$@"; do\n'
                '  if [ "$prev" = "--python" ]; then\n'
                '    dir="$(dirname "$a")"\n'
                f'    printf "#!/bin/sh\\necho HF:\\$@ >> {log}\\n" > "$dir/hf"\n'
                '    chmod +x "$dir/hf"\n'
                "  fi\n"
                '  prev="$a"\n'
                "done\n",
                encoding="utf-8",
            )
            uv_stub.chmod(0o755)
            body = (
                f'ARTLITE_TEST_STUB_FUNCTIONS=1; source "{INSTALL_SCRIPT}"; set +e\n'
                f'ARTLITE_SRC_DIR="{root / "src"}"; artlite_seed_models source; echo rc=$?'
            )
            r = run_bash(body, env={"PATH": str(bin_dir)})
            self.assertIn("rc=0", r.stdout, r.stdout + r.stderr)
            self.assertTrue(log.is_file(), r.stdout + r.stderr)
            text = log.read_text(encoding="utf-8")
        self.assertIn(
            f"UV:pip install --python {root / 'src'}/.venv/bin/python --no-build huggingface_hub",
            text,
        )
        self.assertIn("HF:download ", text)
        self.assertNotIn(".venv/bin/uv", INSTALL_SCRIPT.read_text(encoding="utf-8"))

    def test_update_tap_and_service_regression_contract(self):
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        # Thread: failed update must not leave the service down. The
        # generated updater fetches/resolves before stopping and traps ERR
        # back to a restart of the service.
        fetch_at = text.index('git -C "$src_dir" fetch --tags origin')
        stop_at = text.index("systemctl stop artlite-npu.service", fetch_at)
        self.assertLess(fetch_at, stop_at)
        self.assertIn("trap 'systemctl start artlite-npu.service", text)
        self.assertIn('git -C "$src_dir" checkout "$resolved"', text)
        self.assertNotIn('git checkout "$version"', text)
        # Thread: updater reuses the configured source directory, persisted
        # in artlite.env at install time. Persisted double-quoted with
        # \ " $ ` escaped (artlite_env_quote): the file is read by BOTH
        # bash `source` (updater) and systemd EnvironmentFile=; unquoted
        # %s broke both on paths with spaces, and printf %q broke systemd
        # on Unicode paths under LC_ALL=C ($'...' ANSI-C form). The
        # round-trip behavior itself is covered by the
        # test_env_persistence_* tests above.
        self.assertIn("artlite_env_quote", text)
        self.assertIn(
            'printf \'%s=%s\\n\' "$key" "$(artlite_env_quote "$value")"', text
        )
        self.assertNotIn("printf '%s=%q\\n'", text)
        self.assertNotIn("printf 'ARTLITE_SRC_DIR=%s", text)
        self.assertNotIn("printf 'ARTLITE_MODELS_DIR=%s", text)
        self.assertIn("ARTLITE_SRC_DIR", text)
        self.assertIn('src_dir="${ARTLITE_SRC_DIR:-/opt/artlite/src}"', text)
        self.assertNotIn("cd /opt/artlite/src\n", text)
        # Thread: LAN opt-in is re-checked at every service start. (Its
        # persistence in artlite.env is proven behaviorally by
        # test_env_persistence_roundtrips_allow_lan_yes, not by the
        # identifier merely occurring here.)
        self.assertIn("ExecStartPre=/usr/local/bin/artlite-check-bind", text)
        self.assertIn("artlite-check-bind", text)
        # Thread: fresh tap installs create /opt/artlite before downloading
        # the helper into it.
        tap_branch = text.split("Installing Artlite from the Heretek tap", 1)[1]
        self.assertLess(
            tap_branch.index("mkdir -p /opt/artlite"),
            tap_branch.index("-o /opt/artlite/tap-pkg.func"),
        )
        # Thread: tap default is the manifest "latest", not a hardcoded SHA.
        self.assertIn('ARTLITE_VERSION_SUPPLIED="${ARTLITE_VERSION:-}"', text)
        self.assertIn('ARTLITE_VERSION="${ARTLITE_VERSION:-latest}"', text)
        self.assertIn(
            'tap_pkg_install artlite "$ARTLITE_VERSION" "${TAP_ARCH:-linux-x86_64}"',
            text,
        )
        self.assertIn(
            'tap_pkg_update artlite "$version" "${TAP_ARCH:-linux-x86_64}"', text
        )
        self.assertIn('ARTLITE_VERSION="${ARTLITE_VERSION_SUPPLIED:-latest}"', text)
        self.assertNotIn("TAP_RELEASE_BASE=", text)
        self.assertNotIn("TAP_REPO", text)
        self.assertNotIn('tap_pkg_install artlite "${ARTLITE_VERSION:-latest}"', text)
        # Thread: "latest" is resolved for the initial source checkout too.
        self.assertIn(
            'artlite_resolve_source_ref "$ARTLITE_SRC_DIR" "$ARTLITE_VERSION"', text
        )
        # Sonar S6506/S8541: https-only downloads; wheel-only dependencies.
        self.assertIn("--proto '=https'", text)
        self.assertGreaterEqual(text.count("uv sync --no-dev --no-build"), 2)

    def test_install_branch_and_service_contract(self):
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("tap_pkg_install", text)
        self.assertIn("tap_pkg_update", text)
        self.assertIn("uv sync --no-dev", text)
        self.assertIn("artlite_tap_available", text)
        self.assertIn("LimitMEMLOCK=infinity", text)
        self.assertIn("SupplementaryGroups=render", text)
        self.assertIn("ARTLITE_MODELS_DIR", text)
        self.assertIn("artlite-probe", text)
        self.assertIn("libdrm-dev", text)
        self.assertIn("g++-14", text)
        # No model downloads by default.
        self.assertIn('ARTLITE_SEED_MODELS="${ARTLITE_SEED_MODELS:-no}"', text)
        self.assertIn('ARTLITE_BIND="${ARTLITE_BIND:-127.0.0.1}"', text)

    def test_artlite_tap_available_checks_registry_and_manifest(self):
        script_prefix = (
            self.validators()
            + 'export TAP_RELEASE_BASE="" TAP_ARCH="linux-x86_64"\n'
            + 'curl() {\n'
            + '  local url="${@: -1}"\n'
            + '  case "$url" in\n'
            + '    https://raw.githubusercontent.com/Heretek-AI/homebrew-tap/main/pkg/packages.json) printf "%s" "$MOCK_REG_BODY" ;;\n'
            + '    https://github.com/Heretek-AI/homebrew-tap/releases/download/artlite-0.1.0/manifest.json) [[ -n "${MOCK_MANIFEST_BODY:-}" ]] && printf "%s" "$MOCK_MANIFEST_BODY" || return 22 ;;\n'
            + '    https://example.invalid/releases/manifest.json) [[ -n "${MOCK_CUSTOM_MANIFEST:-}" ]] && printf "%s" "$MOCK_CUSTOM_MANIFEST" || return 22 ;;\n'
            + '    *) return 22 ;;\n'
            + '  esac\n'
            + '}\n'
        )
        r_hit = run_bash(
            script_prefix
            + 'MOCK_REG_BODY=\'{"packages":{"artlite":{"version":"0.1.0"}}}\' '
            + 'MOCK_MANIFEST_BODY=\'{"package":"artlite","releases":{"0.1.0":{"linux-x86_64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=0", r_hit.stdout, r_hit.stdout + r_hit.stderr)

        r_reg_miss = run_bash(
            script_prefix
            + 'MOCK_REG_BODY=\'{"packages":{"gufo":{"version":"1.0.0"}}}\' '
            + 'MOCK_MANIFEST_BODY=\'{"package":"artlite","releases":{"0.1.0":{"linux-x86_64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=1", r_reg_miss.stdout, r_reg_miss.stdout + r_reg_miss.stderr)

        r_unpub = run_bash(
            script_prefix
            + 'MOCK_REG_BODY=\'{"packages":{"artlite":{"version":"0.1.0"}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=1", r_unpub.stdout, r_unpub.stdout + r_unpub.stderr)

        r_manifest = run_bash(
            script_prefix
            + 'TAP_RELEASE_BASE="https://example.invalid/releases" '
            + 'MOCK_CUSTOM_MANIFEST=\'{"package":"artlite","releases":{"0.1.0":{"linux-x86_64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=0", r_manifest.stdout, r_manifest.stdout + r_manifest.stderr)

        r_manifest_miss = run_bash(
            script_prefix
            + 'TAP_RELEASE_BASE="https://example.invalid/releases" '
            + 'MOCK_CUSTOM_MANIFEST=\'{"package":"artlite","releases":{"0.1.0":{"linux-arm64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=1", r_manifest_miss.stdout, r_manifest_miss.stdout + r_manifest_miss.stderr)

        r_explicit_pin = run_bash(
            script_prefix
            + 'ARTLITE_VERSION="0.1.0" '
            + 'MOCK_REG_BODY=\'{"packages":{"artlite":{"version":"0.2.0"}}}\' '
            + 'MOCK_MANIFEST_BODY=\'{"package":"artlite","releases":{"0.1.0":{"linux-x86_64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=0", r_explicit_pin.stdout, r_explicit_pin.stdout + r_explicit_pin.stderr)

        r_explicit_unpub = run_bash(
            script_prefix
            + 'ARTLITE_VERSION="0.2.0" '
            + 'MOCK_REG_BODY=\'{"packages":{"artlite":{"version":"0.1.0"}}}\' '
            + 'MOCK_MANIFEST_BODY=\'{"package":"artlite","releases":{"0.1.0":{"linux-x86_64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=1", r_explicit_unpub.stdout, r_explicit_unpub.stdout + r_explicit_unpub.stderr)

        r_ignore_tap_repo = run_bash(
            script_prefix
            + 'TAP_REPO="evil/fork" '
            + 'MOCK_REG_BODY=\'{"packages":{"artlite":{"version":"0.1.0"}}}\' '
            + 'MOCK_MANIFEST_BODY=\'{"package":"artlite","releases":{"0.1.0":{"linux-x86_64":{"sha256":"abc"}}}}\' '
            + 'artlite_tap_available; echo rc=$?'
        )
        self.assertIn("rc=0", r_ignore_tap_repo.stdout, r_ignore_tap_repo.stdout + r_ignore_tap_repo.stderr)

    def test_shellcheck_severity_warning(self):
        exe = SHELLCHECK if Path(SHELLCHECK).is_file() else None
        if exe is None:
            import shutil

            exe = shutil.which("shellcheck")
        if exe is None:
            self.skipTest("shellcheck not installed")
        r = subprocess.run(
            [
                exe,
                "--severity=warning",
                "--exclude=SC1090",
                str(CT_SCRIPT),
                str(INSTALL_SCRIPT),
            ],
            capture_output=True,
            text=True,
            timeout=120,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
