import Link from "next/link";
import { FilterLink, FilterResults, FilterScope } from "@/components/FilterTransition";
import { Suspense } from "react";
import RecordList, { type Tone } from "@/components/RecordList";
import RestoringAccess from "../disputes/RestoringAccess";
import {
  getCurrentAdmin,
  getPromotionCampaigns,
  startEarly,
  type PromotionCampaignItem,
} from "@/lib/api";
import { CHIP_OFF, CHIP_ON, CHIP_ROW } from "@/lib/chips";

// Live operational data — always render fresh.
export const dynamic = "force-dynamic";

const FILTERS = [
  "pending_review",
  "active",
  "paused",
  "awaiting_payment",
  "completed",
  "rejected",
] as const;

const STATUS_TONES: Record<string, Tone> = {
  active: "positive",
  pending_review: "info",
  awaiting_payment: "caution",
  paused: "caution",
  rejected: "critical",
};


function words(s: string): string {
  const w = s.replace(/_/g, " ");
  return w[0].toUpperCase() + w.slice(1);
}

function fmtDate(iso: string | null) {
  if (!iso) return "—";
  return new Date(iso).toLocaleDateString("en-KE", {
    day: "2-digit",
    month: "short",
    year: "numeric",
  });
}

type PageProps = { searchParams: Promise<{ status?: string }> };

export default async function PromotionCampaignsPage({ searchParams }: PageProps) {
  // Runs alongside the access check; read only once access is confirmed.
  const { status } = await searchParams;
  const active =
    status && FILTERS.includes(status as (typeof FILTERS)[number]) ? status : undefined;
  const campaignsRequest = startEarly(getPromotionCampaigns(active));

  const admin = await getCurrentAdmin();
  if (!admin) return <RestoringAccess />;

  const campaigns = await campaignsRequest;

  return (
    <FilterScope>
    <div className="space-y-4">
      <div className="flex flex-wrap items-center gap-1">
        <FilterLink href="/dashboard/promotion" active={!active} className={CHIP_OFF} activeClassName={CHIP_ON}>
          All
        </FilterLink>
        {FILTERS.map((f) => (
          <FilterLink
            key={f}
            href={`/dashboard/promotion?status=${f}`}
            active={active === f}
            className={CHIP_OFF}
            activeClassName={CHIP_ON}
          >
            {words(f)}
          </FilterLink>
        ))}
        <span className="flex-1" />
        <Link href="/dashboard/promotion/packages" className="px-2 text-[13px] text-info-700 hover:underline">
          Packages
        </Link>
        <Link href="/dashboard/promotion/revenue" className="px-2 text-[13px] text-info-700 hover:underline">
          Revenue
        </Link>
      </div>
      <FilterResults>
        <Suspense>
          <RecordList
            items={campaigns.map((r) => {
              const href = `/dashboard/promotion/${encodeURIComponent(r.id)}`;
              const paid = r.promotion_payments?.find((p) => p.status === "paid");
              const owner = r.users?.name ?? null;
              return {
                id: r.id,
                href,
                person: { name: owner ?? "Unknown owner" },
                title: r.post_title ?? r.posts?.title ?? "(deleted listing)",
                lines: [
                  [owner ?? r.owner_user_id, r.package_name, `${r.duration_days} days`],
                  [
                    r.starts_at ? `${fmtDate(r.starts_at)} to ${fmtDate(r.ends_at)}` : `Created ${fmtDate(r.created_at)}`,
                    r.status === "active" ? `${r.days_remaining} days left` : null,
                    paid ? `Paid${paid.mpesa_receipt ? `, M-Pesa ${paid.mpesa_receipt}` : ""}` : "Unpaid",
                  ],
                ],
                aside: `KES ${r.price_kes.toLocaleString("en-KE")}`,
                status: { label: words(r.status), tone: STATUS_TONES[r.status] ?? "neutral" },
                search: [r.owner_user_id, paid?.mpesa_receipt].filter(Boolean).join(" "),
                actions: [
                  { label: "Open campaign", href },
                  ...(r.owner_user_id ? [{ label: "Open owner", href: `/dashboard/users/${encodeURIComponent(r.owner_user_id)}` }] : []),
                  ...(paid?.mpesa_receipt ? [{ label: "Copy M-Pesa code", copy: paid.mpesa_receipt, what: "M-Pesa code" }] : []),
                  { label: "Copy campaign ID", copy: r.id, what: "Campaign ID" },
                ],
              };
            })}
            noun={["campaign", "campaigns"]}
            searchPlaceholder="Search listing, owner, package"
            emptyTitle="No campaigns found."
            testId="promotion-list"
          />
        </Suspense>
      </FilterResults>
    </div>
    </FilterScope>
  );
}
