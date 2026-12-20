#!/usr/bin/env python3
"""Auto-discovered installer-contract and catalog-schema suites.

Phase 0 (items 2+3): instead of one-off per-app tests, discover every app
triple from the tree itself and assert the contracts that a new Heretek app
must satisfy. Nothing is skipped silently: a newly discovered file that
breaks a contract fails here until it is fixed or explicitly allowlisted
below with a reason.

Discovery / scope
-----------------
* ``ct/<slug>.sh`` is Heretek-owned when its header carries the Heretek
  license line (``docs/FORK.md``: Heretek ct scripts are the ones whose
  ``COMMUNITY_SCRIPTS_URL`` defaults to this repo; upstream-owned ct files
  are never edited here, so the *installer* contract applies only to the
  Heretek-owned set). Ownership is detected from the license header, not
  from the first-three-lines, so the first-three-lines check is real.
* ``vm/<slug>-vm.sh`` is Heretek-owned when its ``COMMUNITY_SCRIPTS_URL``
  default points at this repo.
* ``install/<slug>-install.sh`` is in scope when it has the Heretek license
  header or its slug is an in-scope ct/vm slug.
* Pairing (slug -> install script -> catalog JSON) is asserted over *every*
  file in the tree, upstream-owned included; legacy unpaired files are the
  explicit allowlists below, never silent skips. Only the installer
  contract itself is scoped to the Heretek-owned set, because upstream
  files must stay byte-identical to upstream (``docs/FORK.md``).
* Catalog JSONs are ``frontend/public/json/<slug>.json`` minus the three
  non-app files (``metadata.json`` = category index, ``versions.json`` =
  version list, ``github-versions.json`` = generated version data).

Allowlist philosophy
--------------------
Every heuristic check computes its violator set and asserts it is *equal*
to the allowlist constant below. A fixed legacy script therefore fails the
test (stale allowlist entry) and a new violation fails it too (missing
entry) — both demand a conscious update with a reason, never a silent pass.
Survey counts at landing time are in the PR body.

Schema source of truth is the frontend itself: ``frontend/src/lib/types.ts``
(field names/types), ``frontend/src/config/site-config.tsx`` (the
``OperatingSystems`` enum and ``AlertColors`` keys, parsed live below) and
``frontend/src/app/json-editor/_schemas/schemas.ts``. ``jsonschema`` is not
vendored in this tree (no requirements/pyproject reference), so the schema
checks are hand-rolled with stdlib only, like the rest of this suite.

Heuristic limits (documented, surveyed): line-order checks scan top-level
flow lines of ``update_script`` / guest ``*-update`` heredocs after removing
nested function definitions, so updater logic hidden inside helper calls is
inapplicable rather than flagged; the bounded-probe rule covers loopback
URLs only (bulk release downloads are out of scope); the secret-file rule
covers heredoc writes to config-like destinations, not ``echo >>`` appends.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_DIR = REPO_ROOT / "ct"
INSTALL_DIR = REPO_ROOT / "install"
VM_DIR = REPO_ROOT / "vm"
JSON_DIR = REPO_ROOT / "frontend" / "public" / "json"
SITE_CONFIG = REPO_ROOT / "frontend" / "src" / "config" / "site-config.tsx"

HERETEK_URL = "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE"
VM_COMMUNITY_RE = re.compile(
    r'COMMUNITY_SCRIPTS_URL="\$\{COMMUNITY_SCRIPTS_URL:-'
    + re.escape(HERETEK_URL)
    + r'[/"]'
)
COMMUNITY_ASSIGN_RE = re.compile(
    r'^COMMUNITY_SCRIPTS_URL="\$\{COMMUNITY_SCRIPTS_URL:-'
    + re.escape(HERETEK_URL)
    + r'[/"]',
    re.MULTILINE,
)
# Non-app catalog files: category index / version lists, not Script objects.
NON_APP_JSON_STEMS = {"metadata", "github-versions", "versions"}

# ---------------------------------------------------------------------------
# Legacy allowlists (surveyed on main; equality-asserted, see module docstring)
# ---------------------------------------------------------------------------

# Heretek ct scripts with no catalog JSON. FORK.md asks every new script to
# add frontend/public/json/<app>.json; these two predate the catalog.
NO_CATALOG_JSON = {"yao", "ztnet"}

# Upstream-owned ct scripts with no install/<slug>-install.sh counterpart
# (upstream layout: the ct script sets the app up itself). Surveyed on
# main over the whole tree; none is Heretek-owned, so a new Heretek ct
# landing here fails the pairing test until it ships its guest install.
CT_WITHOUT_INSTALL_SCRIPT = {
    "alpine-komodo",
    "booklore",
    "coolify",
    "dockge",
    "dokploy",
    "jellyseerr",
    "komodo",
    "litellm",
    "minio",
    "musicseerr",
    "netvisor",
    "overseerr",
    "runtipi",
    "rwmarkable",
}

# Upstream-owned guest install whose ct/vm launcher is not in this tree.
INSTALL_WITHOUT_CT_OR_VM_SCRIPT = {"verdaccio"}

# Catalog entries naming a script that does not exist on disk: olares lists a
# planned vm/olares-vm.sh; osx-proxmox-next (type "tool", see below) and rocm
# (type "addon") ran from tools/ paths that were never landed in this tree.
JSON_SCRIPT_NOT_ON_DISK = {"olares", "osx-proxmox-next", "rocm"}

# Script "type" values outside the frontend enum (vm|ct|pve|addon|turnkey in
# types.ts): osx-proxmox-next is a legacy host tool entry.
JSON_TYPE_NOT_IN_FRONTEND_ENUM = {"osx-proxmox-next"}

# resources.os values outside OperatingSystems (Debian/Ubuntu): kali/openvas
# run Kali Linux and raspberrymatic-vm runs OpenCCU — no enum entry exists
# yet in site-config.tsx, so the editor version dropdown cannot resolve.
# archiveteam-warrior runs the upstream Alpine-based Warrior 4 appliance.
OS_NOT_IN_FRONTEND_ENUM = {
    "archiveteam-warrior",
    "kali",
    "openvas",
    "raspberrymatic-vm",
}

# APP contains a space, slugify(APP) != ct slug, and no NSAPP/var_install pin
# after variables(). core derives NSAPP/var_install from APP (spaces stripped,
# lowercased), so follow-up is the explicit pin pattern from ct/albyhub.sh
# (#662/#702/#704). All legacy Heretek scripts are now pinned; new scripts
# must pin NSAPP/var_install after variables() when needed.
SPACE_APP_WITHOUT_NSAPP_PIN: set[str] = set()

# ct scripts whose core-resolved install target (install/${var_install}.sh)
# does not exist. Only the 13 upstream-owned scripts without a guest installer
# remain here (matching UPDATE_ONLY_LEGACY_ALLOWLIST in
# tests/heretek/test_ct_install_slugs.py).
CT_RESOLVED_INSTALL_MISSING = {
    # Upstream-owned ct scripts without a guest installer.
    "alpine-komodo",
    "booklore",
    "coolify",
    "dockge",
    "dokploy",
    "jellyseerr",
    "komodo",
    "litellm",
    "minio",
    "musicseerr",
    "overseerr",
    "runtipi",
    "rwmarkable",
}

# update_script stops the service before its first download/verify step at
# top level. gufo: multi-backend updater, the source-build branch stops
# before the nix build (brew/tap branches upgrade before restart).
# openlitespeed: stop-then-download inside a background subshell that
# guarantees restart on failure (XBackBone pattern); release is validated
# before the stop. ztnet: legacy stop -> backup -> curl|bash -> start.
CT_UPDATER_STOP_BEFORE_DOWNLOAD = {"gufo", "openlitespeed", "ztnet"}

# Guest *-update heredocs whose first stop/restart token precedes the
# first download line without being stop-before-download:
# canvas-lms: the `systemctl restart canvas-lms` at
# install/canvas-lms-install.sh:454 is in the already-installed no-op
# branch (target == current; exits 0 at :467) -- no download follows on
# that path. The real update path downloads + SHA-256-verifies into a
# staging dir (:488-495), extracts there (:496-497), dumps the DB
# (:540-554), and only then stops the stack and swaps sources
# (compose down at :560, swap at :565-572). Surfaced on main once the
# ct assertion above stopped raising first (masked drift).
GUEST_UPDATER_STOP_BEFORE_DOWNLOAD = {"canvas-lms"}

# ct update writes the new-version marker with no probe (is-active / loopback
# curl / pgrep / wait_for / health check / guest-updater call) before it.
CT_MARKER_BEFORE_PROBE = {
    "agentsview",
    "chartdb",
    "mediathekviewweb",
    "movary",
    "nautobot",
    "pulsarr",
    "rtorrent",
    "scriberr",
    "scrob",
    "twitch-miner",
    "voidauth",
    "windfront",
    "withings-sync",
}

# Loopback probe curls without --max-time/-m/--connect-timeout/timeout.
PROBE_CURL_UNBOUNDED = {
    "agentsview",
    "drupal",
    "duplistatus",
    "friendica",
    "gonic",
    "homechart",
    "ragflow",
}

# Standalone installer that does not use the core guest-functions contract
# at all (it has its own harness in tests/libosmos).
INSTALL_WITHOUT_FUNCTIONS_IDIOM = {"libosmos"}

# Guest installs predating the COMMUNITY_SCRIPTS_URL default-assignment
# convention. The assignment is functionally redundant today (the ct/host
# launcher already resolves Heretek URLs and feeds FUNCTIONS_FILE_PATH), and
# 0 of the 210 reference the variable without an inline `:-` default — but
# AGENTS.md prescribes the assignment for new installs, so backfill should
# shrink this set; the equality assertion forces shrink-or-justify.
INSTALL_WITHOUT_COMMUNITY_ASSIGNMENT = {
    "3proxy",
    "4gaboards",
    "activitywatch",
    "agregarr",
    "akvorado",
    "albyhub",
    "archisteamfarm",
    "artlite",
    "atuin",
    "auto-mcs",
    "autopve",
    "bettershift",
    "bewcloud",
    "bifrost",
    "bind9",
    "blinko",
    "chartdb",
    "chibisafe",
    "clipcascade",
    "cloudbeaver",
    "cobalt",
    "code-server",
    "codeproject-ai",
    "codex",
    "consul",
    "convex",
    "corteza",
    "cron-job",
    "crucible",
    "ctrlpanel",
    "daloradius",
    "ddev",
    "decluttarr",
    "devolutions-gateway",
    "dmarc-report-viewer",
    "dozzle",
    "drop",
    "drupal",
    "duplistatus",
    "ecowitt2mqtt",
    "element-web",
    "emdash",
    "etcd",
    "etesync",
    "fail2ban",
    "fenrus",
    "ferron",
    "filegator",
    "files-gallery",
    "fluidd",
    "formbricks",
    "frappe-crm",
    "frappe-hr",
    "freenet",
    "freescout",
    "freqtrade",
    "genieacs",
    "github-self-hosted-runner",
    "gonic",
    "gotosocial",
    "grafana-alloy",
    "graphite",
    "gsqhalo",
    "gufo",
    "hanko",
    "happydeliver",
    "headphones",
    "hermes",
    "hievents",
    "homechart",
    "huginn",
    "humhub",
    "hydra",
    "i2pd",
    "imgproxy",
    "intelowl",
    "invoiceplane",
    "iperf3",
    "iredmail",
    "jelu",
    "jumpserver",
    "kali",
    "kea-dhcp",
    "kener",
    "keto",
    "kratos",
    "kyojin",
    "libosmos",
    "lifeforge",
    "linux-malware-detect",
    "littlelink",
    "llamacpp",
    "llmgateway",
    "local-deep-research",
    "localrecall",
    "loops",
    "lootscraper",
    "maloja",
    "maptoposter",
    "mcphub",
    "mediacms",
    "mediawiki",
    "mindwtr-cloud",
    "mollysocket",
    "moltis",
    "mopidy",
    "movary",
    "mysterium",
    "nats",
    "neodesk",
    "nestmtx",
    "networking-toolbox",
    "nexus",
    "node64",
    "nomad",
    "oathkeeper",
    "octelium",
    "odysseus",
    "onedrive",
    "onvif-server",
    "open-notebook",
    "openaev",
    "openclaw",
    "opencut",
    "opencve",
    "openlitespeed",
    "openmanus",
    "openmrs",
    "opensearch",
    "openuem",
    "openvas",
    "openwebrx",
    "opnform",
    "orbitpage",
    "osticket",
    "otel-collector",
    "oxidized",
    "patchman",
    "pentagi",
    "phpipam",
    "piler",
    "pomerium",
    "pretix",
    "prometheus-pushgateway",
    "prometheus-snmp-exporter",
    "ps3netsrv",
    "pulsarr",
    "puter",
    "questdb",
    "rackpeek",
    "ragflow",
    "raspberrymatic",
    "re-agent",
    "reticulum",
    "ripe-atlas",
    "rocketchat",
    "rtl433",
    "safeline",
    "saltcorn",
    "scriberr",
    "scrob",
    "scrutiny",
    "seafile",
    "seafile-pro",
    "sharkord",
    "shellhub",
    "simplex-chat",
    "simplex-xftp",
    "siyuan",
    "skillserver",
    "snapcast",
    "speakr",
    "spotdl",
    "strata",
    "strix-inference",
    "surrealdb",
    "swarmui",
    "szurubooru",
    "textgen",
    "theengs-gateway",
    "tinyproxy",
    "traefik-manager",
    "trivy",
    "ttrss",
    "tuwunel",
    "typo3",
    "ultimatetab",
    "unopim",
    "unpoller",
    "unsloth-studio",
    "urlaubsverwaltung",
    "v2raya",
    "vault",
    "video2x",
    "vllm-omni",
    "voidauth",
    "waha",
    "webstudio",
    "weewx",
    "windfront",
    "withings-sync",
    "wppconnect",
    "xbackbone",
    "xmrig",
    "yacy",
    "yao",
    "ytptube",
    "zeppelin",
    "zoneminder",
    "ztnet",
}

# Secret-bearing heredoc writes with no 0600 protection found in the file.
# drop/ragflow/yao: .env files written by cat heredoc, never chmodded.
# initiative: mktemp-staged (0600) then `install -m 0640 root:initiative`
# so the service group can read server.env — group-readable by design.
SECRET_FILE_UNPROTECTED = {"drop", "ragflow", "yao", "initiative"}


# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def _has_heretek_header(text: str, lines: int = 10) -> bool:
    return any("Heretek-AI/ProxmoxVE" in line for line in text.splitlines()[:lines])


_SLUG_VARS = r"(?:APP|NSAPP|var_install)"
_SLUG_ASSIGN_LHS_RE = re.compile(rf"^(?:export\s+)?({_SLUG_VARS})=(.*)$")
_SLUG_UNSUPPORTED_RE = re.compile(
    rf"^(?:(?:declare|typeset|readonly|export)(?=\s).*\s"
    rf"|(?:[A-Za-z_]\w*=(?:\"[^\"]*\"|'[^']*'|[^\s\"'`$;|&<>()]*)\s+)*)"
    rf"{_SLUG_VARS}\+?="
)
_SLUG_DQ_RHS_RE = re.compile(r'^"([^"]*)"(?:\s+#.*)?$')
_SLUG_SQ_RHS_RE = re.compile(r"^'([^']*)'(?:\s+#.*)?$")
_SLUG_UQ_RHS_RE = re.compile(r"""^([^\s"'#`;|&<>()]*)(?:\s+#.*)?$""")
_SLUG_FUNC_START_RE = re.compile(
    r"^(?:function\s+[A-Za-z_][\w-]*(?:\s*\(\))?|[A-Za-z_][\w-]*\s*\(\))\s*(?:\{|$)"
)
_SLUG_HEREDOC_START_RE = re.compile(
    r"""(?<!<)<<(?!<)-?\s*['"]?([A-Za-z_]\w*)['"]?"""
)


def _slug_unquoted_brace_delta(line: str) -> int:
    """Count top-level bash block brace depth change on a line."""
    delta = 0
    in_sq = False
    in_dq = False
    escaped = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if escaped:
            escaped = False
            i += 1
            continue
        if in_sq:
            if ch == "'":
                in_sq = False
            i += 1
            continue
        if ch == "\\":
            escaped = True
            i += 1
            continue
        if in_dq:
            if ch == '"':
                in_dq = False
            i += 1
            continue
        if ch == "'":
            in_sq = True
        elif ch == '"':
            in_dq = True
        elif ch == "#" and (i == 0 or line[i - 1] in " \t;|&("):
            break
        elif ch == "$" and i + 1 < n and line[i + 1] == "{":
            i += 2
            pdepth = 1
            while i < n and pdepth > 0:
                if line[i] == "\\":
                    i += 2
                    continue
                if line[i] == "{":
                    pdepth += 1
                elif line[i] == "}":
                    pdepth -= 1
                i += 1
            continue
        elif ch == "{":
            if m := re.match(r"\{\d+(?:,\d*)?\}", line[i:]):
                i += m.end()
                continue
            delta += 1
        elif ch == "}":
            delta -= 1
        i += 1
    return delta


def _reject_slug_assignments_in_func(segment: str) -> None:
    """Reject top-level-style slug assignments placed inside a function body."""
    for part in segment.split(";"):
        stmt = part.strip().lstrip("{ \t")
        if not stmt or stmt.startswith("#") or stmt == "}":
            continue
        if _SLUG_ASSIGN_LHS_RE.match(stmt) or _SLUG_UNSUPPORTED_RE.match(stmt):
            raise ValueError(f"Unsupported slug assignment inside function: {stmt!r}")


def _resolved_var_install(text: str) -> str:
    """Mirror core variables(): APP -> NSAPP -> var_install, then ct pins."""
    app_value: str | None = None
    nsapp = ""
    var_install = ""
    func_depth = 0
    pending_func = False
    heredoc_end: str | None = None

    for line in text.splitlines():
        if heredoc_end is not None:
            if line.strip() == heredoc_end:
                heredoc_end = None
            continue
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if m := _SLUG_HEREDOC_START_RE.search(stripped):
            heredoc_end = m.group(1)
        if (
            func_depth == 0
            and not pending_func
            and _SLUG_FUNC_START_RE.match(stripped)
        ):
            if "{" in stripped:
                inline_body = stripped[stripped.index("{") + 1 :]
                func_depth = max(0, _slug_unquoted_brace_delta(stripped))
                _reject_slug_assignments_in_func(inline_body)
            else:
                pending_func = True
            continue
        if pending_func:
            if stripped.startswith("{"):
                func_depth = max(0, _slug_unquoted_brace_delta(stripped))
                pending_func = False
                _reject_slug_assignments_in_func(stripped[1:])
                continue
            pending_func = False
        if func_depth > 0:
            _reject_slug_assignments_in_func(stripped)
            func_depth = max(0, func_depth + _slug_unquoted_brace_delta(stripped))
            continue

        if stripped == "variables":
            if app_value is None:
                return ""
            nsapp = app_value.lower().replace(" ", "")
            var_install = f"{nsapp}-install"
            continue
        lhs_match = _SLUG_ASSIGN_LHS_RE.match(stripped)
        if not lhs_match:
            if _SLUG_UNSUPPORTED_RE.match(stripped):
                raise ValueError(f"Unsupported slug assignment: {stripped!r}")
            continue
        name, rhs = lhs_match.group(1), lhs_match.group(2)
        if dq := _SLUG_DQ_RHS_RE.match(rhs):
            value, expand_vars = dq.group(1), True
        elif sq := _SLUG_SQ_RHS_RE.match(rhs):
            value, expand_vars = sq.group(1), False
        elif uq := _SLUG_UQ_RHS_RE.match(rhs):
            value, expand_vars = uq.group(1), True
        else:
            raise ValueError(f"Unsupported {name} assignment: {stripped!r}")
        if expand_vars:
            if name == "APP":
                if "$" in value or "`" in value:
                    raise ValueError(f"Unsupported APP assignment: {stripped!r}")
            else:
                value = re.sub(
                    r"\$\{NSAPP\}|\$NSAPP(?![A-Za-z0-9_])",
                    lambda _: nsapp,
                    value,
                )
                if "$" in value or "`" in value:
                    raise ValueError(f"Unsupported {name} assignment: {stripped!r}")
        if name == "APP":
            app_value = value
        elif name == "NSAPP":
            nsapp = value
        else:
            var_install = value
    return var_install if app_value is not None else ""


def _vm_norm_slug(stem: str) -> str:
    return stem[: -len("-vm")] if stem.endswith("-vm") else stem


def discover() -> dict:
    """Scan the tree once and bucket every app file by normalized slug."""
    ct_all = {p.stem: p for p in sorted(CT_DIR.glob("*.sh"))}
    vm_all = {_vm_norm_slug(p.stem): p for p in sorted(VM_DIR.glob("*.sh"))}
    install_all = {
        p.stem[: -len("-install")]: p for p in sorted(INSTALL_DIR.glob("*-install.sh"))
    }
    json_all = {
        p.stem: p
        for p in sorted(JSON_DIR.glob("*.json"))
        if p.stem not in NON_APP_JSON_STEMS
    }
    ct_scope = {s: p for s, p in ct_all.items() if _has_heretek_header(_read(p))}
    vm_scope = {
        s: p for s, p in vm_all.items() if VM_COMMUNITY_RE.search(_read(p)[:4000])
    }
    install_scope = {
        s: p
        for s, p in install_all.items()
        if _has_heretek_header(_read(p)) or s in ct_scope or s in vm_scope
    }
    texts = {
        p: _read(p)
        for p in list(ct_scope.values())
        + list(vm_scope.values())
        + list(install_scope.values())
    }
    return {
        "ct_all": ct_all,
        "vm_all": vm_all,
        "install_all": install_all,
        "json_all": json_all,
        "ct": ct_scope,
        "vm": vm_scope,
        "install": install_scope,
        "text": texts,
    }


# ---------------------------------------------------------------------------
# Shell-text helpers (shared heuristics)
# ---------------------------------------------------------------------------


def _func_body(lines: list[str], name: str) -> list[str] | None:
    start = None
    for i, line in enumerate(lines):
        if re.match(rf"\s*(function\s+)?{re.escape(name)}\s*\(\)", line) or re.match(
            rf"\s*(function\s+)?{re.escape(name)}\s*\{{", line
        ):
            start = i
            break
    if start is None:
        return None
    body: list[str] = []
    depth = 0
    started = False
    for line in lines[start:]:
        body.append(line)
        depth += line.count("{") - line.count("}")
        if "{" in line:
            started = True
        if started and depth <= 0:
            break
    return body


def _strip_nested_funcs(lines: list[str], keep: str = "") -> list[str]:
    """Drop nested function-definition spans, keeping top-level flow lines."""
    out: list[str] = []
    i = 0
    while i < len(lines):
        if re.match(
            r"\s*(function\s+)?[A-Za-z_][\w-]*\s*\(\)\s*\{?", lines[i]
        ) and not (keep and keep in lines[i]):
            depth = 0
            started = False
            while i < len(lines):
                depth += lines[i].count("{") - lines[i].count("}")
                if "{" in lines[i]:
                    started = True
                i += 1
                if started and depth <= 0:
                    break
            continue
        out.append(lines[i])
        i += 1
    return out


_HEREDOC_DEST_RE = re.compile(r"""cat\s+<<'?EOF'?\s*>\s*"?([^\s"']+)""")


def _heredocs(lines: list[str]) -> list[tuple[int, str, list[str]]]:
    """(start_index, destination, body_lines) for every EOF heredoc write."""
    out: list[tuple[int, str, list[str]]] = []
    i = 0
    while i < len(lines):
        m = _HEREDOC_DEST_RE.search(lines[i])
        if m:
            body: list[str] = []
            j = i + 1
            while j < len(lines) and lines[j].strip() != "EOF":
                body.append(lines[j])
                j += 1
            out.append((i, m.group(1), body))
            i = j
        i += 1
    return out


def _logical_lines(text: str) -> list[str]:
    out: list[str] = []
    buf = ""
    for line in text.splitlines():
        buf = (buf + line) if buf else line
        if buf.rstrip().endswith("\\"):
            buf = buf.rstrip()[:-1] + " "
        else:
            out.append(buf)
            buf = ""
    if buf:
        out.append(buf)
    return out


def _first_idx(lines: list[str], pred) -> int | None:
    for i, line in enumerate(lines):
        if pred(line):
            return i
    return None


class _ContractBase(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.disc = discover()

    def _assert_exact(self, violators: set, allowlist: set, what: str) -> None:
        self.assertEqual(
            set(violators),
            set(allowlist),
            f"{what}: survey drift — new violations "
            f"{sorted(set(violators) - set(allowlist))}, stale allowlist "
            f"entries {sorted(set(allowlist) - set(violators))}. Fix the "
            f"script or update the allowlist in this file with a reason.",
        )

    def _text(self, path: Path) -> str:
        return self.disc["text"][path]


# ---------------------------------------------------------------------------
# Discovery / pairing
# ---------------------------------------------------------------------------


class DiscoveryTests(_ContractBase):
    def test_every_ct_has_install_script(self) -> None:
        # Whole-tree pairing (upstream-owned included); the allowlist above
        # is the surveyed legacy set. Every Heretek ct must have one.
        missing = set(self.disc["ct_all"]) - set(self.disc["install_all"])
        self._assert_exact(
            missing, CT_WITHOUT_INSTALL_SCRIPT, "ct without install/<slug>-install.sh"
        )

    def test_every_ct_resolves_to_existing_install_script(self) -> None:
        # Core's variables() derives NSAPP from APP (lowercase, spaces
        # stripped) and var_install="${NSAPP}-install"; pins later in the ct
        # override that. The host build fetches install/${var_install}.sh, so
        # pairing by ct filename alone is insufficient (e.g. "GitLab Runner"
        # -> gitlabrunner-install.sh does not exist).
        missing = {
            slug
            for slug, path in self.disc["ct_all"].items()
            if not (INSTALL_DIR / f"{_resolved_var_install(_read(path))}.sh").is_file()
        }
        self._assert_exact(
            missing,
            CT_RESOLVED_INSTALL_MISSING,
            "ct resolves to missing install/<var_install>.sh",
        )

    def test_resolved_var_install_edge_cases(self) -> None:
        self.assertEqual(
            _resolved_var_install('APP="My App"   \nvariables\n'),
            "myapp-install",
        )
        self.assertEqual(
            _resolved_var_install('APP="My App"\t # comment  \nvariables\n'),
            "myapp-install",
        )
        self.assertEqual(
            _resolved_var_install("APP='../evil'\nvariables\n"),
            "../evil-install",
        )
        self.assertEqual(
            _resolved_var_install(
                'APP="Redis"\n'
                "variables\n"
                "declare OTHER=1\n"
                "local var_install=x\n"
                "local OTHER=1 var_install=x\n"
                "update_script() {\n"
                "  local var_install=x\n"
                "}\n"
            ),
            "redis-install",
        )
        for bad in (
            'APP="Redis"\nvariables\ndeclare var_install=missing-install\n',
            'APP="Redis"\nvariables\ndeclare -r var_install=x\n',
            'APP="Redis"\nvariables\ntypeset -x NSAPP=x\n',
            'APP="Redis"\nvariables\nreadonly var_install=x\n',
            'APP="Redis"\nvariables\nexport -n var_install=x\n',
            'APP="Redis"\nvariables\nexport var_install+=x\n',
            'APP="Redis"\nvariables\nexport OTHER=1 var_install=../evil\n',
            'APP="Redis"\nvariables\nexport OTHER=1 NSAPP=../x\n',
            'APP="Redis"\nvariables\nOTHER=1 var_install=../evil\n',
            'APP="Redis"\nvariables\nvar_install+=-x\n',
            'APP="Redis"\nvariables\nNSAPP+=-x\n',
            'APP="$(evil)"\nvariables\n',
            'declare APP="Redis"\nvariables\n',
            'export OTHER=1 APP="Redis"\nvariables\n',
            'APP="SimpleX XFTP/SMP"\nvariables\nupdate_script() {\n  NSAPP="simplex-xftp"\n  var_install="${NSAPP}-install"\n}\n',
            'APP="Redis"\nvariables\nfunction update_script {\n  var_install="custom-install"\n}\n',
            'APP="Redis"\nvariables\nhelper() { var_install="custom-install"; }\n',
        ):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    _resolved_var_install(bad)

    def test_every_install_has_ct_or_vm(self) -> None:
        orphaned = (
            set(self.disc["install_all"])
            - set(self.disc["ct_all"])
            - set(self.disc["vm_all"])
        )
        self._assert_exact(
            orphaned,
            INSTALL_WITHOUT_CT_OR_VM_SCRIPT,
            "install without ct/vm counterpart",
        )

    def test_every_heretek_vm_has_install_script(self) -> None:
        # FORK.md: a Heretek VM installs the app by running
        # install/<slug>-install.sh inside the image, so it must exist.
        missing = set(self.disc["vm"]) - set(self.disc["install_all"])
        self._assert_exact(missing, set(), "heretek vm without install script")

    def test_every_heretek_ct_has_catalog_json(self) -> None:
        missing = set(self.disc["ct"]) - set(self.disc["json_all"])
        self._assert_exact(missing, NO_CATALOG_JSON, "ct without frontend json")

    def test_every_heretek_vm_has_catalog_json(self) -> None:
        missing = {
            slug
            for slug in self.disc["vm"]
            if f"{slug}-vm" not in self.disc["json_all"]
            and slug not in self.disc["json_all"]
        }
        self._assert_exact(missing, set(), "vm without frontend json")

    def test_every_catalog_json_has_a_script_on_disk(self) -> None:
        on_disk = set(self.disc["ct_all"]) | set(self.disc["vm_all"])
        orphaned = {
            stem for stem in self.disc["json_all"] if _vm_norm_slug(stem) not in on_disk
        }
        self._assert_exact(
            orphaned, JSON_SCRIPT_NOT_ON_DISK, "json without ct/vm script"
        )


# ---------------------------------------------------------------------------
# A) Installer contract
# ---------------------------------------------------------------------------

_STOP_RE = re.compile(r"(systemctl\s+(stop|restart)|service\s+\S+\s+stop|service_stop)")
_PROBE_RE = re.compile(
    r"(systemctl\s+is-active|\bcurl\b[^\n]*(127\.0\.0\.1|localhost|--max-time|\s-m\s)"
    r"|\bnc\s+-z\b|\bpgrep\b|wait_for|health[_ ]?check|probe)",
    re.IGNORECASE,
)
_BANNER_RE = re.compile(r"[█╔╗╚╝║═]{3,}")
_BOUND_CURL_RE = re.compile(
    r'(--max-time\b|--connect-timeout\b|(?<=\s)-m\s*["$\d]|\btimeout\s+["$\d])'
)
_LOOPBACK_RE = re.compile(r"(127\.0\.0\.1|localhost|\[::1\])")
_CURL_INVOCATION_RE = re.compile(
    r"(^|[|;&(]|\$\(|\bthen\b|\bdo\b|\bif\b|\buntil\b|\bwhile\b)\s*(!\s+)?(timeout\s+\S+\s+)?curl\b"
)
_FUNCTIONS_SRC_RE = re.compile(r'source\s+/dev/stdin\s+<<<"\$FUNCTIONS_FILE_PATH"')
_ENGINE_SOURCE_RE = re.compile(
    r"^\s*source\s+.*(build\.func|vm-core\.func|api\.func|vm-app\.func|/core/)",
    re.MULTILINE,
)


def _is_download_line(line: str) -> bool:
    if line.strip().startswith("#"):
        return False
    if re.search(r"\b(curl|wget)\b", line) and _LOOPBACK_RE.search(line):
        return False  # loopback health probe, not a download
    return bool(
        re.search(
            r"\b(curl|wget)\b|\btar\s+-[a-z]*x|\bsha256sum\b|\bshasum\b"
            r"|gpg\s+--verify|cosign\s+verify",
            line,
        )
    )


def _is_completion_marker(line: str) -> bool:
    if line.strip().startswith("#") or re.match(r"\s*msg_(info|ok|error|warn)\b", line):
        return False
    m = re.search(r""">{1,2}\s*"?([^"\s|;]+)""", line)
    if not m or "version" not in m.group(1).lower():
        return False
    if re.search(
        r"(old_version|previous_version|current_version|backup)",
        line[: m.start()],
        re.IGNORECASE,
    ):
        return False  # pre-update backup of the old version, not completion
    return True


def _updater_order_violation(body: list[str], keep: str = "") -> bool:
    flow = _strip_nested_funcs(body, keep=keep)
    stop = _first_idx(
        flow, lambda l: _STOP_RE.search(l) and not l.strip().startswith("#")
    )
    download = _first_idx(flow, _is_download_line)
    return stop is not None and download is not None and download >= stop


def _marker_before_probe(slug: str, body: list[str]) -> bool:
    marks = [i for i, l in enumerate(body) if _is_completion_marker(l)]
    if not marks:
        return False
    first = marks[0]
    probes = [i for i, l in enumerate(body) if _PROBE_RE.search(l)]
    guest_calls = [
        i
        for i, l in enumerate(body)
        if re.search(rf"\b{re.escape(slug)}-update\b", l)
        and not l.strip().startswith("#")
    ]
    return not any(p < first for p in probes) and not any(
        g < first for g in guest_calls
    )


class InstallerContractTests(_ContractBase):
    def test_ct_first_three_lines_match_ztnet(self) -> None:
        ztnet_first3 = _read(CT_DIR / "ztnet.sh").splitlines()[:3]
        self.assertEqual(len(ztnet_first3), 3, "ct/ztnet.sh must have >= 3 lines")
        violating = {
            slug
            for slug, path in self.disc["ct"].items()
            if self._text(path).splitlines()[:3] != ztnet_first3
        }
        self._assert_exact(violating, set(), "ct first-3-lines != ct/ztnet.sh")

    def test_vm_header_variant(self) -> None:
        # Established VM variant (vm/re-agent-vm.sh): shebang, blank,
        # "# Author: BillyOutlast", then the Heretek COMMUNITY_SCRIPTS_URL
        # assignment before the first core curl-sourced load.
        violating = set()
        for slug, path in self.disc["vm"].items():
            lines = self._text(path).splitlines()
            comm = _first_idx(lines, lambda l: l.startswith("COMMUNITY_SCRIPTS_URL="))
            core_src = _first_idx(lines, lambda l: "source <(curl" in l)
            ok = (
                len(lines) >= 3
                and lines[0] == "#!/usr/bin/env bash"
                and lines[1] == ""
                and lines[2].startswith("# Author: BillyOutlast")
                and comm is not None
                and HERETEK_URL in lines[comm]
                and (core_src is None or comm < core_src)
            )
            if not ok:
                violating.add(slug)
        self._assert_exact(violating, set(), "vm header variant")

    def test_no_ascii_banner_block_or_agent_ready(self) -> None:
        banner_violating = set()
        agent_violating = set()
        scoped = {**self.disc["ct"], **self.disc["vm"], **self.disc["install"]}
        for slug, path in scoped.items():
            text = self._text(path)
            if "agent:ready" in text:
                agent_violating.add(slug)
            if any(
                re.match(r"\s*#", line) and _BANNER_RE.search(line)
                for line in text.splitlines()
            ):
                banner_violating.add(slug)
        self._assert_exact(banner_violating, set(), "ASCII banner comment block")
        self._assert_exact(agent_violating, set(), "agent:ready in script")

    def test_space_app_nsapp_pin_after_variables(self) -> None:
        violating = set()
        pin_before_variables = set()
        for slug, path in self.disc["ct"].items():
            text = self._text(path)
            lines = text.splitlines()
            var_call = _first_idx(lines, lambda l: l.strip() == "variables")
            pins = [
                i
                for i, l in enumerate(lines)
                if re.match(r"\s*NSAPP=", l) or re.match(r"\s*var_install=", l)
            ]
            if var_call is not None and pins and min(pins) < var_call:
                pin_before_variables.add(slug)
            m = re.search(r'^APP="([^"]*)"', text, re.MULTILINE)
            if not m or " " not in m.group(1):
                continue
            derived = re.sub(r"[^a-z0-9]+", "", m.group(1).lower())
            if derived == slug:
                continue  # core derivation already resolves install/<slug>-install.sh
            if var_call is None or not pins or min(pins) < var_call:
                violating.add(slug)
        self._assert_exact(
            violating,
            SPACE_APP_WITHOUT_NSAPP_PIN,
            "space-APP without NSAPP/var_install pin after variables()",
        )
        self._assert_exact(
            pin_before_variables, set(), "NSAPP/var_install pin before variables()"
        )

    def test_updater_download_precedes_first_stop(self) -> None:
        ct_violating = set()
        for slug, path in self.disc["ct"].items():
            body = _func_body(self._text(path).splitlines(), "update_script")
            if body is not None and _updater_order_violation(
                body, keep="update_script"
            ):
                ct_violating.add(slug)
        self._assert_exact(
            ct_violating,
            CT_UPDATER_STOP_BEFORE_DOWNLOAD,
            "ct update_script stop-before-download",
        )
        guest_violating = set()
        for slug, path in self.disc["install"].items():
            for _idx, dest, body in _heredocs(self._text(path).splitlines()):
                if "-update" in dest and _updater_order_violation(body):
                    guest_violating.add(slug)
        self._assert_exact(
            guest_violating,
            GUEST_UPDATER_STOP_BEFORE_DOWNLOAD,
            "guest updater stop-before-download",
        )

    def test_version_marker_written_after_probe(self) -> None:
        violating = set()
        for slug, path in self.disc["ct"].items():
            body = _func_body(self._text(path).splitlines(), "update_script")
            if body is not None and _marker_before_probe(slug, body):
                violating.add(slug)
        for slug, path in self.disc["install"].items():
            for _idx, dest, body in _heredocs(self._text(path).splitlines()):
                if "-update" in dest and _marker_before_probe(slug, body):
                    violating.add(slug)
        self._assert_exact(
            violating, CT_MARKER_BEFORE_PROBE, "version marker before any probe"
        )

    def test_loopback_probe_curls_are_bounded(self) -> None:
        violating = set()
        scoped = {**self.disc["ct"], **self.disc["install"]}
        for slug, path in scoped.items():
            for line in _logical_lines(self._text(path)):
                if line.strip().startswith("#") or re.match(r"\s*test:", line):
                    continue  # comments and docker HEALTHCHECK strings are not shell probes
                if (
                    _CURL_INVOCATION_RE.search(line)
                    and _LOOPBACK_RE.search(line)
                    and not _BOUND_CURL_RE.search(line)
                    and "deadline" not in line.lower()
                ):
                    violating.add(slug)
                    break
        self._assert_exact(
            violating, PROBE_CURL_UNBOUNDED, "unbounded loopback probe curl"
        )

    def test_guest_install_source_contract(self) -> None:
        no_idiom = set()
        engine_sourced = set()
        no_community = set()
        community_late = set()
        for slug, path in self.disc["install"].items():
            text = self._text(path)
            func = _FUNCTIONS_SRC_RE.search(text)
            if func is None:
                no_idiom.add(slug)
            if _ENGINE_SOURCE_RE.search(text) or re.search(r"source\s+<\(curl", text):
                engine_sourced.add(slug)
            comm = COMMUNITY_ASSIGN_RE.search(text)
            if comm is None:
                no_community.add(slug)
            elif func is not None and comm.start() > func.start():
                community_late.add(slug)
        self._assert_exact(
            no_idiom,
            INSTALL_WITHOUT_FUNCTIONS_IDIOM,
            "install without FUNCTIONS_FILE_PATH heredoc idiom",
        )
        self._assert_exact(
            engine_sourced, set(), "install sourcing core engine directly"
        )
        self._assert_exact(
            no_community,
            INSTALL_WITHOUT_COMMUNITY_ASSIGNMENT,
            "install without COMMUNITY_SCRIPTS_URL assignment",
        )
        self._assert_exact(
            community_late,
            set(),
            "COMMUNITY_SCRIPTS_URL assignment after FUNCTIONS_FILE_PATH source",
        )

    def test_secret_files_created_owner_only(self) -> None:
        secret_name_re = re.compile(
            r"(secret|passwd|password|credential|htpasswd|\.creds\b|id_rsa|private[_-]?key)",
            re.IGNORECASE,
        )
        config_dest_re = re.compile(
            r"(\.env\b|env$|\.conf$|\.ini$|\.cfg$|\.toml$|\.ya?ml$|\.json$|\.hcl$|\.properties$|config)",
            re.IGNORECASE,
        )
        assign_re = re.compile(r'^\s*([A-Za-z0-9_]+)\s*=\s*"?([^\s"]+)')
        secret_word_re = re.compile(
            r"(SECRET|PASSWORD|PASSWD|TOKEN|API_KEY|APIKEY|PRIVATE_KEY|CREDENTIAL)",
            re.IGNORECASE,
        )

        def has_secret_assignment(body: list[str]) -> bool:
            for line in body:
                if line.strip().startswith("#"):
                    continue
                m = assign_re.match(line)
                if not m:
                    continue
                name, value = m.group(1), m.group(2)
                if not secret_word_re.search(name):
                    continue
                if re.search(r"_(FILE|PATH|DIR|ENV)$", name, re.IGNORECASE):
                    continue  # indirection (path/env-var name), not a literal secret
                if value.strip('"').lower() in {
                    "true",
                    "false",
                    "yes",
                    "no",
                    "on",
                    "off",
                }:
                    continue
                return True
            return False

        def is_protected(lines: list[str], idx: int, dest: str) -> bool:
            base = dest.split("/")[-1].strip('"')
            for k, line in enumerate(lines):
                mentions_dest = (bool(base) and base in line) or dest in line
                if mentions_dest and re.search(r"chmod\s+0?600\b", line):
                    return True
                if mentions_dest and re.search(r"install\b.*-m\s*0?600\b", line):
                    return True
                if k < idx and re.search(r"umask\s+077", line):
                    return True
            return False

        violating = set()
        for slug, path in self.disc["install"].items():
            lines = self._text(path).splitlines()
            for idx, dest, body in _heredocs(lines):
                base = dest.split("/")[-1].strip('"')
                if base.endswith(".md") or base.endswith(
                    ("-update", "-updater", ".sh")
                ):
                    continue  # documentation / executable scripts are not secret files
                if "/usr/local/bin/" in dest or "/usr/local/sbin/" in dest:
                    continue
                candidate = bool(secret_name_re.search(base)) or (
                    bool(config_dest_re.search(base) or dest.startswith("$"))
                    and has_secret_assignment(body)
                )
                if candidate and not is_protected(lines, idx, dest):
                    violating.add(slug)
        self._assert_exact(
            violating,
            SECRET_FILE_UNPROTECTED,
            "secret-bearing file without 0600 protection",
        )


# ---------------------------------------------------------------------------
# B) Catalog schema + derived consistency
# ---------------------------------------------------------------------------

# frontend/src/lib/types.ts Script type (optional disable* handled below).
_SCRIPT_FIELDS = {
    "name",
    "slug",
    "categories",
    "date_created",
    "type",
    "updateable",
    "privileged",
    "interface_port",
    "documentation",
    "website",
    "logo",
    "config_path",
    "description",
    "install_methods",
    "default_credentials",
    "notes",
}
_SCRIPT_TYPES = {"vm", "ct", "pve", "addon", "turnkey"}  # types.ts
_METHOD_TYPES = {"default", "alpine"}  # types.ts / json-editor schemas.ts
_RESOURCE_FIELDS = {"cpu", "ram", "hdd", "os", "version"}


def _frontend_os_names() -> set[str]:
    text = _read(SITE_CONFIG)
    block = text[text.index("export const OperatingSystems") :]
    names = set(re.findall(r'\{\s*\n\s*name:\s*"([^"]+)",\s*\n\s*versions:', block))
    return names


def _frontend_note_types() -> set[str]:
    text = _read(SITE_CONFIG)
    block = text[text.index("export const AlertColors") :]
    block = block[: block.index("};")]
    return set(re.findall(r"^\s*(\w+):", block, re.MULTILINE))


def _var_default(text: str, name: str) -> int | None:
    m = re.search(
        rf'^var_{name}=(?:"\$\{{var_{name}:-(\d+)\}}"|"(\d+)")', text, re.MULTILINE
    )
    if not m:
        return None
    return int(m.group(1) or m.group(2))


def _vm_resource(text: str, var: str) -> int | None:
    m = re.search(rf'^\s*{var}="(\d+)G?"', text, re.MULTILINE)
    return int(m.group(1)) if m else None


class CatalogSchemaTests(_ContractBase):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        cls.catalog = {}
        for stem, path in cls.disc["json_all"].items():
            cls.catalog[stem] = json.loads(_read(path))
        metadata = json.loads(_read(JSON_DIR / "metadata.json"))
        cls.category_ids = {c["id"] for c in metadata.get("categories", [])}

    def test_required_fields_and_types(self) -> None:
        note_types = _frontend_note_types()
        self.assertTrue(note_types, "AlertColors parse from site-config.tsx failed")
        type_violating = set()
        for stem, data in sorted(self.catalog.items()):
            with self.subTest(json=stem):
                self.assertIsInstance(data, dict)
                missing = _SCRIPT_FIELDS - set(data)
                self.assertEqual(
                    missing, set(), f"missing required fields: {sorted(missing)}"
                )
                extra = (
                    set(data)
                    - _SCRIPT_FIELDS
                    - {"disable", "disable_description", "app_vars"}
                )
                self.assertEqual(extra, set(), f"unknown fields: {sorted(extra)}")
                if "app_vars" in data:
                    # De-facto extension (generator variables) present in
                    # catalogs but not yet in types.ts Script: list of
                    # {name,label,type,default[,env]} string records.
                    self.assertIsInstance(
                        data["app_vars"], list, "app_vars must be a list"
                    )
                    for var in data["app_vars"] or []:
                        self.assertIsInstance(
                            var, dict, "app_vars entries must be objects"
                        )
                        if isinstance(var, dict):
                            self.assertTrue(
                                {"name", "label", "type"}
                                <= set(var)
                                <= {
                                    "name",
                                    "label",
                                    "type",
                                    "default",
                                    "env",
                                    "secret",
                                },
                                "app_vars entry fields",
                            )
                            self.assertTrue(
                                all(
                                    isinstance(var[k], str)
                                    for k in var
                                    if k != "secret"
                                )
                                and (
                                    "secret" not in var or type(var["secret"]) is bool
                                ),
                                "app_vars values must be strings (secret: bool)",
                            )
                for field in (
                    "name",
                    "slug",
                    "date_created",
                    "type",
                    "config_path",
                    "description",
                ):
                    self.assertIsInstance(data.get(field), str, f"{field} must be str")
                self.assertEqual(
                    data.get("slug"), stem, "slug field must equal filename stem"
                )
                self.assertRegex(str(data.get("date_created")), r"^\d{4}-\d{2}-\d{2}$")
                for field in ("documentation", "website", "logo"):
                    self.assertTrue(
                        data.get(field) is None or isinstance(data.get(field), str),
                        f"{field} must be str|null",
                    )
                for field in ("updateable", "privileged"):
                    self.assertIs(type(data.get(field)), bool, f"{field} must be bool")
                if "disable" in data:
                    self.assertIs(type(data["disable"]), bool, "disable must be bool")
                    if data["disable"] is True:
                        self.assertIsInstance(
                            data.get("disable_description"),
                            str,
                            "disable_description required when disabled",
                        )
                port = data.get("interface_port")
                self.assertTrue(
                    port is None or (type(port) is int and port > 0),
                    "interface_port must be int>0 or null",
                )
                categories = data.get("categories")
                self.assertIsInstance(categories, list, "categories must be a list")
                self.assertTrue(
                    all(type(c) is int for c in categories), "categories must be ints"
                )
                unknown_cats = set(categories) - self.category_ids
                self.assertEqual(
                    unknown_cats,
                    set(),
                    f"category ids not in metadata.json: {sorted(unknown_cats)}",
                )
                if data.get("type") not in _SCRIPT_TYPES:
                    type_violating.add(stem)
                methods = data.get("install_methods")
                self.assertIsInstance(methods, list, "install_methods must be a list")
                self.assertTrue(methods, "install_methods must be non-empty")
                for method in methods or []:
                    self.assertEqual(
                        set(method),
                        {"type", "script", "resources"},
                        "install method fields",
                    )
                    self.assertIn(
                        method.get("type"), _METHOD_TYPES, "install method type"
                    )
                    self.assertIsInstance(
                        method.get("script"), str, "install method script"
                    )
                    resources = method.get("resources") or {}
                    self.assertEqual(
                        set(resources), _RESOURCE_FIELDS, "resources fields"
                    )
                    for field in ("cpu", "ram", "hdd"):
                        value = resources.get(field)
                        self.assertTrue(
                            value is None or (type(value) is int and value > 0),
                            f"resources.{field} must be int>0 or null",
                        )
                    for field in ("os", "version"):
                        self.assertTrue(
                            resources.get(field) is None
                            or isinstance(resources.get(field), str),
                            f"resources.{field} must be str|null",
                        )
                creds = data.get("default_credentials")
                self.assertIsInstance(
                    creds, dict, "default_credentials must be an object"
                )
                if isinstance(creds, dict):
                    self.assertEqual(
                        set(creds),
                        {"username", "password"},
                        "default_credentials fields",
                    )
                    for key, value in creds.items():
                        self.assertTrue(
                            value is None or isinstance(value, str),
                            f"default_credentials.{key} must be str|null",
                        )
                notes = data.get("notes")
                self.assertIsInstance(notes, list, "notes must be a list")
                for note in notes or []:
                    self.assertEqual(set(note), {"text", "type"}, "note fields")
                    self.assertIsInstance(
                        note.get("text"), str, "note text must be str"
                    )
                    self.assertIn(
                        note.get("type"),
                        note_types,
                        "note type must be an AlertColors key",
                    )
        self._assert_exact(
            type_violating,
            JSON_TYPE_NOT_IN_FRONTEND_ENUM,
            "script type outside frontend enum",
        )

    def test_os_in_frontend_operating_systems_enum(self) -> None:
        os_names = _frontend_os_names()
        self.assertEqual(
            os_names,
            {"Debian", "Ubuntu"},
            "OperatingSystems parse from site-config.tsx drifted",
        )
        violating = set()
        for stem, data in self.catalog.items():
            for method in data.get("install_methods") or []:
                os_value = (method.get("resources") or {}).get("os")
                if os_value is not None and os_value not in os_names:
                    violating.add(stem)
        self._assert_exact(
            violating,
            OS_NOT_IN_FRONTEND_ENUM,
            "resources.os outside frontend OperatingSystems",
        )

    def test_install_method_scripts_exist_on_disk(self) -> None:
        violating = set()
        for stem, data in self.catalog.items():
            for method in data.get("install_methods") or []:
                script = method.get("script") or ""
                if not script or not (REPO_ROOT / script).exists():
                    violating.add(stem)
        self._assert_exact(
            violating, JSON_SCRIPT_NOT_ON_DISK, "install_methods[].script not on disk"
        )

    def test_resources_match_script_defaults(self) -> None:
        violating = set()
        for stem, data in sorted(self.catalog.items()):
            for method in data.get("install_methods") or []:
                script = method.get("script") or ""
                path = REPO_ROOT / script
                if not path.exists():
                    continue  # covered by test_install_method_scripts_exist_on_disk
                text = _read(path)
                resources = method.get("resources") or {}
                if script.startswith("vm/"):
                    expected = {
                        "cpu": _vm_resource(text, "CORE_COUNT"),
                        "ram": _vm_resource(text, "RAM_SIZE"),
                        "hdd": _vm_resource(text, "DISK_SIZE"),
                    }
                else:
                    expected = {
                        "cpu": _var_default(text, "cpu"),
                        "ram": _var_default(text, "ram"),
                        "hdd": _var_default(text, "disk"),
                    }
                for field, script_value in expected.items():
                    json_value = resources.get(field)
                    if json_value is None or script_value is None:
                        continue
                    if json_value != script_value:
                        violating.add(stem)
        self._assert_exact(violating, set(), "resources != script var defaults")


if __name__ == "__main__":
    unittest.main()
