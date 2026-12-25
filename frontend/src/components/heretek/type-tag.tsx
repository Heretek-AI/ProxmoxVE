import { typeMeta } from "@/lib/script-meta";
import type { AppTestStatus } from "@/lib/types";
import { cn } from "@/lib/utils";

export function TypeTag({ type, long = false, className }: { type: string; long?: boolean; className?: string }) {
  const meta = typeMeta(type);
  return (
    <span
      className={cn(
        "inline-flex h-5 items-center border px-1.5 font-mono text-[10.5px] font-medium uppercase leading-none tracking-[0.12em]",
        meta.className,
        className,
      )}
    >
      {long ? meta.long : meta.label}
    </span>
  );
}

export function Tag({ children, className, title }: { children: React.ReactNode; className?: string; title?: string }) {
  return (
    <span
      title={title}
      className={cn(
        "inline-flex h-5 items-center border border-border px-1.5 font-mono text-[10.5px] font-medium uppercase leading-none tracking-[0.12em] text-muted-foreground",
        className,
      )}
    >
      {children}
    </span>
  );
}

export function TestStatusTag({ status, className }: { status: AppTestStatus | null | undefined; className?: string }) {
  if (!status?.status)
    return null;
  const passed = status.status.toUpperCase() === "PASS";
  const tooltip = `${passed ? "Verified PASS" : "Failing"} · commit ${status.commit_sha ?? "unknown"} · tested ${status.tested_at ?? "unknown"}${status.lane ? ` · lane ${status.lane}` : ""}`;
  return (
    <Tag
      title={tooltip}
      className={cn(passed ? "border-verdigris/40 text-verdigris" : "border-blood/50 text-blood", className)}
    >
      {passed ? "Verified PASS" : "Failing"}
    </Tag>
  );
}
