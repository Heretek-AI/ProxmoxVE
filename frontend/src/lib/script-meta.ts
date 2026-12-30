import type { AppTestStatus, AppVersion, Script } from "./types";

// Helpers shared by server pages and client components. Keep this file free of
// Node APIs so it can ship to the browser.

export type CatalogScript = Script & {
  categoryNames: string[];
  version: AppVersion | null;
  available: boolean;
  // Installed by heretek.py and tested on Proxmox. All others are old scripts.
  maintained: boolean;
  testStatus: AppTestStatus | null;
};

export const REPO = "Heretek-AI/ProxmoxVE";
export const REPO_URL = `https://github.com/${REPO}`;
export const RAW_BASE = `https://raw.githubusercontent.com/${REPO}/main`;

type TypeMeta = { label: string; long: string; className: string; runsIn: string };

// Each script type gets one colour from the sigil so a list can be scanned by colour alone.
const TYPE_META: Record<string, TypeMeta> = {
  ct: { label: "LXC", long: "Container", className: "text-rust border-rust/40", runsIn: "Proxmox VE shell" },
  vm: { label: "VM", long: "Virtual machine", className: "text-warp border-warp/40", runsIn: "Proxmox VE shell" },
  pve: { label: "PVE", long: "Host tool", className: "text-blood border-blood/40", runsIn: "Proxmox VE host" },
  tool: { label: "PVE", long: "Host tool", className: "text-blood border-blood/40", runsIn: "Proxmox VE host" },
  addon: { label: "Addon", long: "Add-on", className: "text-verdigris border-verdigris/40", runsIn: "Existing LXC or host" },
  turnkey: { label: "Turnkey", long: "TurnKey", className: "text-brass border-brass/40", runsIn: "Proxmox VE shell" },
};

export function typeMeta(type: string): TypeMeta {
  return TYPE_META[type] ?? { label: type.toUpperCase(), long: type, className: "text-muted-foreground border-border", runsIn: "Proxmox VE shell" };
}

export const TYPE_FILTERS = [
  { value: "ct", label: "LXC" },
  { value: "vm", label: "VM" },
  { value: "pve", label: "PVE / Tool" },
  { value: "addon", label: "Addon" },
] as const;

// "tool" is the older spelling of "pve" in some JSON files.
export function normalizedType(type: string) {
  return type === "tool" ? "pve" : type;
}

// Fetches the newest installer and runs it, so updating is this same line.
export function heretekCommand(args: string) {
  return `curl -fsSL ${REPO_URL}/archive/main.tar.gz | tar -xz && python3 ProxmoxVE-main/heretek.py ${args}`;
}

export function installCommand(scriptPath: string) {
  const app = /^apps\/([^/]+)\//.exec(scriptPath)?.[1];
  if (app)
    return heretekCommand(`install ${app}`);
  return `bash -c "$(curl -fsSL ${RAW_BASE}/${scriptPath})"`;
}

export function sourceLinks(script: Script) {
  const main = script.install_methods?.[0]?.script;
  if (main?.startsWith("apps/"))
    return [{ label: "Recipe", href: `${REPO_URL}/tree/main/apps/${script.slug}` }];
  const links: { label: string; href: string }[] = [];
  if (main)
    links.push({ label: script.type === "ct" ? "Container script" : "Script source", href: `${REPO_URL}/blob/main/${main}` });
  if (script.type === "ct")
    links.push({ label: "Install script", href: `${REPO_URL}/blob/main/install/${script.slug}-install.sh` });
  const meta = `frontend/public/json/${script.slug}.json`;
  links.push({ label: "Metadata JSON", href: `${REPO_URL}/blob/main/${meta}` });
  return links;
}

export function reportIssueUrl(script: Script) {
  const title = encodeURIComponent(`${script.name}: `);
  const body = encodeURIComponent(
    `**Script:** ${script.name} (\`${script.install_methods?.[0]?.script ?? script.slug}\`)\n\n**What happened?**\n\n\n**Proxmox VE version:**\n\n**Log output:**\n\`\`\`\n\n\`\`\``,
  );
  return `${REPO_URL}/issues/new?title=${title}&body=${body}&labels=bug`;
}

export function formatRam(mb: number | null | undefined) {
  if (mb == null)
    return null;
  return mb >= 1024 ? `${+(mb / 1024).toFixed(1)} GB` : `${mb} MB`;
}

export function formatDate(value: string | null | undefined, opts: Intl.DateTimeFormatOptions = { year: "numeric", month: "short", day: "numeric" }) {
  if (!value)
    return "";
  const d = new Date(value);
  return Number.isNaN(d.getTime()) ? value : d.toLocaleDateString("en-GB", { ...opts, timeZone: "UTC" });
}

export function primaryResources(script: Script) {
  return script.install_methods?.[0]?.resources ?? null;
}

export function osLabel(script: Script) {
  const r = primaryResources(script);
  if (r?.os)
    return `${r.os}${r.version ? ` ${r.version}` : ""}`;
  return null;
}

// Catalog facets must compare OS labels case-insensitively: the JSON
// metadata is free-form, so older entries say "debian 13" while newer
// ones (and the JSON editor's exact lookup) say "Debian 13". Display
// keeps osLabel() unchanged; only the facet key is normalized.
export function osFacetKey(script: Script) {
  const label = osLabel(script);
  return label ? label.trim().toLowerCase() : null;
}

export function osFacetOptions(scripts: Script[]): { key: string; label: string }[] {
  const groups = new Map<string, Map<string, number>>();
  for (const s of scripts) {
    const label = osLabel(s);
    const key = osFacetKey(s);
    if (!label || !key)
      continue;
    const variants = groups.get(key) ?? new Map<string, number>();
    variants.set(label, (variants.get(label) ?? 0) + 1);
    groups.set(key, variants);
  }
  const capitalized = (l: string) => /^[A-Z]/.test(l);
  return Array.from(groups.entries())
    .map(([key, variants]) => {
      // Canonical display label: most frequent variant, then a
      // capitalized one, then alphabetical - deterministic either way.
      const variantsByFrequency = Array.from(variants.entries())
        .sort((a, b) => b[1] - a[1] || Number(capitalized(b[0])) - Number(capitalized(a[0])) || a[0].localeCompare(b[0]));
      const label = variantsByFrequency[0][0];
      return { key, label };
    })
    .sort((a, b) => a.label.localeCompare(b.label));
}

export function scriptHref(slug: string) {
  return `/scripts/${slug}`;
}
