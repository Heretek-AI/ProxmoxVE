import type { Metadata } from "next";

import { notFound } from "next/navigation";

import { getScript, loadCatalog, relatedScripts } from "@/lib/catalog";
import { ScriptView } from "@/components/heretek/script-view";

export const dynamicParams = false;

export function generateStaticParams() {
  const scripts = loadCatalog().scripts;
  if (scripts.length === 0)
    return [{ slug: "_empty" }];
  return scripts.map(s => ({ slug: s.slug }));
}

export async function generateMetadata({ params }: { params: Promise<{ slug: string }> }): Promise<Metadata> {
  const script = getScript((await params).slug);
  if (!script)
    return {};
  return {
    title: `${script.name} | Heretek-AI`,
    description: script.description.slice(0, 160),
    openGraph: { title: `${script.name} for Proxmox VE`, description: script.description.slice(0, 200) },
  };
}

export default async function ScriptPage({ params }: { params: Promise<{ slug: string }> }) {
  const { slug } = await params;
  const script = getScript(slug);
  if (!script) {
    if (slug === "_empty") {
      return (
        <main className="mx-auto max-w-3xl px-6 py-24 text-center">
          <h1 className="text-2xl font-semibold">No scripts published yet</h1>
        </main>
      );
    }
    notFound();
  }
  const categories = loadCatalog().categories.map(c => ({ id: c.id, name: c.name }));
  return <ScriptView script={script} categories={categories} related={relatedScripts(script)} />;
}
