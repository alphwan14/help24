import { Suspense } from "react";
import RecordList, { type RecordItem, type Tone } from "@/components/RecordList";
import type { ReportListItem } from "@/lib/moderation-api";
import {
  ACCOUNT_STATUS_LABELS,
  age,
  CATEGORY_LABELS,
  fmtDateTime,
  RESOLUTION_LABELS,
  SEVERITY_LABELS,
  STATUS_LABELS,
  TARGET_LABELS,
} from "@/lib/moderation-labels";

const BASE = "/dashboard/trust-safety";

const STATUS_TONES: Record<string, Tone> = {
  new: "info",
  under_review: "caution",
  action_required: "critical",
  resolved: "positive",
  dismissed: "neutral",
};

const SEVERITY_TONES: Record<string, Tone> = { critical: "critical", high: "critical", medium: "caution", low: "neutral" };

/**
 * The report list, shared by Reports, the Moderation Queue and a member's
 * page, drawn as the dashboard's list (components/RecordList.tsx).
 *
 * Reading order is the triage order: how serious, what is alleged, about whom,
 * how long it has waited. The row's face is the REPORTED account, with its
 * standing next to the allegation, and "N people reporting" counts DISTINCT
 * reporters with an open report: the number that separates a pattern from one
 * unhappy person. Filters and pages are the server's, so the list does not
 * search on its own.
 */
export default function ReportsTable({
  items,
  showClosedOutcome = true,
}: {
  items: ReportListItem[];
  showClosedOutcome?: boolean;
}) {
  const now = Date.now();
  const rows: RecordItem[] = items.map((r) => {
    const open = r.status !== "resolved" && r.status !== "dismissed";
    const many = r.reported.open_reports_from_distinct_people ?? 0;
    const href = `${BASE}/reports/${r.id}`;
    const waitedH = (now - Date.parse(r.created_at)) / 3_600_000;
    const standing = r.reported.account_status && r.reported.account_status !== "active" ? r.reported.account_status : null;
    return {
      id: r.id,
      href,
      person: { name: r.reported.name ?? "Unnamed account", photo: r.reported.avatar ?? null },
      title: `${CATEGORY_LABELS[r.reason] ?? r.reason}: ${r.reported.name ?? "Unnamed account"}`,
      marks: [
        { label: SEVERITY_LABELS[r.severity] ?? r.severity, tone: SEVERITY_TONES[r.severity] ?? "neutral" },
        ...(standing ? [{ label: ACCOUNT_STATUS_LABELS[standing] ?? standing, tone: "caution" as Tone }] : []),
        ...(many > 1 ? [{ label: `${many} people reporting`, tone: "critical" as Tone, title: "Distinct people with an open report about this account" }] : []),
      ],
      lines: [
        [`${TARGET_LABELS[r.target_type] ?? r.target_type}: ${r.target_label}`, r.evidence_count > 0 ? `${r.evidence_count} ${r.evidence_count === 1 ? "attachment" : "attachments"}` : null],
        [r.details ? `“${r.details}”` : null],
        [`${r.reference}`, `Reported by ${r.reporter.name ?? "an unnamed account"}`, r.source === "api" ? "in the app" : "from an older app version"],
      ],
      aside: open ? `Waiting ${age(r.created_at, now)}` : fmtDateTime(r.created_at),
      asideMuted: !open || waitedH < 24,
      status: { label: STATUS_LABELS[r.status] ?? r.status, tone: STATUS_TONES[r.status] ?? "neutral" },
      asideSub: open
        ? r.assigned_admin
          ? `With ${r.assigned_admin.name || r.assigned_admin.email}`
          : waitedH >= 72
            ? "Unassigned, over three days"
            : "Unassigned"
        : showClosedOutcome && r.resolution
          ? RESOLUTION_LABELS[r.resolution] ?? r.resolution
          : null,
      actions: [
        { label: open ? "Review report" : "Open report", href },
        { label: "Open the reported account", href: `${BASE}/users/${encodeURIComponent(r.reported_user_id)}` },
        { label: "Copy reference", copy: r.reference, what: "Reference" },
      ],
    };
  });
  return (
    <Suspense>
      <RecordList items={rows} searchable={false} noun={["report", "reports"]} emptyTitle="No reports." testId="reports-list" />
    </Suspense>
  );
}
