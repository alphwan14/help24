import { Suspense } from "react";
import RecordList, { type RecordItem } from "@/components/RecordList";
import RestoringAccess from "@/app/dashboard/disputes/RestoringAccess";
import { getCurrentAdmin } from "@/lib/api";
import { listRestricted, settle, type RestrictedRow } from "@/lib/moderation-api";
import { age, fmtDateTime, RESTRICTION_KIND_LABELS } from "@/lib/moderation-labels";
import { EmptyState, ErrorState } from "./States";

const BASE = "/dashboard/trust-safety";

/**
 * Accounts under a restriction right now — read from account_restrictions,
 * the source of truth, never from the users.is_banned mirror.
 */
export default async function RestrictedList({
  kinds,
  empty,
  intro,
}: {
  kinds: Array<"suspension" | "ban" | "messaging" | "marketplace">;
  empty: { title: string; body: string };
  intro: string;
}) {
  // Starts alongside the access check; read only once it passes.
  const listRequest = settle(kinds.length === 1 ? listRestricted(kinds[0]) : listRestricted());

  const admin = await getCurrentAdmin();
  if (!admin) return <RestoringAccess />;

  const res = await listRequest;
  if (!res.ok) return <ErrorState message={res.error} />;
  const rows = res.data.filter((r) => (kinds as string[]).includes(r.kind));

  return (
    <div className="space-y-4">
      <p className="text-[13px] text-gray-500">{intro}</p>
      {rows.length === 0 ? (
        <EmptyState title={empty.title} body={empty.body} />
      ) : (
        <>
          <RestrictedTable rows={rows} showKind={kinds.length > 1} />
        </>
      )}
    </div>
  );
}

function RestrictedTable({ rows, showKind }: { rows: RestrictedRow[]; showKind: boolean }) {
  const now = Date.now();
  const items: RecordItem[] = rows.map((r) => {
    const href = `${BASE}/users/${encodeURIComponent(r.user_id)}`;
    const endsIn = r.ends_at ? Date.parse(r.ends_at) - now : null;
    const by = r.created_by_system ? "the system" : r.created_by_admin?.name || r.created_by_admin?.email || "an admin";
    return {
      id: r.id,
      href,
      person: { name: r.user.name ?? "Unnamed account", photo: r.user.avatar ?? null },
      title: r.user.name ?? "Unnamed account",
      marks: [
        ...(showKind ? [{ label: RESTRICTION_KIND_LABELS[r.kind] ?? r.kind, tone: "caution" as const }] : []),
        ...(endsIn !== null && endsIn < 86_400_000 ? [{ label: "Ends within a day", tone: "info" as const }] : []),
      ],
      lines: [[r.reason], [`Ref ${r.reference}`, `Decided by ${by}`, r.report_id ? "from a report" : null]],
      aside: `Since ${age(r.starts_at, now)} ago`,
      asideMuted: true,
      asideSub: r.ends_at ? `Ends ${fmtDateTime(r.ends_at)}` : "No end date",
      tags: showKind ? [r.kind] : [],
      search: [r.user_id, r.reference].join(" "),
      actions: [
        { label: "Open account", href },
        ...(r.report_id ? [{ label: "Open the report", href: `${BASE}/reports/${r.report_id}` }] : []),
        { label: "Copy reference", copy: r.reference, what: "Reference" },
      ],
    };
  });
  return (
    <Suspense>
      <RecordList
        items={items}
        views={showKind ? [...new Set(rows.map((r) => r.kind))].map((k) => ({ id: k, label: RESTRICTION_KIND_LABELS[k] ?? k })) : undefined}
        noun={["account", "accounts"]}
        searchPlaceholder="Search name, reason, reference"
        emptyTitle="Nobody here."
        testId="restricted-list"
      />
    </Suspense>
  );
}
