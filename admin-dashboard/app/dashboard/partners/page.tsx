import Link from "next/link";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { CreateAgent } from "@/components/partners/AdminPartnerControls";
import { MethodSplit, SummaryTiles, WeeklyBars } from "@/components/partners/PartnerViews";
import { getCurrentAdmin } from "@/lib/api";
import { loadAgents, loadProgress } from "@/lib/partners/data";
import { KIND_LABELS, summarise, weeklyCounts, type ProgressRow } from "@/lib/partners/rules";

// Agents are paid on these numbers: read them fresh.
export const dynamic = "force-dynamic";

/**
 * Partners, from inside the admin dashboard: every agent's results in one
 * table, and the same views the agent sees, without signing in to the
 * partner portal. Built on lib/partners — the portal's own readers and rules.
 */
export default async function PartnersPage() {
  const [admin, agents, progress] = await Promise.all([getCurrentAdmin(), loadAgents(), loadProgress()]);
  const now = Date.now();
  const all = summarise(progress.data, now);
  const byAgent = new Map<string, ProgressRow[]>();
  for (const r of progress.data) byAgent.set(r.agent_id, [...(byAgent.get(r.agent_id) ?? []), r]);
  const canManage = admin?.role === "senior_admin" || admin?.role === "super_admin";

  // Paused agents are not agents for now: they leave the table and its count,
  // and wait under a closed "Paused agents" line below it (Reactivate on the
  // agent's page). The totals still include any members they brought in.
  const active = agents.data.filter((a) => a.status === "active");
  const paused = agents.data.filter((a) => a.status !== "active");
  const rows = active
    .map((a) => ({ agent: a, s: summarise(byAgent.get(a.id) ?? [], now), last: byAgent.get(a.id)?.[0]?.claimed_at ?? null }))
    .sort((x, y) => y.s.qualified - x.s.qualified || y.s.credited - x.s.credited);

  return (
    <div className="space-y-5" data-testid="admin-partners">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <p className="text-[13px] text-gray-500">
          {agents.failed ? "Agents could not be read just now." : `${active.length} ${active.length === 1 ? "agent" : "agents"}`} ·
          members qualify on 2 days of use or a post or offer in their first 14 days.
        </p>
        {canManage && <CreateAgent />}
      </div>

      <SummaryTiles summary={all} failed={progress.failed} />

      {rows.length === 0 ? (
        <p className="py-6 text-center text-[13px] text-gray-400">
          {agents.failed ? "Could not be read just now. Reload to try again." : "No agents yet. Add the first one to give them a code."}
        </p>
      ) : (
        <Suspense>
          <RecordList
            items={rows.map(({ agent: a, s, last }) => {
              const decided = s.qualified + s.notQualified;
              const href = `/dashboard/partners/${a.id}`;
              return {
                id: a.id,
                href,
                person: { name: a.display_name },
                title: a.display_name,
                marks: [{ label: KIND_LABELS[a.kind] ?? a.kind, tone: "neutral" as const }],
                lines: [
                  [`Code ${a.code}`, last ? `last credit ${new Date(last).toLocaleDateString("en-KE", { day: "2-digit", month: "short", timeZone: "Africa/Nairobi" })}` : "no credits yet"],
                  [`${s.credited} credited`, `${s.inProgress} in progress`, decided ? `${Math.round((s.qualified / decided) * 100)}% qualify` : null, `${s.thisWeek} in the last 7 days`],
                ],
                aside: `${s.qualified} qualified`,
                tags: s.thisWeek > 0 ? ["week"] : [],
                search: a.code,
                actions: [
                  { label: "Open agent", href },
                  { label: "Copy code", copy: a.code, what: "Code" },
                ],
              };
            })}
            views={[{ id: "week", label: "Credited this week" }]}
            allLabel="All agents"
            noun={["agent", "agents"]}
            searchPlaceholder="Search agent or code"
            emptyTitle="No agents yet."
            testId="agents-list"
          />
        </Suspense>
      )}

      {paused.length > 0 && (
        <details className="text-[12px] text-gray-400" data-testid="paused-agents">
          <summary className="cursor-pointer select-none hover:text-gray-600">Paused agents ({paused.length})</summary>
          <ul className="mt-2 divide-y divide-gray-100 rounded-lg border border-gray-100">
            {paused.map((a) => (
              <li key={a.id} className="flex items-center justify-between gap-3 px-3 py-2">
                <span className="min-w-0 truncate text-gray-500">
                  {a.display_name} · {KIND_LABELS[a.kind] ?? a.kind} · <span className="font-mono">{a.code}</span>
                </span>
                <Link href={`/dashboard/partners/${a.id}`} className="shrink-0 font-semibold text-gray-600 hover:text-gray-900 hover:underline">
                  Open
                </Link>
              </li>
            ))}
          </ul>
        </details>
      )}

      <div className="grid grid-cols-1 gap-5 lg:grid-cols-[2fr_1fr]">
        <WeeklyBars weeks={weeklyCounts(progress.data, 8, now)} />
        <MethodSplit summary={all} />
      </div>
    </div>
  );
}
