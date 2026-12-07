import "server-only";
import type { RecordItem, Tone } from "@/components/RecordList";
import type { DisputeListItem } from "@/lib/api";
import { formatSlaAge, normalizeStatus, STATUS_LABELS, type CanonicalStatus } from "@/lib/dispute-status";
import { fmtKes } from "@/lib/post-display";
import { fmtDay } from "@/lib/payment-items";

/** One dispute as a row of the dashboard's list (components/RecordList.tsx). */

const STATUS_TONES: Record<CanonicalStatus, Tone> = {
  open: "critical",
  reviewing: "caution",
  awaiting_client_evidence: "caution",
  awaiting_provider_evidence: "caution",
  awaiting_admin_review: "info",
  resolved: "positive",
  escalated: "brand",
  merged: "neutral",
};

const PRIORITY_TONES: Record<string, Tone> = { low: "neutral", medium: "info", high: "caution", critical: "critical" };

/** Three days unresolved is past what the team promises. */
const SLA_MS = 3 * 86_400_000;

export function disputeItem(r: DisputeListItem): RecordItem {
  const s = normalizeStatus(r.status);
  const href = `/dashboard/disputes/${encodeURIComponent(r.id)}`;
  const overdue = !r.resolved_at && r.sla_age_ms > SLA_MS;
  const priority = (r.priority ?? "").toLowerCase();
  return {
    id: r.id,
    href,
    title: r.posts?.title?.trim() || "Job no longer listed",
    marks: [
      ...(priority && priority !== "low" && priority !== "medium"
        ? [{ label: `${priority[0].toUpperCase()}${priority.slice(1)} priority`, tone: PRIORITY_TONES[priority] ?? "neutral" }]
        : []),
      ...(overdue ? [{ label: "Overdue", tone: "critical" as Tone, title: "Open for more than three days" }] : []),
    ],
    lines: [
      [r.reason ? r.reason.replace(/_/g, " ").replace(/^\w/, (c) => c.toUpperCase()) : null, r.raised_by_role ? `Raised by the ${r.raised_by_role}` : null],
      [`Opened ${fmtDay(r.created_at)}`, r.resolved_at ? `Resolved ${fmtDay(r.resolved_at)}` : `${formatSlaAge(r.sla_age_ms)} open`],
    ],
    aside: r.transactions ? fmtKes(r.transactions.amount) : null,
    status: { label: STATUS_LABELS[s], tone: STATUS_TONES[s] },
    faded: s === "merged",
    tags: [s, ...(overdue ? ["overdue"] : [])],
    search: [r.posts?.id, r.transactions?.id, r.priority, r.reason].filter(Boolean).join(" "),
    actions: [
      { label: r.resolved_at ? "Open case" : "Review case", href },
      ...(r.posts?.id ? [{ label: "Open request", href: `/dashboard/marketplace/requests/${encodeURIComponent(r.posts.id)}` }] : []),
      ...(r.transactions?.id ? [{ label: "Open payment", href: `/dashboard/payments/${encodeURIComponent(r.transactions.id)}` }] : []),
      { label: "Copy dispute ID", copy: r.id, what: "Dispute ID" },
    ],
  };
}
