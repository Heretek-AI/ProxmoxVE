import { existsSync, readdirSync, readFileSync } from "node:fs";
import path from "node:path";

import type { AppTestStatus, AppVersion, Category, GitHubVersionsResponse, Metadata, Script } from "./types";
import type { CatalogScript } from "./script-meta";

// The site is a static export, so the catalog is read from disk once at build
// time and handed to pages as props. Nothing here runs in the browser.

const jsonDir = path.resolve("public/json");
const repoRoot = path.resolve("..");
const appsDir = path.join(repoRoot, "apps");
const skipFiles = new Set(["metadata.json", "version.json", "versions.json", "github-versions.json", "status.json"]);

function readJson<T>(file: string): T {
  return JSON.parse(readFileSync(path.join(jsonDir, file), "utf-8")) as T;
}

// A recipe in apps/ is a short TOML file with one "key = value" on each line.
function readRecipe(slug: string): Record<string, any> {
  const lines = readFileSync(path.join(appsDir, slug, "app.toml"), "utf-8").split("\n");
  return Object.fromEntries(lines.flatMap((line) => {
    const match = line.match(/^(\w+) = ("(?:[^"\\]|\\.)*"|\[.*\]|[\w.]+)/);
    return match ? [[match[1], JSON.parse(match[2])]] : [];
  }));
}

// The apps that heretek.py installs, in the shape of the older entries.
function loadRecipes(old: Map<string, Script>, categoryIds: Map<string, number>): Script[] {
  if (!existsSync(appsDir))
    return [];
  return readdirSync(appsDir).filter(slug => existsSync(path.join(appsDir, slug, "app.toml"))).map((slug) => {
    const app = readRecipe(slug);
    const category = categoryIds.get(app.category);
    if (category === undefined)
      throw new Error(`apps/${slug}/app.toml: there is no category called ${app.category}`);
    const port = /^http:(\d+)/.exec(app.check)?.[1];
    return {
      name: app.title,
      slug,
      categories: [category],
      date_created: app.added,
      type: "ct",
      updateable: true,
      privileged: false,
      interface_port: port ? Number(port) : null,
      documentation: null,
      website: app.homepage,
      logo: old.get(slug)?.logo ?? null,
      config_path: app.data[0],
      description: app.summary,
      install_methods: [{
        type: "default",
        script: `apps/${slug}/app.toml`,
        resources: { cpu: app.cores, ram: app.memory, hdd: app.disk, os: "Debian", version: "13" },
      }],
      default_credentials: { username: null, password: null },
      notes: [
        ...(app.gpu ? [{ text: "Needs an AMD graphics card in the Proxmox host.", type: "warning" as const }] : []),
        ...(app.after ? [{ text: app.after.replace("{container}", "100"), type: "info" as const }] : []),
      ],
    };
  });
}

export type CatalogCategory = Omit<Category, "scripts"> & { scripts: CatalogScript[] };

let cache: { categories: CatalogCategory[]; scripts: CatalogScript[]; versionsGenerated: string | null } | null = null;

export function loadCatalog() {
  if (cache)
    return cache;

  const metadata = readJson<Metadata>("metadata.json");
  const versionsFile = existsSync(path.join(jsonDir, "github-versions.json"))
    ? readJson<GitHubVersionsResponse>("github-versions.json")
    : { generated: "", versions: [] };
  const versionMap = new Map(versionsFile.versions.map(v => [v.slug, v]));
  const statusMap: Record<string, AppTestStatus> = existsSync(path.join(jsonDir, "status.json"))
    ? readJson<Record<string, AppTestStatus>>("status.json")
    : {};

  const categoryNames = new Map(metadata.categories.map(c => [c.id, c.name]));

  const old = new Map(readdirSync(jsonDir)
    .filter(f => f.endsWith(".json") && !skipFiles.has(f))
    .map(f => readJson<Script>(f))
    .map(s => [s.slug, s]));
  // A rebuilt app takes the place of its old script.
  const recipes = loadRecipes(old, new Map(metadata.categories.map(c => [c.name, c.id])));
  const maintained = new Set(recipes.map(s => s.slug));
  const raw = [...recipes, ...[...old.values()].filter(s => !maintained.has(s.slug))];

  // A JSON entry can outlive its script. When the repository checkout is
  // present (CI and local builds), flag entries whose script file is gone so
  // the site never hands out a command that 404s.
  const checkFiles = existsSync(path.join(repoRoot, "ct"));

  const scripts: CatalogScript[] = raw
    .map((s) => {
      const scriptPath = s.install_methods?.[0]?.script ?? "";
      return {
        ...s,
        categoryNames: (s.categories ?? []).map(id => categoryNames.get(id)).filter(Boolean) as string[],
        version: maintained.has(s.slug) ? null : versionMap.get(s.slug) ?? null,
        maintained: maintained.has(s.slug),
        available: !checkFiles || !scriptPath || existsSync(path.join(repoRoot, scriptPath)),
        testStatus: statusMap[s.slug] ?? null,
      };
    })
    .sort((a, b) => Number(b.maintained) - Number(a.maintained) || a.name.localeCompare(b.name));

  const categories: CatalogCategory[] = metadata.categories
    .map(c => ({ ...c, scripts: scripts.filter(s => s.categories?.includes(c.id)) }))
    .sort((a, b) => a.sort_order - b.sort_order);

  cache = { categories, scripts, versionsGenerated: versionsFile.generated || null };
  return cache;
}

export function getScript(slug: string) {
  return loadCatalog().scripts.find(s => s.slug === slug) ?? null;
}

export function relatedScripts(script: CatalogScript, limit = 4) {
  const { scripts } = loadCatalog();
  const scored = scripts
    .filter(s => s.slug !== script.slug && s.available)
    .map(s => ({ s, shared: s.categories.filter(id => script.categories.includes(id)).length }))
    .filter(x => x.shared > 0)
    .sort((a, b) => b.shared - a.shared || b.s.date_created.localeCompare(a.s.date_created));
  return scored.slice(0, limit).map(x => x.s);
}
