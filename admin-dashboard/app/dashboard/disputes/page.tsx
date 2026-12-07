import { Suspense } from "react";
import { FilterLink, FilterResults, FilterScope } from "@/components/FilterTransition";
import RecordList from "@/components/RecordList";
import { disputeItem } from "@/lib/dispute-items";
import RestoringAccess from "./RestoringAccess";
import { getCurrentAdmin, getOpenDisputes, startEarly, type DisputeListItem } from "@/lib/api";
import { disconnectArbitration } from "@/lib/disputes-actions";
import { CHIP_OFF, CHIP_ON, CHIP_ROW } from "@/lib/chips";

// Always render fresh — disputes are live operational data.
export const dynamic = "force-dynamic";



const FILTERS = ["open", "reviewing", "resolved", "escalated"] as const;

type PageProps = { searchParams: Promise<{ status?: string }> };

export default async function DisputesPage({ searchParams }: PageProps) {
  // The queue request starts now and runs alongside the access check; it is
  // only read once access is confirmed (see startEarly in lib/api.ts).
  const { status } = await searchParams;
  const active = status && FILTERS.includes(status as (typeof FILTERS)[number]) ? status : undefined;
  const disputesRequest = startEarly(getOpenDisputes(active));

  // 1. Authenticate against the backend (token in httpOnly cookie). If not yet
  //    connected, try to silently restore from the Supabase session first.
  const admin = await getCurrentAdmin();
  if (!admin) return <RestoringAccess />;

  // 2. Load the queue from NestJS (no direct DB access).
  const disputes = await disputesRequest;

  return (
    <FilterScope>
    <div className="space-y-6">
      {/* Connected-admin bar */}
      <div className="flex items-center justify-between flex-wrap gap-2">
        <p className="text-xs text-gray-500">
          Connected as <span className="font-semibold text-gray-700">{admin.email}</span>
          <span className="ml-2 text-gray-400">{admin.role.replace(/_/g, " ")}</span>
        </p>
        <form action={disconnectArbitration}>
          <button type="submit" className="text-xs text-gray-400 hover:text-red-600 hover:underline">
            Disconnect
          </button>
        </form>
      </div>

      {/* Filter tabs */}
      <div className={CHIP_ROW}>
        <FilterLink href="/dashboard/disputes" active={!active} className={CHIP_OFF} activeClassName={CHIP_ON}>
          Active queue
        </FilterLink>
        {FILTERS.map((f) => (
          <FilterLink
            key={f}
            href={`/dashboard/disputes?status=${f}`}
            active={active === f}
            className={`${CHIP_OFF} capitalize`}
            activeClassName={`${CHIP_ON} capitalize`}
          >
            {f}
          </FilterLink>
        ))}
      </div>

      <FilterResults>
        <Suspense>
          <RecordList
            items={disputes.map(disputeItem)}
            views={[{ id: "overdue", label: "Overdue" }]}
            allLabel={active ? `${active[0].toUpperCase()}${active.slice(1)}` : "Active queue"}
            noun={["dispute", "disputes"]}
            searchPlaceholder="Search job, reason, ID"
            emptyTitle="No disputes in this view."
            testId="disputes-list"
          />
        </Suspense>
      </FilterResults>
    </div>
    </FilterScope>
  );
}
