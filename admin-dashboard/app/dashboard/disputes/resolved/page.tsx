import Link from "next/link";
import { redirect } from "next/navigation";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { disputeItem } from "@/lib/dispute-items";
import { getCurrentAdmin, getOpenDisputes, startEarly, type DisputeListItem } from "@/lib/api";

export const dynamic = "force-dynamic";


export default async function ResolvedDisputesPage() {
  // Runs alongside the access check; read only once access is confirmed.
  const disputesRequest = startEarly(getOpenDisputes("resolved"));

  const admin = await getCurrentAdmin();
  if (!admin) redirect("/dashboard/disputes");

  const disputes = await disputesRequest;

  return (
    <div className="space-y-6">
      <div className="flex items-center gap-3">
        <Link
          href="/dashboard/disputes"
          className="text-xs text-gray-400 hover:text-gray-700"
        >
          ← Active queue
        </Link>
        <span className="text-gray-300">·</span>
        <p className="text-xs text-gray-500">
          Connected as <span className="font-semibold text-gray-700">{admin.email}</span>
        </p>
      </div>

      <Suspense>
        <RecordList
          items={disputes.map(disputeItem)}
          noun={["resolved dispute", "resolved disputes"]}
          searchPlaceholder="Search job, reason, ID"
          emptyTitle="No resolved disputes yet."
          testId="disputes-list"
        />
      </Suspense>
    </div>
  );
}
