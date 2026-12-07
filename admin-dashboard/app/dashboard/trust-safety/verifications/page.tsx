import Link from "next/link";
import RestoringAccess from "@/app/dashboard/disputes/RestoringAccess";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { EmptyState, ErrorState } from "@/components/moderation/States";
import { getCurrentAdmin } from "@/lib/api";
import { CHIP_OFF, CHIP_ON, CHIP_ROW } from "@/lib/chips";
import { maskMediaUrl } from "@/lib/media-link";
import { settle } from "@/lib/moderation-api";
import { age, fmtDateTime } from "@/lib/moderation-labels";
import {
  KIND_LABELS,
  getVerificationSummary,
  listVerifications,
  type VerificationStatus,
} from "@/lib/verifications-api";

export const dynamic = "force-dynamic";

const PATH = "/dashboard/trust-safety/verifications";
const TABS: Array<{ key: VerificationStatus; label: string }> = [
  { key: "pending", label: "Waiting" },
  { key: "approved", label: "Approved" },
  { key: "rejected", label: "Rejected" },
];

type PageProps = { searchParams: Promise<{ status?: string }> };

/**
 * Provider verifications (migration 135): ID checks for tutoring, driving,
 * security and house-cleaning work; Care checks (ID + DCI Certificate of Good
 * Conduct) for babysitting and caregiving. Oldest first — providers were told
 * they would hear back within 24 hours.
 */
export default async function VerificationsPage({ searchParams }: PageProps) {
  const sp = await searchParams;
  const tab = TABS.find((t) => t.key === sp.status) ?? TABS[0];

  const listRequest = settle(listVerifications(tab.key));
  const summaryRequest = settle(getVerificationSummary());

  const admin = await getCurrentAdmin();
  if (!admin) return <RestoringAccess />;

  const [list, summary] = await Promise.all([listRequest, summaryRequest]);

  return (
    <div className="space-y-5">
      {summary.ok && (
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
          <Stat label="Waiting for review" value={summary.data.pending} />
          <Stat label="Waiting over 24 h" value={summary.data.overdue} tone={summary.data.overdue > 0 ? "critical" : undefined} />
          <Stat
            label="Oldest waiting"
            value={summary.data.oldest_submitted_at ? `${age(summary.data.oldest_submitted_at)}` : "—"}
          />
        </div>
      )}

      <nav aria-label="Verification status" className={CHIP_ROW}>
        {TABS.map((t) => {
          const active = t.key === tab.key;
          return (
            <Link
              key={t.key}
              href={t.key === "pending" ? PATH : `${PATH}?status=${t.key}`}
              aria-current={active ? "page" : undefined}
              className={active ? CHIP_ON : CHIP_OFF}
            >
              {t.label}
            </Link>
          );
        })}
      </nav>

      {!list.ok ? (
        <ErrorState message={list.error} />
      ) : list.data.items.length === 0 ? (
        <EmptyState
          title={tab.key === "pending" ? "Nothing waiting" : `No ${tab.label.toLowerCase()} verifications yet`}
          body={tab.key === "pending" ? "Every provider who sent documents has had an answer." : undefined}
        />
      ) : (
        <Suspense>
          <RecordList
            items={list.data.items.map((v) => {
              const name = v.person?.name?.trim() || "Unnamed member";
              const overdue = v.status === "pending" && Date.now() - new Date(v.submitted_at).getTime() > 24 * 3_600_000;
              const href = `${PATH}/${v.id}`;
              return {
                id: v.id,
                href,
                person: { name, photo: maskMediaUrl(v.person?.avatar_url ?? v.person?.profile_image ?? null) },
                title: name,
                marks: [
                  ...(v.kind === "care" ? [{ label: "Care", tone: "info" as const }] : []),
                  ...(overdue ? [{ label: "Over 24 h", tone: "critical" as const }] : []),
                ],
                lines: [
                  [v.person?.profession, KIND_LABELS[v.kind], v.document_label],
                  [v.status === "rejected" && v.rejection_reason ? `Rejected: ${v.rejection_reason}` : null],
                ],
                aside: v.status === "pending" ? `Sent ${age(v.submitted_at)} ago` : fmtDateTime(v.reviewed_at),
                asideMuted: true,
                tags: [v.kind, ...(overdue ? ["overdue"] : [])],
                actions: [
                  { label: v.status === "pending" ? "Review documents" : "Open verification", href },
                  ...(v.person?.id ? [{ label: "Open member", href: `/dashboard/users/${encodeURIComponent(v.person.id)}` }] : []),
                ],
              };
            })}
            noun={["verification", "verifications"]}
            searchPlaceholder="Search name, trade, document"
            emptyTitle="Nothing here."
            testId="verifications-list"
          />
        </Suspense>
      )}
    </div>
  );
}

function Stat({ label, value, tone }: { label: string; value: number | string; tone?: "critical" }) {
  return (
    <div className={`card px-4 py-3 ${tone === "critical" ? "border border-critical-200 bg-critical-50" : ""}`}>
      <p className="text-[11.5px] font-semibold uppercase tracking-wide text-gray-500">{label}</p>
      <p className={`text-[20px] font-bold mt-0.5 ${tone === "critical" ? "text-critical-700" : "text-gray-900"}`}>{value}</p>
    </div>
  );
}
