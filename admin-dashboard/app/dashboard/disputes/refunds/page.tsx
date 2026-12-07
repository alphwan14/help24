import { createServiceClient } from "@/lib/supabase-server";
import { fmtKes } from "@/lib/post-display";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { attachBuyers, type TxBuyer } from "@/lib/transaction-posts";
import { paymentItem, paymentViews } from "@/lib/payment-items";

// Rendered per request. `revalidate = 60` read as "at most a minute old", but
// Next rebuilds such a page only when someone asks, and answers that request
// with the old render — on 2026-10-29 the Jobs page left out a job posted 30
// minutes earlier. The dashboard is quiet and each query is one round trip:
// fresh beats fast here (lib/route-freshness.test.mjs).
export const dynamic = "force-dynamic";

type TxRow = {
  id: string;
  post_id: string;
  buyer_user_id: string | null;
  total_paid: number;
  status: string;
  mpesa_receipt: string | null;
  created_at: string;
  posts: { title: string | null } | null;
  buyer: TxBuyer;
};

// Whole KES, like every other money figure here (see lib/money-units.test.mjs).


async function getRefunds() {
  const db = createServiceClient();
  const { data } = await db
    .from("transactions")
    .select("id, post_id, buyer_user_id, total_paid, status, mpesa_receipt, created_at, posts(title)")
    .in("status", ["refunded", "refund_requested", "cancelled"])
    .order("created_at", { ascending: false })
    .limit(200);
  return (await attachBuyers(db, (data ?? []) as unknown as Array<{ buyer_user_id: string | null }>)) as unknown as TxRow[];
}


const REFUND_WORDS: Record<string, string> = {
  refunded: "Refunded",
  refund_requested: "Refund requested",
  cancelled: "Cancelled",
};

export default async function RefundsPage() {
  const rows = await getRefunds();
  const totalRefunded = rows
    .filter((r) => r.status === "refunded")
    .reduce((s, r) => s + (r.total_paid ?? 0), 0);

  return (
    <div className="space-y-4">
      <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
        {(["refunded", "refund_requested", "cancelled"] as const).map((s) => (
          <div key={s} className="card p-4">
            <p className="mb-1 text-xs text-gray-400">{REFUND_WORDS[s]}</p>
            <p className="text-2xl font-bold text-gray-900 tabular-nums">{rows.filter((r) => r.status === s).length}</p>
          </div>
        ))}
      </div>
      <p className="text-sm text-gray-500">
        {rows.length} total · {fmtKes(totalRefunded)} refunded
      </p>
      <Suspense>
        <RecordList
          items={rows.map((r) => {
            const item = paymentItem(r);
            return { ...item, status: item.status && { ...item.status, label: REFUND_WORDS[r.status] ?? item.status.label } };
          })}
          views={paymentViews(["refunded", "refund_requested", "cancelled"]).map((v) => ({ ...v, label: REFUND_WORDS[v.id] ?? v.label }))}
          noun={["record", "records"]}
          searchPlaceholder="Search request, buyer, code, ID"
          emptyTitle="No refunds or cancellations."
          testId="refunds-list"
        />
      </Suspense>
    </div>
  );
}
